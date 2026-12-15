defmodule BotArmyIntelligence.Activity do
  @moduledoc """
  What the fleet actually did: a rollup of the `outcomes.*` stream.

  `BotArmyLibraryRuntime.Outcomes.emit/5` publishes `outcomes.<bot>.<category>` and, until
  2026-12-15, nothing wrote those events down. They are fire-and-forget publishes; the only
  subscriber was GTD's `OutcomesConsumer`, listening to `outcomes.task.>`,
  `outcomes.decomposition.>` and `outcomes.context.>`, none of which a running bot
  publishes to. So the fleet had a vocabulary for work and no memory of it: a bot that
  stopped doing anything published nothing, and a bot with nothing to do published nothing,
  and the census could not tell them apart.

  `ActivityRecorder` subscribes `outcomes.>` and this module keeps one row per
  (bot, category, metric, day) in `outcome_activity` — `events`, `failures`, `refusals`,
  and when it was first and last seen.

  Three numbers, not one, because they answer different questions. `events` says someone
  knocked. `failures == events` says the bot tried and everything failed. **`refusals`
  is a fourth kind of fact and is not a failure**: the fleet spells a refused request as
  `value: 0` under a name that says the *request* was bad — `workout_log_invalid`,
  `chore_create_invalid`, `terrain.review.rejected`. The bot did not attempt the work it
  refused, so counting that as work that failed reports a stranger's empty body as the
  bot's bad day. Measured 2026-12-15: 22 `workout_log_invalid` events from callers who
  sent no `workout_type`, and a fleet that read as having failed 26 times while every
  successful door on it was answering in single-digit milliseconds.

  `value in [0, false]` is how the fleet spells a failure, and it is how a refusal is
  spelled too — so the metric's *name* is what separates them (`refusal?/1`). A metric
  called `workout_log_failed` is the bot's own failure; one called `workout_log_invalid`
  is a caller's.

  The window defaults to a week: shorter than that and a bot whose door is only knocked on
  paydays reads as dead, longer and a bot that broke yesterday still looks fine.
  """

  alias BotArmyIntelligence.Repo

  @default_hours 24 * 7
  @max_hours 24 * 90

  # A re-emit of the same (bot, category, metric) on the same day is a count, not a row:
  # the fleet emits per skip as well as per success, so the table has to be bounded by the
  # calendar rather than by how chatty a rule is. `first_at` is left alone on update for the
  # same reason the blackboard keeps a theory's first `created_at` — a counter that restamps
  # its own beginning cannot be read as a window.
  @upsert """
  INSERT INTO outcome_activity
    (bot_name, category, metric_name, day, events, failures, refusals, first_at, last_at, inserted_at, updated_at)
  VALUES ($1, $2, $3, $4, 1, $5, $6, $7, $8, now(), now())
  ON CONFLICT (bot_name, category, metric_name, day)
  DO UPDATE SET
    events = outcome_activity.events + 1,
    failures = outcome_activity.failures + EXCLUDED.failures,
    refusals = outcome_activity.refusals + EXCLUDED.refusals,
    last_at = GREATEST(outcome_activity.last_at, EXCLUDED.last_at),
    updated_at = now()
  """

  @window_sql """
  SELECT bot_name,
         SUM(events)::bigint AS events,
         SUM(failures)::bigint AS failures,
         SUM(refusals)::bigint AS refusals,
         COUNT(DISTINCT category)::bigint AS categories,
         MAX(last_at) AS last_at
  FROM outcome_activity
  WHERE last_at >= $1
  GROUP BY bot_name
  ORDER BY SUM(events) DESC, bot_name ASC
  """

  @known_sql """
  SELECT bot_name,
         SUM(events)::bigint AS events,
         SUM(refusals)::bigint AS refusals,
         MIN(first_at) AS first_at,
         MAX(last_at) AS last_at
  FROM outcome_activity
  GROUP BY bot_name
  ORDER BY MAX(last_at) DESC
  """

  @doc """
  Record one outcome event. Returns `{:ok, day}` when the rollup moved.

  An event that names no `bot_name`, `category` or `metric_name` is not attributable and
  returns `{:error, :unattributable}` — the caller counts it, the table does not guess.
  """
  def record(event, opts \\ [])

  def record(%{} = event, opts) do
    with {:ok, bot} <- text(event["bot_name"]),
         {:ok, category} <- text(event["category"]),
         {:ok, metric} <- text(event["metric_name"]) do
      at = emitted_at(event)
      day = DateTime.to_date(at)

      {failures, refusals} = counts(metric, event["value"])
      params = [bot, category, metric, day, failures, refusals, at, at]

      case (Keyword.get(opts, :repo) || Repo).query(@upsert, params) do
        {:ok, _} -> {:ok, day}
        {:error, reason} -> {:error, reason}
      end
    else
      :error -> {:error, :unattributable}
    end
  end

  def record(_event, _opts), do: {:error, :unattributable}

  @doc """
  The rollup over the last `:hours` (default a week, capped at 90 days).

  Returns `{:ok, report}` or `{:error, reason}`. `report["bots"]` covers the window;
  `report["known"]` is every bot that has ever been recorded, so a caller can tell
  "never emitted" (absent from both) from "stopped emitting" (in `known`, absent from
  `bots`).
  """
  def summary(opts \\ []) do
    hours = window_hours(Keyword.get(opts, :hours))
    repo = Keyword.get(opts, :repo) || Repo

    since =
      DateTime.utc_now() |> DateTime.add(-hours * 3600, :second) |> DateTime.truncate(:second)

    with {:ok, window} <- query(repo, @window_sql, [since]),
         {:ok, known} <- query(repo, @known_sql, []) do
      {:ok,
       %{
         "window_hours" => hours,
         "since" => DateTime.to_iso8601(since),
         "bots" =>
           Enum.map(window, fn row ->
             %{
               "name" => row["bot_name"],
               "events" => row["events"],
               "failures" => row["failures"],
               "refusals" => row["refusals"],
               "categories" => row["categories"],
               "last_at" => iso(row["last_at"])
             }
           end),
         "totals" => %{
           "events" => Enum.sum(Enum.map(window, &(&1["events"] || 0))),
           "failures" => Enum.sum(Enum.map(window, &(&1["failures"] || 0))),
           "refusals" => Enum.sum(Enum.map(window, &(&1["refusals"] || 0))),
           "bots" => length(window)
         },
         # When the first outcome this bot has ever stored was written. `nil` means the
         # recorder has never recorded one, which is a fact about the listener and not
         # about the fleet.
         "recorder_since" => earliest_first_at(known),
         "known" =>
           Enum.map(known, fn row ->
             %{
               "name" => row["bot_name"],
               "events" => row["events"],
               "refusals" => row["refusals"],
               "first_at" => iso(row["first_at"]),
               "last_at" => iso(row["last_at"])
             }
           end)
       }}
    end
  end

  # ISO-8601 with a fixed `Z` suffix sorts lexicographically, which is why the comparison
  # is a string comparison and not a second pass through Timex.
  defp earliest_first_at(rows) do
    case rows |> Enum.map(& &1["first_at"]) |> Enum.reject(&is_nil/1) do
      [] -> nil
      firsts -> firsts |> Enum.min() |> iso()
    end
  end

  defp query(repo, sql, params) do
    case repo.query(sql, params) do
      {:ok, %{columns: columns, rows: rows}} ->
        {:ok, Enum.map(rows, fn row -> columns |> Enum.zip(row) |> Map.new() end)}

      {:ok, other} ->
        {:error, {:unexpected_result, other}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  The window, in hours. A caller may ask for less; `nil`, a non-integer or a value past
  the cap is clamped, because "everything" is a window that cannot be compared to a week.
  """
  def window_hours(nil), do: @default_hours
  def window_hours(hours) when is_integer(hours) and hours > 0, do: min(hours, @max_hours)
  def window_hours(hours) when is_float(hours) and hours > 0, do: min(round(hours), @max_hours)
  def window_hours(_), do: @default_hours

  @doc "Default window in hours, for a caller that wants to print it."
  def default_hours, do: @default_hours

  defp text(value) when is_binary(value) and value != "", do: {:ok, value}
  defp text(value) when is_atom(value) and not is_nil(value), do: {:ok, Atom.to_string(value)}
  defp text(_), do: :error

  @doc """
  Whether this metric names a refusal — a request the bot would not act on.

  The name is the only signal there is: a refusal is published with `value: 0`, exactly
  like a failure. The last word of the metric says the *request* was bad, not the day.
  """
  @refusal_words ~w(invalid refused rejected denied)

  @spec refusal?(String.t() | nil) :: boolean()
  def refusal?(metric) when is_binary(metric) do
    # The fleet writes both `.` and `_` as a separator (`terrain.review.rejected`,
    # `workout_log_invalid`), so the word that decides is the last one in either spelling.
    metric |> String.split([".", "_"]) |> List.last() |> Kernel.in(@refusal_words)
  end

  def refusal?(_), do: false

  # The fleet spells a failed outcome as `value: 0` (and the boolean equivalent); a
  # success is `1`. Anything else — a rate, a count — is not a failure signal. A refusal
  # is spelled the same way and is split out by name, because a bot that declined an
  # empty request did not try and fail.
  defp counts(metric, value) do
    if value in [0, false] do
      if refusal?(metric), do: {0, 1}, else: {1, 0}
    else
      {0, 0}
    end
  end

  defp emitted_at(event) do
    case event["recorded_at"] do
      iso when is_binary(iso) ->
        case DateTime.from_iso8601(iso) do
          {:ok, at, _offset} -> DateTime.truncate(at, :second)
          _ -> now()
        end

      _ ->
        now()
    end
  end

  defp now, do: DateTime.truncate(DateTime.utc_now(), :second)

  defp iso(%DateTime{} = at), do: DateTime.to_iso8601(at)
  # A `utc_datetime` column comes back naive. It is UTC by construction — every write
  # goes through `DateTime.utc_now/0` — so the `Z` is a statement about the writer, and
  # leaving it off would render a UTC instant as local time in every reader.
  defp iso(%NaiveDateTime{} = at),
    do: at |> DateTime.from_naive!("Etc/UTC") |> DateTime.to_iso8601()

  defp iso(%Date{} = day),
    do: day |> DateTime.new!(~T[00:00:00], "Etc/UTC") |> DateTime.to_iso8601()

  defp iso(nil), do: nil
  defp iso(other), do: to_string(other)
end
