defmodule BotArmyIntelligence.DecisionLedger do
  @moduledoc """
  One durable record for every strategic decision and what happened next.

  The ledgers say what the army did; the decree says what it intends. Neither
  remembers a choice at the moment it was made. This is that spine: a decision
  is written once with the outcome it expects, and observations are appended
  beside it. An observation never edits the decision — it can only add evidence
  that the expectation held, was reversed, or stayed inconclusive.

  Keys are `decisions.<id>` and `outcomes.<decision_id>.<outcome_id>`, so a
  decision and its outcomes are separate append-only objects. Status and the
  latest outcome are computed on read, never stored as a mutable field.

  The first view is the review card: one decision at a time, with the expected
  outcome and the question "still true?". It is fail-soft for the War Room —
  an unreadable ledger is a named blind spot, not a reason to refuse the room.

  A decision may name the `first_move` it recommended. An outcome may say
  whether that move was `followed` and, when it was not, why (`rejection_reason`).
  Those two optional facts are what make follow-through auditable without
  storing a mutable score.
  """

  alias BotArmyLibraryRuntime.NATS.Connection
  alias BotArmyLibraryRuntime.Timestamp
  alias Gnat.Jetstream.API.KV

  @schema_version "1.0"
  @kind "intelligence.decision"
  @outcome_kind "intelligence.decision_outcome"
  @summary_kind "intelligence.decision_summary"
  @default_bucket "INTELLIGENCE_DECISIONS"
  @default_limit 50
  @max_list 100
  @max_text 8_192
  @max_metadata 16_384
  @max_gates 12
  @max_evidence 20
  @timeout_ms 5_000
  @stances ~w(held reversed inconclusive)
  @default_review_days 7
  @id_regex ~r/^[A-Za-z0-9_-]+$/

  @doc """
  Record a decision and the outcome it expects.

  `statement` and `expected_outcome` are required. Everything else is optional:
  `question`, `rationale`, `first_move`, `trace_id`, `task_id`, `decided_by`,
  `decided_at`, `review_on`, `gates`, `metadata`, `source`, `id`.
  """
  @spec record(map() | keyword(), keyword()) :: {:ok, map()} | {:error, term()}
  def record(attrs, opts \\ []) do
    with {:ok, id} <- id(attrs),
         {:ok, statement} <- text(attrs, :statement),
         {:ok, expected} <- text(attrs, :expected_outcome),
         {:ok, decided_at} <- timestamp(attrs, :decided_at, now(opts)),
         {:ok, review_on} <- review_on(attrs, decided_at),
         {:ok, extras} <- extras(attrs, id) do
      decision =
        Map.merge(
          %{
            "schema_version" => @schema_version,
            "kind" => @kind,
            "id" => id,
            "statement" => statement,
            "expected_outcome" => expected,
            "decided_at" => decided_at,
            "review_on" => review_on
          },
          extras
        )

      write(decision_key(id), decision, opts)
    end
  end

  @doc "One decision with its outcomes and computed status."
  @spec get(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def get(decision_id, opts \\ []) do
    with {:ok, id} <- valid_id(decision_id),
         {:ok, decision} <- read_decision(id, opts),
         {:ok, outcomes} <- outcomes(id, opts) do
      {:ok, decorate(decision, outcomes, now(opts))}
    end
  end

  @doc """
  Append an observation to a decision.

  `stance` is `held`, `reversed`, or `inconclusive`. `followed` and
  `rejection_reason` are optional: they record whether the decision's first move
  was performed, and why not when it was rejected. The decision itself is not
  modified.
  """
  @spec observe(String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def observe(decision_id, stance, opts \\ []) do
    with {:ok, id} <- valid_id(decision_id),
         {:ok, stance} <- stance(stance),
         {:ok, _decision} <- read_decision(id, opts),
         {:ok, outcome_id} <- id(opts),
         {:ok, observed_at} <- timestamp(opts, :observed_at, now(opts)),
         {:ok, note} <- optional_text(opts, :note),
         {:ok, followed} <- followed(opts),
         {:ok, rejection_reason} <- optional_text(opts, :rejection_reason),
         {:ok, evidence} <- evidence(opts),
         {:ok, metadata} <- metadata(opts),
         {:ok, recorded_by} <- optional_text(opts, :recorded_by) do
      outcome = %{
        "schema_version" => @schema_version,
        "kind" => @outcome_kind,
        "id" => outcome_id,
        "decision_id" => id,
        "stance" => stance,
        "observed_at" => observed_at,
        "note" => note,
        "followed" => followed,
        "rejection_reason" => rejection_reason,
        "evidence" => evidence,
        "recorded_by" => recorded_by || "unknown",
        "metadata" => metadata
      }

      write(outcome_key(id, outcome_id), outcome, opts)
    end
  end

  @doc "Decisions, newest first, each with its computed status."
  @spec list(keyword()) :: {:ok, [map()]} | {:error, term()}
  def list(opts \\ []) do
    with {:ok, contents} <- read_contents(opts) do
      now = now(opts)
      decisions = values(contents, "decisions.", @kind)

      outcomes =
        contents |> values("outcomes.", @outcome_kind) |> Enum.group_by(& &1["decision_id"])

      decisions =
        decisions
        |> Enum.map(&decorate(&1, Map.get(outcomes, &1["id"], []), now))
        |> Enum.sort_by(&{&1["decided_at"] || "", &1["id"]}, :desc)
        |> Enum.take(limit(opts))

      {:ok, decisions}
    end
  end

  @doc "Unresolved decisions that still need a review, due first."
  @spec pending(keyword()) :: {:ok, [map()]} | {:error, term()}
  def pending(opts \\ []) do
    with {:ok, decisions} <- list(Keyword.put(opts, :limit, @max_list)) do
      open = Enum.filter(decisions, &unresolved?/1)
      due = open |> Enum.filter(& &1["is_due"]) |> Enum.sort_by(& &1["review_on"])
      later = open |> Enum.reject(& &1["is_due"]) |> Enum.sort_by(& &1["review_on"])
      {:ok, due ++ later}
    end
  end

  @doc "Counts for the room. Bounded to the newest #{@max_list} decisions."
  @spec summary(keyword()) :: {:ok, map()} | {:error, term()}
  def summary(opts \\ []) do
    with {:ok, decisions} <- list(Keyword.put(opts, :limit, @max_list)) do
      counts = count(decisions)

      next_review_on =
        decisions
        |> Enum.filter(&unresolved?/1)
        |> Enum.map(& &1["review_on"])
        |> Enum.reject(&is_nil/1)
        |> Enum.sort()
        |> List.first()

      {:ok,
       %{
         "schema_version" => @schema_version,
         "kind" => @summary_kind,
         "as_of" => Timestamp.utc_iso8601(now(opts)),
         "counts" => counts,
         "next_review_on" => next_review_on,
         "note" => "Decisions are append-only; status is computed from outcomes."
       }}
    end
  end

  @doc """
  The first view: one decision that is due for review, or an explicit "none".

  Always returns a map. An unreadable ledger answers `available: false` with a
  named reason, so a room can draw the blind spot instead of refusing to load.
  """
  @spec review_card(keyword()) :: map()
  def review_card(opts \\ []) do
    case pending(opts) do
      {:ok, []} ->
        %{"available" => true, "decision" => nil, "reason" => "none_due"}

      {:ok, [decision | _]} ->
        if decision["is_due"] do
          %{"available" => true, "decision" => card(decision), "reason" => "due"}
        else
          %{
            "available" => true,
            "decision" => nil,
            "reason" => "none_due",
            "next_review_on" => decision["review_on"]
          }
        end

      {:error, reason} ->
        %{"available" => false, "decision" => nil, "reason" => reason_text(reason)}
    end
  end

  @doc "The bucket in use."
  @spec bucket(keyword()) :: String.t()
  def bucket(opts \\ []) do
    Keyword.get(opts, :bucket) ||
      Application.get_env(:bot_army_intelligence, :intelligence_decision_bucket) ||
      @default_bucket
  end

  @doc "The stances an outcome may take."
  @spec stances() :: [String.t()]
  def stances, do: @stances

  defp extras(attrs, id) do
    with {:ok, question} <- optional_text(attrs, :question),
         {:ok, rationale} <- optional_text(attrs, :rationale),
         {:ok, trace_id} <- optional_text(attrs, :trace_id),
         {:ok, task_id} <- optional_text(attrs, :task_id),
         {:ok, decided_by} <- optional_text(attrs, :decided_by),
         {:ok, source} <- optional_text(attrs, :source),
         {:ok, first_move} <- optional_text(attrs, :first_move),
         {:ok, gates} <- gates(attrs),
         {:ok, metadata} <- metadata(attrs) do
      {:ok,
       %{
         "question" => question,
         "rationale" => rationale,
         "trace_id" => trace_id || id,
         "task_id" => task_id,
         "decided_by" => decided_by || "unknown",
         "source" => source || "sovereign",
         "first_move" => first_move,
         "gates" => gates,
         "metadata" => metadata
       }}
    end
  end

  defp decorate(decision, outcomes, now) do
    outcomes = Enum.sort_by(outcomes, & &1["observed_at"])
    latest = List.last(outcomes)
    status = if latest, do: latest["stance"], else: "open"
    today = DateTime.to_date(now)
    review_on = date(decision["review_on"])
    decided_on = date(decision["decided_at"])

    Map.merge(decision, %{
      "status" => status,
      "outcomes" => outcomes,
      "outcome_count" => length(outcomes),
      "latest_outcome" => latest,
      "is_due" => unresolved_status?(status) and due?(review_on, today),
      "age_days" => diff(today, decided_on),
      "days_overdue" => overdue(today, review_on, status)
    })
  end

  defp card(decision) do
    %{
      "id" => decision["id"],
      "statement" => decision["statement"],
      "expected_outcome" => decision["expected_outcome"],
      "question" => decision["question"],
      "rationale" => decision["rationale"],
      "first_move" => decision["first_move"],
      "status" => decision["status"],
      "latest_outcome" => decision["latest_outcome"],
      "review_on" => decision["review_on"],
      "decided_at" => decision["decided_at"],
      "age_days" => decision["age_days"],
      "days_overdue" => decision["days_overdue"],
      "trace_id" => decision["trace_id"],
      "task_id" => decision["task_id"],
      "gates" => decision["gates"]
    }
  end

  defp count(decisions) do
    Enum.reduce(
      decisions,
      %{
        "decisions" => 0,
        "open" => 0,
        "held" => 0,
        "reversed" => 0,
        "inconclusive" => 0,
        "due" => 0
      },
      fn decision, counts ->
        counts = Map.update!(counts, "decisions", &(&1 + 1))
        counts = Map.update(counts, decision["status"], 1, &(&1 + 1))
        if decision["is_due"], do: Map.update!(counts, "due", &(&1 + 1)), else: counts
      end
    )
  end

  defp unresolved?(decision), do: unresolved_status?(decision["status"])

  defp unresolved_status?(status), do: status in ["open", "inconclusive"]

  defp due?(nil, _today), do: false
  defp due?(review_on, today), do: Date.compare(review_on, today) != :gt

  defp overdue(_today, _review_on, status) when status not in ["open", "inconclusive"], do: 0

  defp overdue(today, review_on, _status) do
    case diff(today, review_on) do
      nil -> 0
      days -> max(days, 0)
    end
  end

  defp diff(_today, nil), do: nil
  defp diff(today, date), do: Date.diff(today, date)

  defp date(nil), do: nil
  defp date(%Date{} = date), do: date

  defp date(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} -> DateTime.to_date(datetime)
      {:error, _reason} -> iso_date(value)
    end
  end

  defp date(_), do: nil

  defp iso_date(value) do
    case Date.from_iso8601(value) do
      {:ok, date} -> date
      {:error, _reason} -> nil
    end
  end

  defp read_decision(id, opts), do: read(decision_key(id), opts)

  defp outcomes(decision_id, opts) do
    with {:ok, contents} <- read_contents(opts) do
      rows =
        contents
        |> values("outcomes.#{decision_id}.", @outcome_kind)
        |> Enum.sort_by(& &1["observed_at"])

      {:ok, rows}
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
      case store(opts).contents(conn, bucket(opts), batch: 250) do
        {:ok, contents} when is_map(contents) ->
          {:ok, contents}

        {:error, reason} ->
          if missing_stream?(reason), do: {:ok, %{}}, else: {:error, {:store, reason}}
      end
    end
  end

  defp write(key, value, opts) do
    with {:ok, conn} <- connection(opts) do
      body = Jason.encode!(value)
      store = store(opts)

      case store.put_value(conn, bucket(opts), key, body, timeout: @timeout_ms) do
        :ok ->
          {:ok, value}

        {:error, first_reason} ->
          _ = store.create_bucket(conn, bucket(opts), history: 5, storage: :file)

          case store.put_value(conn, bucket(opts), key, body, timeout: @timeout_ms) do
            :ok -> {:ok, value}
            {:error, reason} -> {:error, {:store, reason || first_reason}}
          end
      end
    end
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

  defp values(contents, prefix, kind) do
    contents
    |> Enum.filter(fn {key, _} -> String.starts_with?(key, prefix) end)
    |> Enum.map(fn {_key, body} -> decode(body) end)
    |> Enum.reject(&is_nil/1)
    |> Enum.filter(&(&1["kind"] == kind))
  end

  defp decode(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, map} when is_map(map) -> map
      _ -> nil
    end
  end

  defp decode(_), do: nil

  defp decision_key(id), do: "decisions." <> id
  defp outcome_key(decision_id, id), do: "outcomes.#{decision_id}." <> id

  defp id(attrs) do
    case fetch(attrs, :id) do
      nil -> {:ok, UUID.uuid4()}
      value -> valid_id(value)
    end
  end

  defp valid_id(value) when is_binary(value) do
    value = String.trim(value)

    if value != "" and byte_size(value) <= 128 and Regex.match?(@id_regex, value) do
      {:ok, value}
    else
      {:error, {:invalid_id, value}}
    end
  end

  defp valid_id(value), do: {:error, {:invalid_id, value}}

  defp text(attrs, key) do
    case fetch(attrs, key) do
      value when is_binary(value) ->
        value = String.trim(value)

        cond do
          value == "" -> {:error, {:missing, key}}
          byte_size(value) > @max_text -> {:error, {:too_large, key, @max_text}}
          true -> {:ok, value}
        end

      nil ->
        {:error, {:missing, key}}

      _ ->
        {:error, {:invalid, key}}
    end
  end

  defp followed(opts) do
    case fetch(opts, :followed) do
      nil -> {:ok, nil}
      value when is_boolean(value) -> {:ok, value}
      _ -> {:error, {:invalid, :followed}}
    end
  end

  defp optional_text(attrs, key) do
    case fetch(attrs, key) do
      nil ->
        {:ok, nil}

      value when is_binary(value) ->
        value = String.trim(value)

        cond do
          value == "" -> {:ok, nil}
          byte_size(value) > @max_text -> {:error, {:too_large, key, @max_text}}
          true -> {:ok, value}
        end

      _ ->
        {:error, {:invalid, key}}
    end
  end

  defp gates(attrs) do
    case fetch(attrs, :gates) do
      nil ->
        {:ok, []}

      list when is_list(list) ->
        cond do
          length(list) > @max_gates -> {:error, {:too_many, :gates, @max_gates}}
          Enum.all?(list, &is_map/1) -> {:ok, list}
          true -> {:error, {:invalid, :gates}}
        end

      _ ->
        {:error, {:invalid, :gates}}
    end
  end

  defp evidence(attrs) do
    case fetch(attrs, :evidence) do
      nil ->
        {:ok, []}

      list when is_list(list) ->
        cond do
          length(list) > @max_evidence -> {:error, {:too_many, :evidence, @max_evidence}}
          encoded_size(list) > @max_metadata -> {:error, {:too_large, :evidence, @max_metadata}}
          true -> {:ok, list}
        end

      _ ->
        {:error, {:invalid, :evidence}}
    end
  end

  defp metadata(attrs) do
    case fetch(attrs, :metadata) do
      nil ->
        {:ok, %{}}

      map when is_map(map) ->
        if encoded_size(map) <= @max_metadata,
          do: {:ok, map},
          else: {:error, {:too_large, :metadata, @max_metadata}}

      _ ->
        {:error, {:invalid, :metadata}}
    end
  end

  defp encoded_size(value) do
    value |> Jason.encode!() |> byte_size()
  rescue
    _ -> 1_000_000
  end

  defp stance(value) when is_binary(value) do
    value = value |> String.trim() |> String.downcase()

    if value in @stances, do: {:ok, value}, else: {:error, {:invalid, :stance}}
  end

  defp stance(value), do: {:error, {:invalid, :stance, value}}

  defp timestamp(attrs, key, default) do
    case fetch(attrs, key) do
      nil ->
        {:ok, Timestamp.utc_iso8601(default)}

      %DateTime{} = datetime ->
        {:ok, Timestamp.utc_iso8601(datetime)}

      value when is_binary(value) ->
        case DateTime.from_iso8601(value) do
          {:ok, datetime, _offset} -> {:ok, Timestamp.utc_iso8601(datetime)}
          {:error, reason} -> {:error, {:invalid_time, reason}}
        end

      value ->
        {:error, {:invalid_time, value}}
    end
  end

  defp review_on(attrs, decided_at) do
    case fetch(attrs, :review_on) do
      nil ->
        with {:ok, datetime, _offset} <- DateTime.from_iso8601(decided_at) do
          {:ok,
           datetime |> DateTime.to_date() |> Date.add(@default_review_days) |> Date.to_iso8601()}
        end

      %Date{} = date ->
        {:ok, Date.to_iso8601(date)}

      value when is_binary(value) ->
        case Date.from_iso8601(value) do
          {:ok, date} -> {:ok, Date.to_iso8601(date)}
          {:error, reason} -> {:error, {:invalid_date, reason}}
        end

      value ->
        {:error, {:invalid_date, value}}
    end
  end

  defp now(opts), do: Keyword.get(opts, :now, DateTime.utc_now())

  defp limit(opts) do
    case Keyword.get(opts, :limit, @default_limit) do
      value when is_integer(value) and value > 0 -> min(value, @max_list)
      _ -> @default_limit
    end
  end

  defp fetch(attrs, key) when is_map(attrs) do
    case Map.fetch(attrs, key) do
      {:ok, value} -> value
      :error -> Map.get(attrs, Atom.to_string(key))
    end
  end

  defp fetch(attrs, key) when is_list(attrs), do: Keyword.get(attrs, key)
  defp fetch(_attrs, _key), do: nil

  # Two failures, two blind spots: the broker is unreachable, or the bucket refused the
  # read. The room prints which one, because "no decisions recorded" and "could not
  # look" must not read the same on a screen.
  defp reason_text({:connection, reason}), do: describe_blind_spot("connection", reason)
  defp reason_text({:store, reason}), do: describe_blind_spot("store", reason)

  defp describe_blind_spot(kind, reason) do
    String.slice("#{kind}: #{inspect(reason)}", 0, 200)
  end

  defp missing_stream?(%{"code" => 404}), do: true
  defp missing_stream?(%{"err_code" => 10_059}), do: true
  defp missing_stream?(_reason), do: false
end
