defmodule BotArmyIntelligence.StreamReader do
  @moduledoc """
  Reads a stream's evidence bucket and states **one falsifiable claim** about it.

  A stream theory is a bucket, not a claim. `rss_ai_stream` held 1492 evidence rows on
  2026-12-10 and had never produced an insight, because the Analyst's gate asks *"does this
  evidence change what the theory says?"* — and a bucket titled "AI Research & Capability
  Intelligence" asserts nothing for evidence to change. Measured that morning: the ai stream's
  gate answer was `p=0.19`, while the one stream that crossed (`rss_sre_health_stream`, `p=0.93`)
  was the one whose tail reported a state change — broken, then fixed. Renaming the stream moved
  the number from 0.42 to 0.19, which is the measurement that says the question, not the title,
  was wrong.

  So this module supplies the verb the bucket was missing. For each stream it:

  1. takes the newest rows (`@max_rows`) and groups them by shared vocabulary
     (`BotArmyIntelligence.Clusters`) — the biggest group of at least `@min_cluster` rows;
  2. asks the writer for one claim that group supports, **and what would falsify it**;
  3. posts that claim as a new theory, with the group's rows attached as `support` evidence.

  The result is an ordinary theory on the board: the Falsifier can attack it, the Surprise gate
  can be surprised by it, and the Analyst can synthesize an insight from it. That is the whole
  difference between "news happened" and "here is what we think, and here is how to prove us
  wrong".

  A claim nobody can check is a topic with better grammar, so `falsified_if` is required: a
  reply without one is refused (`{:error, :unfalsifiable}`) rather than posted. Measured on the
  board the same week: 4 of 52 open claims carried no `falsified_if` at all.

  ## Restraint

  One claim per pass (`@max_claims_per_pass`) and at most one per stream per
  `@claim_cooldown_hours`. The failure mode of a reader that never stops asserting is a board
  that restates itself — new evidence rotates the tail, the group of rows changes, and a claim
  about "AI funding" arrives every four hours saying the same thing. The cooldown reads the
  board (the claims it already posted) rather than keeping a private timer, so a restart does not
  reset it.

  There is a second floor under that: a stream claim nobody has judged yet is a liability, not an
  asset. The Falsifier's claims lane judges one theory every six hours; measured on the board on
  2026-12-06, 41 of 52 open claims were testable and untested. So while `@max_untested_claims`
  stream claims carry no falsification row, this pass posts nothing at all and says why. Asserting
  faster than the board can check does not make the board more useful.
  """

  require Logger

  alias BotArmyIntelligence.{Blackboard, Clusters, Decision}

  # Newest rows considered. The same order of magnitude as the Analyst's writer window: a group
  # spans a few days of a stream, which is what a claim about a stream is about.
  @max_rows 40

  # Rows handed to the writer per cluster, and how much of each row: ~12 × 300 chars is ~3.6k,
  # the budget the gate proved answerable in ~11 s on air (`Analyst.@gate_evidence_rows`).
  @max_cluster_rows 12
  @max_summary_chars 300

  # Three rows is the Analyst's own threshold for "a cluster worth synthesizing"; below it a
  # claim rests on one or two articles, which is a headline, not a pattern.
  @min_cluster 3

  @max_claims_per_pass 1
  @claim_cooldown_hours 24

  # The board can only check so fast: the claims lane of the Falsifier judges one theory every
  # six hours. Measured on the board on 2026-12-06: 41 of 52 open claims were testable and
  # untested. A reader that asserts faster than the board can check makes that number worse, so
  # it stops while a backlog stands rather than adding to it.
  @max_untested_claims 6
  @backlog_window 8
  @default_threshold 0.18
  @claim_topic "Stream Claim"

  @doc """
  Read every stream on the board, up to `@max_claims_per_pass` claims.

  Returns `{:ok, [claim_id]}` (possibly empty), or `{:error, :degraded_providers}` when the llm
  lane answered degraded — an outage that decides nothing, which the caller retries sooner.

  Options: `:board` (default `BotArmyIntelligence.Blackboard`), `:decision` (a module with
  `query_with_provenance/1`, for tests), `:apply` (default `true`; `false` returns what it would
  post), `:threshold`, plus the board's own `:conn` / `:kv` for an offline board.
  """
  @spec run(keyword()) :: {:ok, [String.t()]} | {:error, term()}
  def run(opts \\ []) do
    board = board(opts)

    with {:ok, theories} <-
           board.list_theories(Keyword.merge([limit: 200, include_seed: true], board_opts(opts))) do
      opts =
        opts
        |> Keyword.put(:claims, claims(theories))
        |> Keyword.put(:claimed_recently, claimed_recently(theories))

      backlog = untested_claims(theories)

      if backlog >= @max_untested_claims do
        Logger.warning(
          "[StreamReader] #{backlog} stream claims are still untested: the board cannot check " <>
            "what it already asserts, so this pass adds nothing"
        )

        {:ok, []}
      else
        theories
        |> Enum.filter(&stream?/1)
        |> Enum.map(&stream_tail/1)
        |> Enum.sort_by(&(-evidence_total(&1)))
        |> read_all(board, opts, [], 0)
      end
    end
  end

  @doc """
  True when a theory is a stream bucket: an `rss_*_stream` id, or the topic the RSS poller
  stamps on one. Both are checked because the id predates the topic.
  """
  @spec stream?(term()) :: boolean()
  def stream?(%{"id" => id} = theory) when is_binary(id) do
    theory["topic"] == "RSS stream" or Regex.match?(~r/^rss_[a-z0-9_]+_stream$/, id)
  end

  def stream?(_theory), do: false

  @doc """
  One claim from one already-read stream, or why not.

  Returns `{:ok, claim}` (the posted theory), `{:dry_run, attrs}`, `{:skip, reason}` for a normal
  "nothing to do" (no group big enough, already claimed, cooling down) or `{:error, reason}` for
  a failure the caller should see — `:degraded` meaning the lane is down, `:unfalsifiable` meaning
  the writer answered without a way to check it.
  """
  @spec read_stream(map(), keyword()) ::
          {:ok, map()} | {:dry_run, map()} | {:skip, atom()} | {:error, term()}
  def read_stream(theory, opts \\ []) do
    with {:ok, cluster} <- biggest_cluster(theory, opts) do
      if MapSet.member?(Keyword.get(opts, :claims, MapSet.new()), cluster.fingerprint) do
        {:skip, :already_claimed}
      else
        ask(theory, cluster, opts)
      end
    end
  end

  @doc """
  The prompt for one claim: the stream's subject, the grouped rows, and the rules that keep a
  claim from being a headline in a longer sentence. Public so the bound and the falsifier
  requirement are assertable without a model.
  """
  @spec claim_prompt(map(), [map()]) :: String.t()
  def claim_prompt(stream, rows) do
    shown = Enum.take(rows, @max_cluster_rows)

    items =
      Enum.map_join(Enum.with_index(shown, 1), "\n", fn {row, index} ->
        "[#{index}] #{clip(row["summary"], @max_summary_chars)}"
      end)

    """
    You are the Stream Clerk for an intelligence board. A stream is a bucket of observations
    from feeds; it is not a claim, and nobody can act on "news happened".

    Stream: #{stream["statement"]}
    #{length(shown)} items that share vocabulary:
    #{items}

    State one claim these items, taken together, support.

    Rules:
    1. The claim must be something that could turn out to be false, and `falsified_if` must say
       what observation would show it. A claim nobody can check is a topic with better grammar.
    2. Do not restate one item. If a single item carries the signal, the rest are decoration:
       answer NO_SIGNAL.
    3. If the items share only vocabulary (a company name, a word like "model", a place), answer
       NO_SIGNAL. A claim stitched from unrelated headlines is worse than none.
    4. No hedging filler. Say what is true, for whom, and over what window.

    Format your response as a JSON object:
    {
      "claim": "The claim, one sentence",
      "falsified_if": "The observation that would show this claim is wrong",
      "confidence": 0.0 to 1.0,
      "reasoning": "Short explanation of why these items support it"
    }
    """
  end

  @doc "The id a claim from `stream_id` over these rows keeps: stable per exact group of rows."
  @spec claim_id(String.t(), String.t()) :: String.t()
  def claim_id(stream_id, fingerprint), do: "claim-#{stream_id}-#{fingerprint}"

  defp read_all(_streams, _board, _opts, posted, count) when count >= @max_claims_per_pass do
    {:ok, Enum.reverse(posted)}
  end

  defp read_all([], _board, _opts, posted, _count), do: {:ok, Enum.reverse(posted)}

  defp read_all([stream | rest], board, opts, posted, count) do
    result =
      with :ok <- cooling_down(stream, opts) do
        read_stream(stream, opts)
      end

    case result do
      {:ok, claim} ->
        read_all(rest, board, opts, [claim["id"] | posted], count + 1)

      {:dry_run, attrs} ->
        read_all(rest, board, opts, [attrs["id"] | posted], count + 1)

      # The lane is down for every stream that follows: asking again pays the same timeout.
      {:error, :degraded} ->
        {:error, :degraded_providers}

      {:error, reason} ->
        Logger.warning("[StreamReader] #{stream["id"]}: no claim (#{inspect(reason)})")
        read_all(rest, board, opts, posted, count)

      {:skip, reason} ->
        Logger.debug("[StreamReader] #{stream["id"]}: skipped (#{reason})")
        read_all(rest, board, opts, posted, count)
    end
  end

  defp biggest_cluster(theory, opts) do
    case Clusters.group(theory["evidence"] || [],
           threshold: Keyword.get(opts, :threshold, @default_threshold),
           min_size: @min_cluster,
           max_clusters: 1
         ) do
      [cluster | _] -> {:ok, cluster}
      [] -> {:skip, :no_cluster}
    end
  end

  defp ask(stream, cluster, opts) do
    decision = Keyword.get(opts, :decision, Decision)
    prompt = claim_prompt(stream, cluster.rows)

    case decision.query_with_provenance(prompt) do
      {:ok, %{"claim" => claim} = result, provenance} when is_binary(claim) ->
        if no_signal?(claim) do
          Logger.debug("[StreamReader] #{stream["id"]}: the writer found no claim in the group")
          {:skip, :no_signal}
        else
          post_claim(stream, cluster, claim, result, provenance, opts)
        end

      # `NO_SIGNAL` is not JSON, so the decoder hands it back as a refusal to decode. Same answer.
      {:error, {:invalid_json, "NO_SIGNAL"}} ->
        {:skip, :no_signal}

      {:error, {:degraded_provider, _} = reason} ->
        Logger.error(
          "[StreamReader] #{stream["id"]} got the degraded fallback (#{inspect(reason)}): " <>
            "the llm providers are unavailable, so there is no answer to read."
        )

        {:error, :degraded}

      {:error, reason} ->
        {:error, reason}

      {:ok, other, _provenance} ->
        {:error, {:unexpected_result, other}}
    end
  end

  defp post_claim(stream, cluster, claim, result, provenance, opts) do
    with {:ok, falsified_if} <- falsifier(result),
         attrs <- claim_attrs(stream, cluster, claim, falsified_if, result, provenance) do
      if Keyword.get(opts, :apply, true) do
        write(attrs, stream, cluster, opts)
      else
        {:dry_run, attrs}
      end
    end
  end

  defp write(attrs, stream, cluster, opts) do
    board = board(opts)

    case board.post_theory(attrs, board_opts(opts)) do
      {:ok, theory} ->
        attached = attach(board, theory["id"], stream["id"], cluster.rows, opts)

        Logger.info(
          "[StreamReader] Posted claim #{theory["id"]} from #{stream["id"]} (#{attached} rows): #{theory["statement"]}"
        )

        {:ok, theory}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The claim's own rows. Without them the claim is an assertion with a pointer in metadata: its
  # tally reads zero, its standing reads `open`, and the Analyst will not look at it
  # (`@analysis_threshold`). One failure is logged and skipped; a claim does not stop being a
  # claim because one row could not be copied.
  defp attach(board, claim_id, stream_id, rows, opts) do
    rows
    |> Enum.take(@max_cluster_rows)
    |> Enum.count(fn row ->
      attrs = %{
        "id" => evidence_id(row),
        "summary" => row["summary"],
        "source" => row["source"],
        "source_url" => row["source_url"],
        "observed_at" => row["observed_at"],
        "metadata" => %{"derived_from" => %{"theory_id" => stream_id, "evidence_id" => row["id"]}}
      }

      case board.support(claim_id, attrs, board_opts(opts)) do
        {:ok, _} ->
          true

        {:error, reason} ->
          Logger.warning(
            "[StreamReader] could not attach a row to #{claim_id}: #{inspect(reason)}"
          )

          false
      end
    end)
  end

  defp evidence_id(%{"id" => id}) when is_binary(id) and id != "", do: id
  defp evidence_id(row), do: Clusters.fingerprint([row])

  defp claim_attrs(stream, cluster, claim, falsified_if, result, provenance) do
    metadata = %{
      "kind" => "stream_claim",
      "stream" => stream["id"],
      "stream_reader" => %{"fingerprint" => cluster.fingerprint, "cluster_size" => cluster.size},
      "falsified_if" => falsified_if,
      "confidence" => result["confidence"],
      "reasoning" => result["reasoning"],
      "model_used" => Map.get(provenance, "model_used", "unrecorded"),
      "provider" => Map.get(provenance, "provider")
    }

    %{
      "id" => claim_id(stream["id"], cluster.fingerprint),
      "statement" => clip(claim, 4_096),
      "topic" => @claim_topic,
      "category" => stream["category"],
      "proposed_by" => "Sovereign Analyst",
      "metadata" => metadata
    }
  end

  # A claim with no way to check it is not a claim. The writer was asked for one; a reply that
  # left it out is refused here rather than posted with `falsified_if: nil`.
  defp falsifier(%{"falsified_if" => falsified_if}) when is_binary(falsified_if) do
    case String.trim(falsified_if) do
      "" -> {:error, :unfalsifiable}
      trimmed -> {:ok, trimmed}
    end
  end

  defp falsifier(_result), do: {:error, :unfalsifiable}

  defp no_signal?(claim) do
    claim |> String.trim() |> String.upcase() |> String.starts_with?("NO_SIGNAL")
  end

  # One claim per stream per day, read off the board: the claims it already carries are the
  # record, so a restart does not reset the clock and a second bot sees the same answer.
  defp cooling_down(stream, opts) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    stream_id = stream["id"]

    case Map.get(Keyword.get(opts, :claimed_recently, %{}), stream_id) do
      %DateTime{} = at ->
        hours = DateTime.diff(now, at, :hour)

        if hours < @claim_cooldown_hours do
          Logger.debug(
            "[StreamReader] #{stream_id}: claimed #{hours}h ago, cooling down " <>
              "(#{@claim_cooldown_hours}h)"
          )

          {:skip, :cooling_down}
        else
          :ok
        end

      _ ->
        :ok
    end
  end

  # The newest rows of one stream, whatever the board handed back: a group spans a few days, and
  # the claim is about those days.
  defp stream_tail(stream) do
    rows =
      (stream["evidence"] || [])
      |> Enum.sort_by(&(&1["created_at"] || ""), :desc)
      |> Enum.take(@max_rows)

    Map.put(stream, "evidence", rows)
  end

  # Stream claims carrying no falsification row in their newest evidence: assertions the board has
  # not checked. A `context` verdict counts as judged — the Falsifier looked and found nothing —
  # and is written with the same `kind`.
  defp untested_claims(theories) do
    theories
    |> Enum.filter(fn theory ->
      get_in(theory, ["metadata", "kind"]) == "stream_claim" and theory["closed"] != true
    end)
    |> Enum.count(fn theory ->
      theory["evidence"]
      |> List.wrap()
      |> Enum.sort_by(&(&1["created_at"] || ""), :desc)
      |> Enum.take(@backlog_window)
      |> Enum.all?(&(get_in(&1, ["metadata", "kind"]) != "falsification"))
    end)
  end

  # The exact groups already claimed (by fingerprint), so the same rows are not claimed twice.
  defp claims(theories) do
    theories
    |> Enum.flat_map(fn theory ->
      case get_in(theory, ["metadata", "stream_reader", "fingerprint"]) do
        fingerprint when is_binary(fingerprint) -> [fingerprint]
        _ -> []
      end
    end)
    |> MapSet.new()
  end

  # stream_id => when its newest claim was written.
  defp claimed_recently(theories) do
    theories
    |> Enum.flat_map(fn theory ->
      with "stream_claim" <- get_in(theory, ["metadata", "kind"]),
           stream when is_binary(stream) <- get_in(theory, ["metadata", "stream"]),
           %DateTime{} = at <- parse_time(theory["created_at"]) do
        [{stream, at}]
      else
        _ -> []
      end
    end)
    |> Enum.reduce(%{}, fn {stream, at}, acc ->
      Map.update(acc, stream, at, &max_time(&1, at))
    end)
  end

  defp max_time(left, right), do: if(DateTime.compare(left, right) == :lt, do: right, else: left)

  defp parse_time(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, at, _offset} -> at
      _ -> nil
    end
  end

  defp parse_time(_value), do: nil

  defp evidence_total(theory) do
    case theory["evidence_total"] do
      total when is_integer(total) ->
        total

      _ ->
        theory["evidence_counts"] |> then(&if(is_map(&1), do: Enum.sum(Map.values(&1)), else: 0))
    end
  end

  defp board(opts), do: Keyword.get(opts, :board, Blackboard)

  defp board_opts(opts), do: Keyword.take(opts, [:conn, :kv, :bucket, :now])

  defp clip(text, limit) do
    flat = text |> to_string() |> String.split() |> Enum.join(" ")
    if String.length(flat) <= limit, do: flat, else: String.slice(flat, 0, limit - 1) <> "…"
  end
end
