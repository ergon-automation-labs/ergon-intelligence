defmodule BotArmyIntelligence.DecisionAudit do
  @moduledoc """
  A small, honest read of whether decisions are actually closing.

  This is not a score and not a dashboard. It answers four questions an
  operator can act on:

    * are decisions being observed, or only recorded?
    * how long does a decision take to close?
    * when a decision names a first move, was that move followed?
    * when it was not, what reason was given?

  The audit reads the same append-only `DecisionLedger` the review card reads.
  It adds no store and no mutable counter. An unreadable ledger is reported as
  `available: false` with a named reason, never as a quiet zero.
  """

  alias BotArmyIntelligence.DecisionLedger
  alias BotArmyLibraryRuntime.Timestamp

  @schema_version "1.0"
  @kind "intelligence.decision_audit"
  @default_limit 100
  @stale_days 14
  @max_reasons 5
  @closed ~w(held reversed)
  @unresolved ~w(open inconclusive)

  @doc """
  Build the audit from the decision ledger.

  Options are passed through to `DecisionLedger.list/1` (`:conn`, `:kv`,
  `:bucket`, `:now`). The result is always `{:ok, map()}`: an unreadable ledger
  is a named blind spot, not a failed audit.
  """
  @spec report(keyword()) :: {:ok, map()}
  def report(opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())

    case DecisionLedger.list(Keyword.put(opts, :limit, @default_limit)) do
      {:ok, decisions} -> {:ok, build(decisions, now)}
      {:error, reason} -> {:ok, unavailable(now, reason)}
    end
  end

  @doc "Build the audit from already-read decisions."
  @spec build([map()], DateTime.t()) :: map()
  def build(decisions, %DateTime{} = now) when is_list(decisions) do
    closed = Enum.filter(decisions, &closed?/1)
    observed = Enum.count(decisions, &(&1["outcome_count"] > 0))
    counts = counts(decisions)
    close_hours = median(Enum.map(closed, &close_hours/1))
    stale = Enum.count(decisions, &stale?/1)
    moves = first_move(decisions)
    reasons = rejection_reasons(decisions)

    %{
      "schema_version" => @schema_version,
      "kind" => @kind,
      "as_of" => Timestamp.utc_iso8601(now),
      "available" => true,
      "window" => %{"limit" => @default_limit, "decisions" => length(decisions)},
      "counts" => counts,
      "closure_rate" => rate(length(closed), length(decisions)),
      "median_close_hours" => close_hours,
      "stale_open" => stale,
      "first_move" => moves,
      "rejection_reasons" => reasons,
      "headline" => headline(counts, observed, close_hours, moves),
      "lines" => lines(counts, close_hours, stale, moves, reasons),
      "note" => note(length(decisions), observed)
    }
  end

  defp counts(decisions) do
    Enum.reduce(decisions, zero_counts(), fn decision, counts ->
      counts = Map.update!(counts, "decisions", &(&1 + 1))
      counts = Map.update(counts, decision["status"], 1, &(&1 + 1))
      if decision["is_due"], do: Map.update!(counts, "due", &(&1 + 1)), else: counts
    end)
  end

  defp zero_counts do
    %{
      "decisions" => 0,
      "open" => 0,
      "held" => 0,
      "reversed" => 0,
      "inconclusive" => 0,
      "due" => 0
    }
  end

  defp first_move(decisions) do
    tracked = Enum.filter(decisions, &tracked_move?/1)
    followed = Enum.count(tracked, &(latest(&1)["followed"] == true))
    not_followed = Enum.count(tracked, &(latest(&1)["followed"] == false))
    decided = followed + not_followed

    %{
      "tracked" => length(tracked),
      "followed" => followed,
      "not_followed" => not_followed,
      "unreported" => length(tracked) - decided,
      "follow_through_rate" => rate(followed, decided)
    }
  end

  defp tracked_move?(decision) do
    case decision["first_move"] do
      value when is_binary(value) and value != "" -> true
      _ -> false
    end
  end

  defp rejection_reasons(decisions) do
    decisions
    |> Enum.flat_map(&rejection_reason/1)
    |> Enum.frequencies()
    |> Enum.sort_by(fn {reason, count} -> {-count, reason} end)
    |> Enum.take(@max_reasons)
    |> Enum.map(fn {reason, count} -> %{"reason" => reason, "count" => count} end)
  end

  defp rejection_reason(decision) do
    case latest(decision) do
      %{"followed" => false, "rejection_reason" => reason}
      when is_binary(reason) and reason != "" ->
        [reason]

      _ ->
        []
    end
  end

  defp close_hours(decision) do
    with %{"observed_at" => observed} <- latest(decision),
         %DateTime{} = decided <- parse(decision["decided_at"]),
         %DateTime{} = observed <- parse(observed) do
      DateTime.diff(observed, decided, :second) / 3_600
    else
      _ -> nil
    end
  end

  defp median(values) do
    values = values |> Enum.reject(&is_nil/1) |> Enum.sort()

    case values do
      [] ->
        nil

      _ ->
        count = length(values)
        middle = div(count, 2)

        value =
          if rem(count, 2) == 1 do
            Enum.at(values, middle)
          else
            (Enum.at(values, middle - 1) + Enum.at(values, middle)) / 2
          end

        Float.round(value, 1)
    end
  end

  defp stale?(decision) do
    decision["status"] in @unresolved and is_integer(decision["age_days"]) and
      decision["age_days"] >= @stale_days
  end

  defp closed?(decision), do: decision["status"] in @closed

  defp latest(decision) do
    case decision["latest_outcome"] do
      %{} = outcome -> outcome
      _ -> %{}
    end
  end

  defp parse(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} -> datetime
      {:error, _reason} -> nil
    end
  end

  defp parse(_value), do: nil

  defp rate(_part, 0), do: nil
  defp rate(part, whole), do: Float.round(part / whole, 3)

  defp headline(counts, 0, _median, _moves) do
    "#{counts["decisions"]} decisions recorded; none has an outcome yet."
  end

  defp headline(%{"decisions" => total} = counts, _observed, median, moves) do
    "#{closed_count(counts)} of #{total} decisions closed; median #{hours(median)}; first move followed #{moves["followed"]} of #{decided_count(moves)}."
  end

  defp lines(counts, median, stale, moves, reasons) do
    [
      "Decisions: #{counts["decisions"]} recorded, #{closed_count(counts)} closed, #{counts["open"]} open, #{counts["inconclusive"]} inconclusive.",
      "Time to close: #{hours(median)}.",
      "First move: #{moves["followed"]} followed, #{moves["not_followed"]} rejected, #{moves["unreported"]} unreported.",
      "Stale open: #{stale} older than #{@stale_days} days."
    ] ++ rejection_line(reasons)
  end

  defp rejection_line([%{"reason" => reason, "count" => count} | _]) do
    ["Most common rejection: “#{reason}” (#{count})."]
  end

  defp rejection_line(_reasons), do: []

  defp closed_count(counts), do: counts["held"] + counts["reversed"]
  defp decided_count(moves), do: moves["followed"] + moves["not_followed"]
  defp hours(nil), do: "no closed decisions yet"
  defp hours(value), do: "#{value} h"

  defp note(0, _observed) do
    "No decisions have been recorded yet; an empty ledger is not evidence the intelligence is working."
  end

  defp note(_decisions, 0) do
    "No outcomes have been recorded yet; closure and follow-through are not measurable."
  end

  defp note(_decisions, _observed) do
    "Counts cover the newest #{@default_limit} decisions; an outcome is the only thing that closes a decision."
  end

  defp unavailable(now, reason) do
    %{
      "schema_version" => @schema_version,
      "kind" => @kind,
      "as_of" => Timestamp.utc_iso8601(now),
      "available" => false,
      "reason" => reason_text(reason),
      "counts" => zero_counts(),
      "headline" => "The decision ledger could not be read.",
      "lines" => [],
      "note" => "The decision ledger could not be read; this is a blind spot, not a zero."
    }
  end

  # Two failures, two blind spots: the broker is unreachable, or the bucket refused the
  # read. The room prints which one, because "no decisions recorded" and "could not
  # look" must not read the same on a screen.
  defp reason_text({:connection, reason}), do: describe_blind_spot("connection", reason)
  defp reason_text({:store, reason}), do: describe_blind_spot("store", reason)

  defp describe_blind_spot(kind, reason) do
    String.slice("#{kind}: #{inspect(reason)}", 0, 200)
  end
end
