defmodule BotArmyIntelligence.Blackboard do
  @moduledoc """
  A shared, append-only board of theories and evidence in NATS KV.

  The board is deliberately not a chat room. A **theory** is a claim someone is
  willing to put their name on; **evidence** is an observation that supports,
  refutes, or adds context to that claim. Evidence never edits a theory, and a
  refutation never deletes one. The standing of a theory is computed from the
  evidence attached to it: `open`, `supported`, `refuted`, or `contested`.

  Keys are namespaced by kind, so a reader can page theories without decoding
  evidence and can fetch one theory's evidence by prefix:

      theories.<theory_id>
      evidence.<theory_id>.<evidence_id>

  NATS KV is the store because the board must outlive any one bot and be
  readable by every bot on the bus. This module owns the shape and the read
  rules, not the broker: the connection and the KV module are injectable so the
  tests never need a live NATS server.

  Default bucket: `INTELLIGENCE_BLACKBOARD`. Override with the `:bucket` option or
  `config :bot_army_library_intelligence, bucket: "..."`. The bridge's old key
  (`config :bot_army_claude_bridge, :intelligence_blackboard_bucket`) still
  resolves, because the module moved before the deployment config did: a library
  that silently changes a bucket name is a library that empties a board.
  """

  require Logger

  alias BotArmyLibraryRuntime.{NATS.Connection, Timestamp}
  alias Gnat.Jetstream.API.KV

  @schema_version "1.0"
  @default_bucket "INTELLIGENCE_BLACKBOARD"
  @max_statement 8_192
  @max_summary 8_192
  @max_source_url 2_048
  @max_metadata_bytes 16_384
  @max_list 200
  @max_by 128
  @max_id 128
  @max_reason 2_048
  @max_scope 10
  @max_scope_bytes 64
  @stances ~w(support refute context)
  @timeout_ms 5_000

  # How long a store read may page before it is abandoned. Under the consumer's 8 s door
  # deadline on purpose: the door gets a real answer from this module first, and the
  # watchdog is the backstop rather than the only bound.
  @read_deadline_ms 6_000
  # `engineering` is a feed bucket: the RSS sieve posts software-craft essays there, with a URL
  # and no falsifier. `fleet` is the other trust class — a falsifiable claim about this running
  # system, carrying a falsified_if, a measurement, and evidence rows that can cite a commit.
  # Keeping them apart is the difference between "the world said" and "we observed", and a
  # reader who wants one should not have to wade through the other (2026-12-02).
  # `culture` (2026-12-06) is what people are watching, searching and arguing about: film and
  # TV news, search trends. It is not `date_night` — that stream is judged as outings, and
  # feeds filed there are run through the outing classifier.
  @categories ~w(culinary growth gaming local vitality gifts date_night macro ai engineering fleet culture trading-system uncategorized)
  @default_category "uncategorized"
  @seed_source "seed_script"

  @doc "Post a theory. Returns the stored map."
  @spec post_theory(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def post_theory(attrs, opts \\ []) when is_map(attrs) do
    with {:ok, id} <- id(attrs),
         :ok <- not_closed(id, opts),
         {:ok, statement} <- text(attrs, :statement, @max_statement),
         {:ok, topic} <- optional_text(attrs, :topic, 128),
         {:ok, category} <- category(fetch(attrs, :category)),
         {:ok, metadata} <- metadata(fetch(attrs, :metadata)),
         {:ok, created_at} <- timestamp(attrs, opts),
         {:ok, created_at} <- first_created_at(id, created_at, attrs, opts) do
      theory = %{
        "schema_version" => @schema_version,
        "id" => id,
        "kind" => "theory",
        "statement" => statement,
        "topic" => topic,
        "category" => category,
        "proposed_by" => blank(fetch(attrs, :proposed_by)),
        "created_at" => created_at,
        "metadata" => metadata
      }

      with :ok <- put(theory_key(id), theory, opts) do
        {:ok, theory}
      end
    end
  end

  @doc "Post evidence for an existing theory. `stance` is support, refute, or context."
  @spec post_evidence(String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def post_evidence(theory_id, attrs, opts \\ []) when is_map(attrs) do
    with {:ok, theory_id} <- valid_id(theory_id),
         {:ok, theory} <- read_theory(theory_id, opts),
         :ok <- open_theory(theory),
         {:ok, id} <- id(attrs),
         {:ok, summary} <- text(attrs, :summary, @max_summary),
         {:ok, stance} <- stance(fetch(attrs, :stance)),
         {:ok, observed_at} <- iso(fetch(attrs, :observed_at)),
         {:ok, source_url} <- source_url(fetch(attrs, :source_url)),
         {:ok, metadata} <- metadata(fetch(attrs, :metadata)),
         {:ok, created_at} <- timestamp(attrs, opts) do
      evidence = %{
        "schema_version" => @schema_version,
        "id" => id,
        "kind" => "evidence",
        "theory_id" => theory_id,
        "stance" => stance,
        "summary" => summary,
        "source" => blank(fetch(attrs, :source)),
        "source_url" => source_url,
        "observed_by" => blank(fetch(attrs, :observed_by)),
        "observed_at" => observed_at,
        "created_at" => created_at,
        "metadata" => metadata
      }

      with :ok <- put(evidence_key(theory_id, id), evidence, opts) do
        {:ok, evidence}
      end
    end
  end

  @doc "Post supporting evidence (convenience for `post_evidence/3`)."
  def support(theory_id, attrs, opts \\ []),
    do: post_evidence(theory_id, Map.put(attrs, "stance", "support"), opts)

  @doc "Post refuting evidence (convenience for `post_evidence/3`)."
  def refute(theory_id, attrs, opts \\ []),
    do: post_evidence(theory_id, Map.put(attrs, "stance", "refute"), opts)

  @doc "Post contextual evidence (convenience for `post_evidence/3`)."
  def context(theory_id, attrs, opts \\ []),
    do: post_evidence(theory_id, Map.put(attrs, "stance", "context"), opts)

  @doc """
  Retire a theory without saying it is false.

  Most claims do not get refuted; they stop mattering. Before this verb the only ways to take
  such a claim off the open list were a refute row — which invents a falsification — or leaving
  it open forever, so the open count counted intentions, not questions.

  Standing is computed from evidence, so `closed` is not a stance: it is a fact about the row,
  stored under `closed` on the record and projected into `standing` on every read. That keeps one
  source of truth (the row) and lets the projected value change its mind if the record does.

  A close is refused without a reason and refuses a second close: the row keeps one sentence
  saying why it stopped mattering, and cannot be quietly rewritten. Closed theories also refuse
  re-posts and new evidence — a retired claim that keeps collecting rows is a row nobody reads.
  """
  @spec close_theory(String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def close_theory(theory_id, attrs, opts \\ []) when is_map(attrs) do
    with {:ok, theory_id} <- valid_id(theory_id),
         {:ok, theory} <- read_theory(theory_id, opts),
         :ok <- open_theory(theory),
         {:ok, by} <- text(attrs, :by, 128),
         {:ok, reason} <- text(attrs, :reason, 512),
         {:ok, closed_at} <- closed_at(attrs, opts),
         {:ok, evidence} <- evidence(theory_id, opts) do
      closed = %{
        "at" => closed_at,
        "by" => by,
        "reason" => reason,
        "standing_at_close" => standing(evidence)
      }

      with :ok <- put(theory_key(theory_id), Map.put(theory, "closed", closed), opts) do
        get_theory(theory_id, opts)
      end
    end
  end

  @doc """
  One theory with its evidence, promotions, counts, and computed standing.

  Carries the ratings too (`ratings`, keyed by rater), because a rating nobody can read back is a
  press that looks like it did nothing: the handheld shows "you said useful" on the card it just
  rated, and it can only do that from this answer. `list_theories` deliberately does not carry
  them — that reply is already the big one.
  """
  @spec get_theory(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def get_theory(theory_id, opts \\ []) do
    with {:ok, theory_id} <- valid_id(theory_id),
         {:ok, window} <- evidence_window(opts),
         {:ok, theory} <- read_theory(theory_id, opts),
         {:ok, evidence} <- evidence(theory_id, opts),
         {:ok, promotions} <- promotions(theory_id, opts),
         {:ok, ratings} <- ratings_for(theory_id, opts) do
      {:ok,
       theory
       |> decorate(evidence, promotions, ratings)
       |> Map.merge(freshness(theory, evidence, opts))
       |> apply_window(window)}
    end
  end

  # A feed stream keeps every article it ever saw, and the whole reply must fit one NATS
  # message: measured 2026-12-06, rss_macro_stream (1,338 rows) answered 934 KB, and
  # rss_gaming_stream and rss_local_stream got no reply at all. `evidence_limit` returns
  # the newest N rows and `since` only rows created after it; both leave the counts and the
  # standing computed over everything, so a windowed read never changes what a theory is.
  @max_evidence_limit 5_000

  defp evidence_window(opts) do
    with {:ok, limit} <- window_limit(Keyword.get(opts, :evidence_limit)),
         {:ok, since} <- window_since(Keyword.get(opts, :since)) do
      {:ok, %{limit: limit, since: since}}
    end
  end

  defp window_limit(nil), do: {:ok, nil}

  defp window_limit(n) when is_integer(n) and n >= 1 and n <= @max_evidence_limit,
    do: {:ok, n}

  defp window_limit(_), do: {:error, {:invalid, :evidence_limit}}

  defp window_since(nil), do: {:ok, nil}

  defp window_since(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, _dt, _offset} -> {:ok, value}
      _ -> {:error, {:invalid, :since}}
    end
  end

  defp window_since(_), do: {:error, {:invalid, :since}}

  @doc """
  The list trimmed, if it must be, to encode within `budget` bytes, newest first.

  A list read is a page, not a dump: measured 2026-12-11, the default `theories.list` reply on
  the live board was 6,325,355 bytes and the connection carried 943,718, so every caller got the
  oversize refusal instead of the board. Oldest theories are dropped first — the page is sorted
  newest first, so what remains is what a reader asked for. A board too large for even one
  theory keeps the newest one and trims its evidence (`fit_evidence/2`) rather than answering an
  empty list, because an empty list reads as "no theories".
  """
  @spec fit_theories([map()], non_neg_integer()) :: [map()]
  def fit_theories(theories, budget) do
    if encoded_size(theories) <= budget do
      theories
    else
      keep =
        largest_fit(0, length(theories), fn k ->
          encoded_size(Enum.take(theories, k)) <= budget
        end)

      case Enum.take(theories, keep) do
        [] -> [fit_evidence(hd(theories), budget)]
        kept -> kept
      end
    end
  end

  @spec fit_evidence(map(), non_neg_integer()) :: map()
  def fit_evidence(theory, budget) do
    if encoded_size(theory) <= budget do
      theory
    else
      rows = theory["evidence"] || []
      total = theory["evidence_total"] || length(rows)

      trimmed = fn keep ->
        Map.merge(theory, %{
          "evidence" => Enum.take(rows, -keep),
          "evidence_returned" => keep,
          "evidence_total" => total,
          "evidence_truncated" => true
        })
      end

      keep = largest_fit(0, length(rows) - 1, fn k -> encoded_size(trimmed.(k)) <= budget end)
      trimmed.(keep)
    end
  end

  # Largest k in lo..hi for which `fits?` holds, assuming it holds for every smaller k.
  # k = 0 is the floor: a theory whose own text exceeds the budget still answers, with no rows.
  defp largest_fit(lo, hi, _fits?) when hi <= lo, do: max(lo, 0)

  defp largest_fit(lo, hi, fits?) do
    mid = div(lo + hi + 1, 2)
    if fits?.(mid), do: largest_fit(mid, hi, fits?), else: largest_fit(lo, mid - 1, fits?)
  end

  defp apply_window(theory, %{limit: nil, since: nil}), do: theory

  defp apply_window(theory, %{limit: limit, since: since}) do
    all = theory["evidence"]
    after_since = if since, do: Enum.filter(all, &((&1["created_at"] || "") > since)), else: all
    shown = if limit, do: Enum.take(after_since, -limit), else: after_since

    Map.merge(theory, %{
      "evidence" => shown,
      "evidence_returned" => length(shown),
      "evidence_total" => length(all)
    })
  end

  @doc """
  Promote a supported theory into durable memory.

  A promotion is a new append-only record, not an edit to the theory. It
  snapshots the statement and standing it promoted, so a later refutation does
  not rewrite what was remembered. Only a `supported` theory can be promoted;
  `open`, `contested`, and `refuted` theories are refused by standing.
  """
  @spec promote(String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def promote(theory_id, attrs, opts \\ []) when is_map(attrs) do
    with {:ok, theory_id} <- valid_id(theory_id),
         {:ok, theory} <- read_theory(theory_id, opts),
         :ok <- open_theory(theory),
         {:ok, evidence} <- evidence(theory_id, opts),
         {:ok, standing} <- promotable(standing(evidence)),
         {:ok, promotion_id} <- id(attrs),
         {:ok, by} <- text(attrs, :by, @max_by),
         {:ok, reason} <- text(attrs, :reason, @max_reason),
         {:ok, scope} <- scope(attrs),
         {:ok, trust} <- trust(fetch(attrs, :trust)),
         {:ok, decision_id} <- optional_id(attrs, :decision_id),
         {:ok, level} <- level(fetch(attrs, :tier)),
         {:ok, hits} <- hits(fetch(attrs, :hits)),
         {:ok, created_at} <- timestamp(attrs, opts) do
      promotion = %{
        "schema_version" => @schema_version,
        "id" => promotion_id,
        "kind" => "promotion",
        "theory_id" => theory_id,
        "statement" => theory["statement"],
        "topic" => theory["topic"],
        "standing_at_promotion" => standing,
        "by" => by,
        "scope" => scope,
        "reason" => reason,
        "trust" => trust,
        "decision_id" => decision_id,
        "tier" => level,
        "hits" => hits,
        "created_at" => created_at
      }

      with :ok <- put(promotion_key(theory_id, promotion["id"]), promotion, opts) do
        {:ok, promotion}
      end
    end
  end

  @doc "Promotions for one theory, oldest first. Missing theory means not found."
  @spec promotions(String.t(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def promotions(theory_id, opts \\ []) do
    with {:ok, theory_id} <- valid_id(theory_id),
         {:ok, _theory} <- read_theory(theory_id, opts),
         {:ok, contents} <- read_contents(opts) do
      {:ok, promotion_rows(contents, "promotions.#{theory_id}.")}
    end
  end

  @doc """
  All promotions, newest first, as self-contained snapshots.

  Options: `:limit`; `:min_tier` keeps one level and above (`"medium"` is the digest
  query — what has recurred enough to be worth a line); `:since` keeps promotions created
  at or after an ISO timestamp, so a digest asks about its own day rather than the board's
  whole history.
  """
  @spec list_promotions(keyword()) :: {:ok, [map()]} | {:error, term()}
  def list_promotions(opts \\ []) do
    with {:ok, min_tier} <- tier_floor(Keyword.get(opts, :min_tier)),
         {:ok, since} <- since_filter(Keyword.get(opts, :since)),
         {:ok, contents} <- read_contents(opts) do
      promotions =
        contents
        |> promotion_rows("promotions.")
        |> Enum.filter(&(tier_at_least?(&1, min_tier) and created_since?(&1, since)))
        |> Enum.sort_by(& &1["created_at"])
        |> Enum.reverse()
        |> Enum.take(limit(opts))

      {:ok, promotions}
    end
  end

  @doc """
  Record that a promotion was handed to a channel, or that it could not be.

  A delivery record is its own row (`interrupts.<promotion_id>`), never an edit of the
  promotion: a promotion is an append-only snapshot of what the gate decided, while
  "a human was paged" is a different fact about the same row. Writing it to the store
  is also what makes paging idempotent across a restart — the sender asks the store
  whether it already sent, instead of keeping a cursor in memory that a restart loses.

  `status` is `"sent"` or `"failed"`; a failed record is kept so the next sweep retries
  instead of the page disappearing into a log line.
  """
  @spec record_interrupt(String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def record_interrupt(promotion_id, attrs, opts \\ []) when is_map(attrs) do
    with {:ok, promotion_id} <- valid_id(promotion_id),
         {:ok, status} <- interrupt_status(fetch(attrs, :status)),
         {:ok, subject} <- text(attrs, :subject, @max_id),
         {:ok, created_at} <- timestamp(attrs, opts) do
      record = %{
        "schema_version" => @schema_version,
        "kind" => "interrupt",
        "promotion_id" => promotion_id,
        "status" => status,
        "subject" => subject,
        "tier" => fetch(attrs, :tier),
        "hits" => fetch(attrs, :hits),
        "detail" => blank(fetch(attrs, :detail)),
        "created_at" => created_at
      }

      with :ok <- put(interrupt_key(promotion_id), record, opts) do
        {:ok, record}
      end
    end
  end

  @doc "The delivery record for one promotion, or `{:error, :not_found}`."
  @spec get_interrupt(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def get_interrupt(promotion_id, opts \\ []) do
    with {:ok, promotion_id} <- valid_id(promotion_id) do
      case read(interrupt_key(promotion_id), opts) do
        {:ok, %{"kind" => "interrupt"} = record} -> {:ok, record}
        {:ok, _other} -> {:error, :malformed_entry}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @doc "Delivery records, newest first."
  @spec list_interrupts(keyword()) :: {:ok, [map()]} | {:error, term()}
  def list_interrupts(opts \\ []) do
    with {:ok, contents} <- read_contents(opts) do
      records =
        contents
        |> Enum.filter(fn {key, _} -> String.starts_with?(key, "interrupts.") end)
        |> Enum.map(fn {_key, body} -> decode(body) end)
        |> Enum.reject(&is_nil/1)
        |> Enum.filter(&(&1["kind"] == "interrupt"))
        |> Enum.sort_by(& &1["created_at"])
        |> Enum.reverse()
        |> Enum.take(limit(opts))

      {:ok, records}
    end
  end

  defp interrupt_status("sent"), do: {:ok, "sent"}
  defp interrupt_status("failed"), do: {:ok, "failed"}
  defp interrupt_status(other), do: {:error, {:invalid_status, other}}

  @tier_rank %{"low" => 0, "medium" => 1, "high" => 2}

  defp tier_floor(nil), do: {:ok, nil}

  defp tier_floor(value) when is_atom(value) do
    value |> Atom.to_string() |> tier_floor()
  end

  defp tier_floor(value) when is_binary(value) do
    if Map.has_key?(@tier_rank, value), do: {:ok, value}, else: {:error, {:invalid, :min_tier}}
  end

  defp tier_floor(_value), do: {:error, {:invalid, :min_tier}}

  # A hand promotion carries no tier, and it is not below `medium` — a human judged it
  # worth writing down, which is the same reason the gate exists.
  defp tier_at_least?(_promotion, nil), do: true

  defp tier_at_least?(%{"tier" => tier}, floor) when is_binary(tier) do
    Map.get(@tier_rank, tier, 0) >= Map.fetch!(@tier_rank, floor)
  end

  defp tier_at_least?(_promotion, _floor), do: true

  defp since_filter(nil), do: {:ok, nil}

  defp since_filter(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, at, _offset} -> {:ok, at}
      _ -> {:error, {:invalid, :since}}
    end
  end

  defp since_filter(_value), do: {:error, {:invalid, :since}}

  defp created_since?(_promotion, nil), do: true

  defp created_since?(%{"created_at" => created_at}, since) when is_binary(created_at) do
    case DateTime.from_iso8601(created_at) do
      {:ok, at, _offset} -> DateTime.compare(at, since) != :lt
      _ -> false
    end
  end

  defp created_since?(_promotion, _since), do: false

  @default_list_evidence_limit 5

  @doc """
  Theories, newest first, each with evidence counts and standing.

  Options: `:category` keeps one group (a slug from `categories/1`);
  `:include_seed` (default `false`) keeps theories posted by the seed script;
  `:evidence` (default `true`) — `false` leaves each `"evidence"` list empty and keeps
  counts and standing, so a long board still fits in one reply; `:evidence_limit` keeps the
  newest N rows of each theory, default `#{@default_list_evidence_limit}` (counts and standing are
  computed before the cap, so a capped page loses prose and never the number a reader is judging,
  and `evidence_total` names how many rows the theory has).
  """
  @spec list_theories(keyword()) :: {:ok, [map()]} | {:error, term()}
  def list_theories(opts \\ []) do
    with {:ok, category} <- category_filter(Keyword.get(opts, :category)),
         {:ok, contents} <- read_contents(opts) do
      theories =
        contents
        |> Enum.filter(fn {key, _} -> String.starts_with?(key, "theories.") end)
        |> Enum.map(fn {_key, body} -> decode(body) end)
        |> Enum.reject(&is_nil/1)
        |> Enum.filter(fn theory ->
          theory["kind"] == "theory" and visible?(theory, opts) and
            (category == nil or theory_category(theory) == category)
        end)

      evidence =
        contents
        |> Enum.filter(fn {key, _} -> String.starts_with?(key, "evidence.") end)
        |> Enum.map(fn {_key, body} -> decode(body) end)
        |> Enum.reject(&is_nil/1)
        |> Enum.group_by(& &1["theory_id"])

      promotions =
        contents
        |> promotion_rows("promotions.")
        |> Enum.group_by(& &1["theory_id"])

      theories =
        theories
        |> Enum.map(fn theory ->
          rows = Map.get(evidence, theory["id"], [])

          theory
          |> decorate(rows, Map.get(promotions, theory["id"], []))
          |> Map.merge(freshness(theory, rows, opts))
        end)
        |> Enum.sort_by(& &1["created_at"])
        |> Enum.reverse()
        |> Enum.take(limit(opts))
        |> drop_evidence(Keyword.get(opts, :evidence, true))
        |> cap_rows(opts)

      {:ok, theories}
    end
  end

  @doc """
  Rate how useful an Analyst insight was, 1 (not useful) to 5 (acted on). `by` names the rater.
  One rating per rater per insight: a re-rating overwrites the earlier one, so the scorecard
  reflects the rater's latest judgement. Only Analyst insights can be rated.
  """
  @spec post_rating(String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def post_rating(insight_id, attrs, opts \\ []) when is_map(attrs) do
    with {:ok, insight_id} <- valid_id(insight_id),
         {:ok, insight} <- read_theory(insight_id, opts),
         :ok <- analyst_insight?(insight),
         {:ok, by} <- valid_id(fetch(attrs, :by)),
         {:ok, usefulness} <- usefulness(fetch(attrs, :usefulness)),
         {:ok, note} <- optional_text(attrs, :note, 512),
         {:ok, created_at} <- timestamp(attrs, opts) do
      rating = %{
        "schema_version" => @schema_version,
        "kind" => "rating",
        "insight_id" => insight_id,
        "by" => by,
        "usefulness" => usefulness,
        "note" => note,
        "created_at" => created_at
      }

      # Two writes: the rater's own record, and a small index on the insight so reading one theory
      # does not have to list a bucket that holds every finding the fleet ever posted. The index is
      # what `get_theory` serves; the per-rater records stay the truth, so a lost index update is a
      # card that forgets a rating, never a rating that did not happen.
      with :ok <- put(rating_key(insight_id, by), rating, opts),
           :ok <- put_rating_index(insight_id, by, rating, opts) do
        {:ok, rating}
      end
    end
  end

  @doc """
  Usefulness by model. Each row is one (model_used, provider) pair with how many Analyst insights
  it produced, how many of those were rated, how many ratings there are, and the mean of those
  ratings. Insights recorded before provenance existed count under "unrecorded", never under a
  guessed model. Sorted by insights produced, most first.
  """
  @spec model_scorecard(keyword()) :: {:ok, [map()]} | {:error, term()}
  def model_scorecard(opts \\ []) do
    with {:ok, contents} <- read_contents(opts) do
      insights =
        contents
        |> Enum.filter(fn {key, _} -> String.starts_with?(key, "theories.") end)
        |> Enum.map(fn {_key, body} -> decode(body) end)
        |> Enum.filter(
          &(is_map(&1) and &1["kind"] == "theory" and &1["topic"] == "Analyst Insight")
        )

      ratings =
        contents
        |> Enum.filter(fn {key, _} -> String.starts_with?(key, "ratings.") end)
        |> Enum.map(fn {_key, body} -> decode(body) end)
        |> Enum.filter(&(is_map(&1) and &1["kind"] == "rating"))
        |> Enum.group_by(& &1["insight_id"])

      rows =
        insights
        |> Enum.group_by(&{model_used(&1), provider(&1)})
        |> Enum.map(fn {{model, provider}, group} ->
          scores =
            group
            |> Enum.flat_map(fn insight ->
              Map.get(ratings, insight["id"], []) |> Enum.map(& &1["usefulness"])
            end)

          rated = Enum.count(group, fn insight -> Map.has_key?(ratings, insight["id"]) end)

          %{
            "model_used" => model,
            "provider" => provider,
            "insights" => length(group),
            "rated_insights" => rated,
            "ratings" => length(scores),
            "mean_usefulness" => mean(scores)
          }
        end)
        |> Enum.sort_by(&{-&1["insights"], &1["model_used"]})

      {:ok, rows}
    end
  end

  defp analyst_insight?(%{"topic" => "Analyst Insight"}), do: :ok
  defp analyst_insight?(_theory), do: {:error, :not_analyst_insight}

  defp usefulness(value) when is_integer(value) and value in 1..5, do: {:ok, value}
  defp usefulness(_value), do: {:error, {:invalid, :usefulness}}

  defp rating_key(insight_id, by), do: "ratings.#{insight_id}.#{by}"

  defp model_used(insight), do: get_in(insight, ["metadata", "model_used"]) || "unrecorded"
  defp provider(insight), do: get_in(insight, ["metadata", "provider"])

  defp mean([]), do: nil
  defp mean(values), do: Float.round(Enum.sum(values) / length(values), 2)

  @doc """
  The fixed set of theory categories, each with how many theories and evidence
  rows it holds. Every category is listed, empty or not, so a caller can see
  what it can ask about. Honours `:include_seed` like `list_theories/1`.
  """
  @spec categories(keyword()) :: {:ok, map()} | {:error, term()}
  def categories(opts \\ []) do
    with {:ok, contents} <- read_contents(opts) do
      theories =
        contents
        |> Enum.filter(fn {key, _} -> String.starts_with?(key, "theories.") end)
        |> Enum.map(fn {_key, body} -> decode(body) end)
        |> Enum.filter(fn theory ->
          is_map(theory) and theory["kind"] == "theory" and visible?(theory, opts)
        end)

      evidence_counts =
        contents
        |> Enum.filter(fn {key, _} -> String.starts_with?(key, "evidence.") end)
        |> Enum.map(fn {_key, body} -> decode(body) end)
        |> Enum.filter(&(is_map(&1) and &1["kind"] == "evidence"))
        |> Enum.frequencies_by(& &1["theory_id"])

      groups =
        Enum.map(@categories, fn category ->
          members = Enum.filter(theories, &(theory_category(&1) == category))

          %{
            "category" => category,
            "theories" => length(members),
            "evidence" =>
              members |> Enum.map(&Map.get(evidence_counts, &1["id"], 0)) |> Enum.sum()
          }
        end)

      {:ok,
       %{
         "categories" => groups,
         "total_theories" => length(theories),
         "include_seed" => Keyword.get(opts, :include_seed, false)
       }}
    end
  end

  @doc """
  Every visible theory and every evidence row on the board, undecorated, for a reader that ranks
  them itself. Honours `:include_seed` like `list_theories/1`. Evidence of a hidden theory is left
  out, so a reader never sees what the board does not show.
  """
  @spec snapshot(keyword()) :: {:ok, %{theories: [map()], evidence: [map()]}} | {:error, term()}
  def snapshot(opts \\ []) do
    with {:ok, contents} <- read_contents(opts) do
      rows = fn prefix, kind ->
        contents
        |> Enum.filter(fn {key, _} -> String.starts_with?(key, prefix) end)
        |> Enum.map(fn {_key, body} -> decode(body) end)
        |> Enum.filter(&(is_map(&1) and &1["kind"] == kind))
      end

      theories = rows.("theories.", "theory") |> Enum.filter(&visible?(&1, opts))
      shown = MapSet.new(theories, & &1["id"])

      evidence =
        rows.("evidence.", "evidence") |> Enum.filter(&MapSet.member?(shown, &1["theory_id"]))

      {:ok,
       %{
         theories: Enum.map(theories, &Map.put(&1, "category", theory_category(&1))),
         evidence: evidence
       }}
    end
  end

  @doc "Evidence for one theory, oldest first. Missing theory means not found."
  @spec evidence(String.t(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def evidence(theory_id, opts \\ []) do
    with {:ok, theory_id} <- valid_id(theory_id),
         {:ok, _theory} <- read_theory(theory_id, opts),
         {:ok, contents} <- read_contents(opts) do
      evidence =
        contents
        |> Enum.filter(fn {key, _} ->
          String.starts_with?(key, "evidence.#{theory_id}.")
        end)
        |> Enum.map(fn {_key, body} -> decode(body) end)
        |> Enum.reject(&is_nil/1)
        |> Enum.filter(&(&1["kind"] == "evidence"))
        |> Enum.sort_by(& &1["created_at"])

      {:ok, evidence}
    end
  end

  @doc "All evidence, newest first."
  @spec list_evidence(keyword()) :: {:ok, [map()]} | {:error, term()}
  def list_evidence(opts \\ []) do
    with {:ok, contents} <- read_contents(opts) do
      evidence =
        contents
        |> Enum.filter(fn {key, _} -> String.starts_with?(key, "evidence.") end)
        |> Enum.map(fn {_key, body} -> decode(body) end)
        |> Enum.reject(&is_nil/1)
        |> Enum.filter(&(&1["kind"] == "evidence"))
        |> Enum.sort_by(& &1["created_at"], :desc)
        |> Enum.take(limit(opts))

      {:ok, evidence}
    end
  end

  @spec bucket(keyword()) :: String.t()
  def bucket(opts \\ []) do
    # Read-only compatibility with the key the bridge has always set. Delete
    # this line the release after the salt pillar carries the new key.
    Keyword.get(opts, :bucket) ||
      Application.get_env(:bot_army_library_intelligence, :bucket) ||
      Application.get_env(:bot_army_claude_bridge, :intelligence_blackboard_bucket) ||
      @default_bucket
  end

  @doc "Whether an evidence stance is one of the three the board understands."
  @spec stance?(term()) :: boolean()
  def stance?(value), do: value in @stances

  defp read_theory(theory_id, opts) do
    case read(theory_key(theory_id), opts) do
      {:ok, %{"kind" => "theory"} = theory} -> {:ok, theory}
      {:ok, _} -> {:error, :theory_not_found}
      {:error, :not_found} -> {:error, :theory_not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  When a claim was last tested against reality, and how old that makes it.

  `last_checked_at` is the newest support or refute row (`observed_at`, else `created_at`),
  or `nil` when nothing ever tested the claim. A context row says where to look, not whether
  the sentence holds, so it does not reset the clock. `check_age_days` counts whole days from
  that check, or from the claim's creation when there is none.

  `freshness_weight` is what a ranker multiplies a match by (see `weight_for_age/1`). Only a
  check moves it: reading or citing a claim does not, or popular claims would stay on top.
  """
  @spec freshness(map(), [map()], keyword()) :: map()
  def freshness(theory, evidence, opts \\ []) do
    checked =
      evidence
      |> Enum.filter(&(&1["stance"] in ["support", "refute"]))
      |> Enum.map(&instant(&1["observed_at"] || &1["created_at"]))
      |> Enum.reject(&is_nil/1)
      |> Enum.max(DateTime, fn -> nil end)

    age = age_days(checked || instant(theory["created_at"]), Keyword.get(opts, :now))

    %{
      "last_checked_at" => checked && DateTime.to_iso8601(checked),
      "check_age_days" => age,
      "freshness_weight" => weight_for_age(age)
    }
  end

  @half_life_days 30
  @weight_floor 0.5

  @doc """
  1.0 today, halfway to the floor every #{@half_life_days} days, never under #{@weight_floor},
  so a strong old match still beats a weak new one. An undated row is not penalised.
  """
  @spec weight_for_age(non_neg_integer() | nil) :: float()
  def weight_for_age(nil), do: 1.0

  def weight_for_age(days),
    do: @weight_floor + (1 - @weight_floor) * :math.pow(0.5, days / @half_life_days)

  @doc "Weight of a dated thing that is not a claim, from the ISO 8601 stamp it carries."
  @spec weight_for_stamp(String.t() | nil, DateTime.t() | nil) :: float()
  def weight_for_stamp(stamp, now \\ nil), do: weight_for_age(age_days(instant(stamp), now))

  defp instant(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, at, _offset} -> at
      {:error, _} -> nil
    end
  end

  defp instant(_value), do: nil

  defp age_days(nil, _now), do: nil

  defp age_days(since, now),
    do: max(DateTime.diff(now || DateTime.utc_now(), since, :day), 0)

  defp decorate(theory, evidence, promotions, ratings \\ %{}) do
    Map.merge(theory, %{
      "evidence" => evidence,
      "evidence_counts" => counts(evidence),
      "standing" => if(theory["closed"], do: "closed", else: standing(evidence)),
      "promotions" => promotions,
      "promotion_count" => length(promotions),
      "ratings" => ratings
    })
  end

  # The ratings on one insight, keyed by rater: `%{"abby" => %{"usefulness" => 4, ...}}`. An
  # insight nobody has rated answers `%{}` — absence is not an error, it is the common case.
  defp ratings_for(insight_id, opts) do
    case read("ratings_index.#{insight_id}", opts) do
      {:ok, %{"ratings" => ratings}} when is_map(ratings) -> {:ok, ratings}
      {:ok, _} -> {:ok, %{}}
      {:error, :not_found} -> {:ok, %{}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp put_rating_index(insight_id, by, rating, opts) do
    existing =
      case read("ratings_index.#{insight_id}", opts) do
        {:ok, %{"ratings" => ratings}} when is_map(ratings) -> ratings
        _ -> %{}
      end

    index = %{
      "schema_version" => @schema_version,
      "kind" => "ratings_index",
      "insight_id" => insight_id,
      "ratings" => Map.put(existing, by, rating)
    }

    put("ratings_index.#{insight_id}", index, opts)
  end

  defp counts(evidence) do
    %{
      "support" => Enum.count(evidence, &(&1["stance"] == "support")),
      "refute" => Enum.count(evidence, &(&1["stance"] == "refute")),
      "context" => Enum.count(evidence, &(&1["stance"] == "context"))
    }
  end

  defp standing(evidence) do
    counts = counts(evidence)

    cond do
      counts["support"] > 0 and counts["refute"] > 0 -> "contested"
      counts["refute"] > 0 -> "refuted"
      counts["support"] > 0 -> "supported"
      true -> "open"
    end
  end

  # The closure gets its own clock: reading `created_at` here would let a caller file a close
  # dated when the claim was written, which is the one date it must not be.
  defp closed_at(attrs, opts) do
    value =
      fetch(attrs, :closed_at) || fetch(attrs, :now) || Keyword.get(opts, :now) ||
        DateTime.utc_now()

    case iso(value) do
      {:ok, nil} -> {:ok, Timestamp.utc_iso8601(DateTime.utc_now())}
      other -> other
    end
  end

  # A theory is closed once the record carries a `closed` map. Absent means open, so every row
  # written before this verb existed keeps its meaning.
  defp open_theory(theory) do
    if theory["closed"], do: {:error, :closed}, else: :ok
  end

  defp not_closed(id, opts) do
    case read_theory(id, opts) do
      {:ok, theory} -> open_theory(theory)
      {:error, :theory_not_found} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp promotable("supported"), do: {:ok, "supported"}
  defp promotable(standing), do: {:error, {:not_supported, standing}}

  defp promotion_rows(contents, prefix) do
    contents
    |> Enum.filter(fn {key, _} -> String.starts_with?(key, prefix) end)
    |> Enum.map(fn {_key, body} -> decode(body) end)
    |> Enum.reject(&is_nil/1)
    |> Enum.filter(&(&1["kind"] == "promotion"))
    |> Enum.sort_by(& &1["created_at"])
  end

  defp put(key, value, opts) do
    with {:ok, conn} <- connection(opts) do
      body = Jason.encode!(value)
      store = store(opts)

      case store.put_value(conn, bucket(opts), key, body, timeout: @timeout_ms) do
        :ok ->
          :ok

        {:error, first_reason} ->
          _ = store.create_bucket(conn, bucket(opts), history: 5, storage: :file)

          case store.put_value(conn, bucket(opts), key, body, timeout: @timeout_ms) do
            :ok -> :ok
            {:error, reason} -> {:error, {:store, reason || first_reason}}
          end
      end
    end
  end

  defp read(key, opts) do
    with {:ok, conn} <- connection(opts) do
      case store(opts).get_value(conn, bucket(opts), key) do
        nil ->
          {:error, :not_found}

        {:error, reason} ->
          if missing_stream?(reason), do: {:error, :not_found}, else: {:error, {:store, reason}}

        body when is_binary(body) ->
          case decode(body) do
            nil -> {:error, :malformed_entry}
            map -> {:ok, map}
          end
      end
    end
  end

  defp read_contents(opts) do
    with {:ok, conn} <- connection(opts) do
      case read_all(conn, opts) do
        {:ok, contents} when is_map(contents) ->
          {:ok, contents}

        {:error, reason} ->
          if missing_stream?(reason), do: {:ok, %{}}, else: {:error, {:store, reason}}
      end
    end
  end

  # `Gnat.Jetstream.API.KV.contents/3` is not total in *either* direction.
  #
  # It raises: its pager deletes an ephemeral consumer with a hard `:ok =` match, so a
  # JetStream `404` (already reaped) or a timeout *after every message has been read*
  # throws the whole read away — and takes the caller's process down with it (measured
  # 2026-12-09: six `BridgeConsumer` crashes from one sovereign subject, gnat 1.13.1
  # `pager.ex:79`).
  #
  # And it can hang: `Gnat.Jetstream.Pager.receive_messages/2` is a bare `receive` with no
  # `after` clause, waiting for a pull reply on an inbox. A reply that never arrives — the
  # socket replaced mid-read, the ephemeral consumer reaped, the inbox subscription gone —
  # leaves the *caller* waiting forever, and the caller is whatever process asked for the
  # rows (measured 2027-01-01: `NATS.Consumer` parked there for ninety minutes with all
  # ~40 of its doors silent, `:sys.get_state/2` unable to even inspect it, while the beam,
  # the registry and every health light stayed green).
  #
  # So the read runs in a process we own and can walk away from, and the wait has a
  # deadline. Three outcomes, one shape: rows, or one error tuple naming which failure it
  # was. A store read is never allowed to cost the caller its own process.
  defp read_all(conn, opts) do
    deadline = Keyword.get(opts, :read_deadline_ms, @read_deadline_ms)
    caller = self()
    tag = make_ref()

    {pid, ref} =
      spawn_monitor(fn ->
        send(caller, {tag, :read, safe_contents(conn, opts)})
      end)

    receive do
      {:DOWN, ^ref, :process, ^pid, reason} ->
        {:error, {:raised, inspect(reason)}}

      {^tag, :read, contents} ->
        Process.demonitor(ref, [:flush])
        contents
    after
      deadline ->
        Process.demonitor(ref, [:flush])
        Process.exit(pid, :kill)

        Logger.error(
          "[Blackboard] the store did not answer within #{deadline} ms " <>
            "(gnat's pager has no timeout of its own); abandoned the read"
        )

        {:error, :timeout}
    end
  end

  # The body of the read, in the process that may be abandoned. `contents/3` returns a
  # map or an error tuple; both travel back as a message, so the exit path is reserved
  # for a genuine crash.
  defp safe_contents(conn, opts) do
    store(opts).contents(conn, bucket(opts), batch: 250)
  rescue
    exception ->
      Logger.error(
        "[Blackboard] store read raised #{inspect(exception.__struct__)}: " <>
          Exception.message(exception)
      )

      {:error, {:raised, inspect(exception.__struct__)}}
  end

  defp connection(opts) do
    case Keyword.get(opts, :conn) do
      nil ->
        try do
          case GenServer.call(Connection, :get_connection, @timeout_ms) do
            {:ok, conn} -> {:ok, conn}
            {:error, reason} -> {:error, {:connection, reason}}
            other -> {:error, {:connection, other}}
          end
        catch
          :exit, reason -> {:error, {:connection, reason}}
        end

      conn ->
        {:ok, conn}
    end
  end

  defp store(opts), do: Keyword.get(opts, :kv, KV)

  defp decode(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, map} when is_map(map) -> map
      _ -> nil
    end
  end

  defp decode(_), do: nil

  defp theory_key(id), do: "theories." <> id
  defp evidence_key(theory_id, id), do: "evidence.#{theory_id}." <> id
  defp promotion_key(theory_id, id), do: "promotions.#{theory_id}." <> id
  defp interrupt_key(id), do: "interrupts." <> id

  defp id(attrs) do
    case fetch(attrs, :id) do
      nil -> {:ok, UUID.uuid4()}
      value -> valid_id(value)
    end
  end

  defp valid_id(value) when is_binary(value) do
    value = String.trim(value)

    if value != "" and byte_size(value) <= 128 and Regex.match?(~r/^[A-Za-z0-9_-]+$/, value) do
      {:ok, value}
    else
      {:error, {:invalid_id, value}}
    end
  end

  defp valid_id(value), do: {:error, {:invalid_id, value}}

  defp text(attrs, key, max_bytes) do
    case fetch(attrs, key) do
      value when is_binary(value) ->
        value = String.trim(value)

        cond do
          value == "" -> {:error, {:missing, key}}
          byte_size(value) > max_bytes -> {:error, {:too_large, key, max_bytes}}
          true -> {:ok, value}
        end

      nil ->
        {:error, {:missing, key}}

      _ ->
        {:error, {:invalid, key}}
    end
  end

  defp optional_id(attrs, key) do
    case fetch(attrs, key) do
      nil -> {:ok, nil}
      value -> valid_id(value)
    end
  end

  defp scope(attrs) do
    case fetch(attrs, :scope) do
      nil -> {:error, {:missing, :scope}}
      value when is_binary(value) -> normalize_scope([value])
      value when is_list(value) -> normalize_scope(value)
      _ -> {:error, {:invalid, :scope}}
    end
  end

  defp normalize_scope(values) do
    scopes = Enum.map(values, &trim_scope/1)

    cond do
      Enum.any?(scopes, &is_nil/1) -> {:error, {:invalid, :scope}}
      scopes == [] -> {:error, {:missing, :scope}}
      length(scopes) > @max_scope -> {:error, {:too_large, :scope, @max_scope}}
      true -> {:ok, Enum.uniq(scopes)}
    end
  end

  defp trim_scope(value) when is_binary(value) do
    trimmed = String.trim(value)

    if trimmed != "" and byte_size(trimmed) <= @max_scope_bytes and
         Regex.match?(~r/^[A-Za-z0-9:_-]+$/, trimmed) do
      trimmed
    end
  end

  defp trim_scope(_value), do: nil

  defp category(nil), do: {:ok, @default_category}

  defp category(value) when is_binary(value) do
    value = value |> String.trim() |> String.downcase()
    if value in @categories, do: {:ok, value}, else: {:error, {:invalid, :category}}
  end

  defp category(_), do: {:error, {:invalid, :category}}

  defp category_filter(nil), do: {:ok, nil}
  defp category_filter(value), do: category(value)

  defp theory_category(theory), do: theory["category"] || @default_category

  # Seeded theories are fabricated demo content; they stay out of listings
  # unless a caller asks for them by name.
  defp visible?(theory, opts) do
    Keyword.get(opts, :include_seed, false) or not seed?(theory)
  end

  defp seed?(theory), do: get_in(theory, ["metadata", "source"]) == @seed_source

  defp trust(nil), do: {:ok, nil}
  defp trust(value) when is_number(value) and value >= 0 and value <= 1, do: {:ok, value}
  defp trust(_value), do: {:error, {:invalid, :trust}}

  # A promotion carries the level the gate decided and the count behind it. Both are
  # optional: a hand promotion is a judgement, and a judgement has no hit count to cite.
  defp level(nil), do: {:ok, nil}
  defp level(value) when value in ["low", "medium", "high"], do: {:ok, value}
  defp level(value) when is_atom(value), do: level(Atom.to_string(value))
  defp level(value), do: {:error, {:invalid, :tier, value}}

  defp hits(nil), do: {:ok, nil}
  defp hits(value) when is_integer(value) and value >= 0, do: {:ok, value}
  defp hits(value), do: {:error, {:invalid, :hits, value}}

  defp optional_text(attrs, key, max_bytes) do
    case fetch(attrs, key) do
      nil ->
        {:ok, nil}

      value when is_binary(value) ->
        value = String.trim(value)

        if byte_size(value) > max_bytes,
          do: {:error, {:too_large, key, max_bytes}},
          else: {:ok, blank(value)}

      _ ->
        {:error, {:invalid, key}}
    end
  end

  # A pointer to where the observation came from. Absent is nil; a value that is not an
  # http(s) URL is refused, so a caller cannot store a pointer nobody can follow.
  defp source_url(nil), do: {:ok, nil}

  defp source_url(value) when is_binary(value) do
    value = String.trim(value)
    uri = URI.parse(value)

    cond do
      value == "" -> {:ok, nil}
      byte_size(value) > @max_source_url -> {:error, {:too_large, :source_url, @max_source_url}}
      uri.scheme in ["http", "https"] and is_binary(uri.host) and uri.host != "" -> {:ok, value}
      true -> {:error, {:invalid, :source_url}}
    end
  end

  defp source_url(_), do: {:error, {:invalid, :source_url}}

  defp metadata(nil), do: {:ok, %{}}

  defp metadata(map) when is_map(map) do
    if encoded_size(map) <= @max_metadata_bytes,
      do: {:ok, map},
      else: {:error, {:too_large, :metadata, @max_metadata_bytes}}
  end

  defp metadata(_), do: {:error, {:invalid, :metadata}}

  defp encoded_size(value) do
    value |> Jason.encode!() |> byte_size()
  rescue
    _ -> 1_000_000
  end

  defp stance(nil), do: {:ok, "context"}

  defp stance(value) when is_binary(value) do
    value = value |> String.trim() |> String.downcase()
    if value in @stances, do: {:ok, value}, else: {:error, {:invalid, :stance}}
  end

  defp stance(_), do: {:error, {:invalid, :stance}}

  # A re-post is a rewrite, not a new thought. `post_theory` is idempotent by id (the Analyst
  # re-posts its insight whenever its parent's evidence is unchanged, and the category backfill
  # re-posts rows verbatim), and writing `now` into `created_at` moved a three-day-old insight to
  # the top of every newest-first list: measured 2026-12-14, `insight-claim-the-job-radar-…-3`
  # carried `created_at` 2026-12-14T21:15Z on an id dated 2026-12-11, which is how the Dreamer —
  # offered the 15 newest fleet theories every night — came to cite the same insight every dream.
  # A caller that knows better can still pass `created_at` explicitly; a store we cannot read is
  # not a reason to refuse a write, so an unreadable row falls through to the new timestamp.
  defp first_created_at(id, created_at, attrs, opts) do
    case fetch(attrs, :created_at) do
      nil ->
        case read(theory_key(id), opts) do
          {:ok, %{"created_at" => stored}} when is_binary(stored) -> {:ok, stored}
          _ -> {:ok, created_at}
        end

      _explicit ->
        {:ok, created_at}
    end
  end

  defp timestamp(attrs, opts) do
    case fetch(attrs, :created_at) do
      nil ->
        now = fetch(attrs, :now) || Keyword.get(opts, :now) || DateTime.utc_now()

        case iso(now) do
          {:ok, nil} -> {:ok, Timestamp.utc_iso8601(DateTime.utc_now())}
          {:ok, value} -> {:ok, value}
          {:error, reason} -> {:error, reason}
        end

      value ->
        iso(value)
    end
  end

  defp iso(nil), do: {:ok, nil}
  defp iso(%DateTime{} = value), do: {:ok, Timestamp.utc_iso8601(value)}
  defp iso(%NaiveDateTime{} = value), do: {:ok, Timestamp.utc_iso8601(value)}

  defp iso(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} -> {:ok, Timestamp.utc_iso8601(datetime)}
      {:error, reason} -> {:error, {:invalid_time, reason}}
    end
  end

  defp iso(_), do: {:error, {:invalid_time, :not_a_time}}

  defp drop_evidence(theories, false), do: Enum.map(theories, &Map.put(&1, "evidence", []))
  defp drop_evidence(theories, _), do: theories

  # A page of fifty theories still carried every row each theory ever collected, which is how a
  # list read grew past the connection limit (measured 2026-12-11: 6,325,355 bytes). A list is a
  # page: the newest `@default_list_evidence_limit` rows of each theory, with `evidence_total`
  # naming how many exist, so a short list never reads as a short theory. `evidence_limit`
  # raises or lowers it; `theory.get` is the read that returns a theory whole (within budget).

  defp cap_rows(theories, opts) do
    case Keyword.get(opts, :evidence_limit) do
      n when is_integer(n) and n >= 0 -> Enum.map(theories, &cap_rows_of(&1, n))
      _ -> Enum.map(theories, &cap_rows_of(&1, @default_list_evidence_limit))
    end
  end

  defp cap_rows_of(theory, n) do
    rows = Enum.sort_by(theory["evidence"] || [], &(&1["created_at"] || ""))
    total = theory["evidence_total"] || length(rows)
    kept = Enum.take(rows, -n)

    theory =
      if length(kept) == total and not Map.has_key?(theory, "evidence_total") do
        theory
      else
        Map.merge(theory, %{"evidence_returned" => length(kept), "evidence_total" => total})
      end

    Map.put(theory, "evidence", kept)
  end

  defp limit(opts) do
    case Keyword.get(opts, :limit, 50) do
      value when is_integer(value) and value > 0 -> min(value, @max_list)
      _ -> 50
    end
  end

  defp blank(nil), do: nil

  defp blank(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank(_), do: nil

  # Every caller passes a map (params decoded from JSON, or attrs from a caller); the
  # catch-all that used to sit here was dead code dialyzer proved dead.
  defp fetch(map, key) when is_map(map) do
    Map.get(map, key) || Map.get(map, Atom.to_string(key))
  end

  defp missing_stream?(%{"code" => 404}), do: true
  defp missing_stream?(%{"err_code" => 10_059}), do: true
  defp missing_stream?(_reason), do: false
end
