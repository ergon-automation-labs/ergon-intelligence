defmodule BotArmyIntelligence.Sieve.Digest do
  @moduledoc """
  The Sieve's reader: what crossed a line, in the last day, ready to be shown.

  `Sieve` decides a level and writes it to the board. This module is the other half of
  §4 of the design note — **Medium folds into the daily digest, High is worth
  interrupting someone for** — as data rather than prose. Until now a promotion row was
  durable and invisible: nothing read it, so a claim could recur five times in a week and
  the only way to find out was `promotions.list` with the right arguments.

  ## The level is read, never re-derived

  `tier` and `hits` travel on the promotion row precisely so a reader cannot disagree
  with the gate about what promoted. This module filters by level and sorts; it does not
  count evidence, does not know what a window is, and cannot promote anything. A digest
  that re-counted would be a second gate, and two gates is how "medium" starts meaning
  two different things on the same morning.

  ## A window, said out loud

  The default window is **24 hours** and it is returned with the answer (`since`,
  `window_hours`) so a card can say what it looked at instead of implying "everything".
  The brief runs on terminal open — several times a day — so a longer window would repeat
  the same promotions each time it ran and train the reader to skim. Yesterday's
  promotions are exactly what "while you were away" means.

  ## Nothing promoted is an answer

  An empty digest returns counts of 0 and the thresholds that would fill it
  (`needs`), so a surface can say *"nothing promoted in 24h — the gate needs 3 hits in 7
  days"* instead of printing a blank heading. A quiet gate and a broken gate look
  identical from the outside; the thresholds are how a reader tells them apart without
  leaving the card.
  """

  alias BotArmyIntelligence.{Blackboard, Sieve}

  @default_window_hours 24
  @default_limit 20

  # A statement on the board can be a paragraph. A digest line is read while walking to
  # the kitchen, so it gets a sentence and a half; the full statement is one
  # `theory.get` away and the theory id travels with it.
  @summary_chars 180

  @doc """
  Promotions at medium or above inside the window, split by level, newest first.

  Options: `:window_hours` (default #{@default_window_hours}), `:since` (an ISO string,
  overrides the window), `:limit` (default #{@default_limit}), `:board`, `:now`, plus the
  store's own options (`:conn`, `:kv`, …).
  """
  @spec build(keyword()) :: {:ok, map()} | {:error, term()}
  def build(opts \\ []) do
    board = Keyword.get(opts, :board, Blackboard)
    store_opts = Keyword.drop(opts, [:board, :limit, :window_hours, :since])
    now = Keyword.get(opts, :now, DateTime.utc_now())

    with {:ok, since} <- since(opts, now),
         {:ok, rows} <-
           board.list_promotions(
             [min_tier: "medium", since: DateTime.to_iso8601(since)] ++ store_opts
           ) do
      {:ok, shape(rows, since, now, limit(opts))}
    end
  end

  @doc "The thresholds a caller quotes when nothing was promoted."
  def needs, do: Sieve.thresholds()

  defp since(opts, now) do
    case Keyword.get(opts, :since) do
      nil ->
        # A JSON body arrives as `nil` for an absent field, and `Keyword.get/3` does not
        # treat a present-but-nil key as absent: the default would be shadowed and the
        # arithmetic below would raise. Ask for the value and default it here instead.
        case Keyword.get(opts, :window_hours) || @default_window_hours do
          hours when is_number(hours) and hours > 0 ->
            {:ok, DateTime.add(now, -round(hours * 3_600), :second)}

          other ->
            {:error, {:invalid, :window_hours, other}}
        end

      iso when is_binary(iso) ->
        case DateTime.from_iso8601(iso) do
          {:ok, at, _offset} -> {:ok, at}
          _ -> {:error, {:invalid, :since}}
        end

      _ ->
        {:error, {:invalid, :since}}
    end
  end

  defp limit(opts) do
    case Keyword.get(opts, :limit) do
      n when is_integer(n) and n > 0 -> n
      _ -> @default_limit
    end
  end

  defp shape(rows, since, now, limit) do
    high = rows |> Enum.filter(&(&1["tier"] == "high")) |> Enum.map(&line/1)
    medium = rows |> Enum.filter(&(&1["tier"] != "high")) |> Enum.map(&line/1)

    # High first: if a reader stops after one line, it should be the one that says
    # someone should look now.
    ordered = high ++ medium
    kept = Enum.take(ordered, limit)

    %{
      "generated_at" => DateTime.to_iso8601(now),
      "since" => DateTime.to_iso8601(since),
      "window_hours" => window_hours(since, now),
      "counts" => %{
        "high" => length(high),
        "medium" => length(medium),
        "total" => length(ordered)
      },
      "needs" => needs(),
      "high" => Enum.filter(kept, &(&1["tier"] == "high")),
      "medium" => Enum.filter(kept, &(&1["tier"] != "high")),
      "truncated" => length(kept) < length(ordered)
    }
  end

  defp line(promotion) do
    %{
      "theory_id" => promotion["theory_id"],
      "promotion_id" => promotion["id"],
      "tier" => promotion["tier"] || "medium",
      "hits" => promotion["hits"],
      "at" => promotion["created_at"],
      "by" => promotion["by"],
      "summary" => summary(promotion["statement"])
    }
  end

  defp summary(nil), do: nil

  defp summary(statement) when is_binary(statement) do
    if String.length(statement) <= @summary_chars do
      statement
    else
      String.slice(statement, 0, @summary_chars) |> String.trim_trailing() |> Kernel.<>("…")
    end
  end

  defp summary(_statement), do: nil

  # Reported from the window actually used (a caller may pass `since`), not from the
  # default it replaced: a card that says "24h" over a three-day window is a lie with a
  # round number in it.
  defp window_hours(since, now) do
    case DateTime.diff(now, since) do
      seconds when seconds > 0 -> Float.round(seconds / 3_600, 1)
      _ -> 0.0
    end
  end
end
