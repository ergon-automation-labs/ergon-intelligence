defmodule BotArmyIntelligence.Domain.LedgerHarvest do
  @moduledoc """
  Deterministic 30-day harvest of the three operator ledgers.

  Nexus Pulse needs a compact, auditable view of what the army learned from
  doing the work — not a second model's opinion about the work. This module
  reads the canonical Postgres tables (`wrong_turns_curated`,
  `right_turns_curated`, `friction_points_curated`) and returns facts:

    * counts by class, who, and model
    * lessons that repeat verbatim
    * the most recent evidence rows, short enough for a context packet
    * coverage and data-quality gaps

  It never calls an LLM, never assigns a score, and never fills a missing
  lesson with prose. A ledger read failure refuses the harvest: a report that
  silently reports zero wrong turns because Postgres was unreachable is worse
  than no report.

  The output is a plain map suitable for the
  `bridge.nexus.intelligence.ledger.harvest` door. `build/2` is pure so the
  aggregator can be tested without a database.

  Moved here from `BotArmyClaudeBridge.Nexus.LedgerHarvest` (2026-12-09) with the
  tables. It was the bridge's last direct reader of the three curated ledgers,
  and its 5,000-row scan is why the read could not become a row-shaped door:
  the aggregate is computed where the rows are, and the bridge asks for the
  report. The bridge keeps a 30-line shim under the same name, so `Decree`, the
  War Room and `bridge.nexus.ledger.harvest` did not change shape.
  """

  alias BotArmyIntelligence.Repo

  @schema_version "1.0"
  @default_days 30
  @max_days 365
  @max_rows 5_000
  @recent_limit 10
  @text_limit 240
  @lesson_limit 240

  @wrong_columns ~w(id ts date error_class reason who model task_id status lesson)
  @friction_columns ~w(id ts date friction_class reason who model task_id status lesson)
  @right_columns ~w(id ts date who entry model task_id source)

  @doc """
  Reads the ledgers and returns the report.

  Options:

    * `:days` — window size, default #{@default_days}; clamped to 1..#{@max_days}
    * `:today` — a `Date` used as the window end (tests and replays)
    * `:repo` — an Ecto repo-like module exposing `query/1` (tests)
  """
  def payload(opts \\ []) do
    today = Keyword.get(opts, :today, Date.utc_today())
    days = bounded_days(Keyword.get(opts, :days, @default_days))
    start = Date.add(today, -(days - 1))
    repo = Keyword.get(opts, :repo, Repo)

    case load(repo, start, today) do
      {:ok, data} -> {:ok, build(data, %{today: today, days: days, start: start})}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Builds the report from already-read ledger data.

  `data` is a map with `"wrong_turns"`, `"friction"`, and `"right_turns"`,
  each a coverage map produced by `decorate/3` (or equivalently
  `%{"rows" => rows, "truncated" => false}`).
  """
  def build(data, %{today: today, days: days, start: start}) do
    wrong_rows = data["wrong_turns"] |> rows_of() |> Enum.map(&put_date/1)
    friction_rows = data["friction"] |> rows_of() |> Enum.map(&put_date/1)
    # A row the writer could not read (`status="unparsed"`, 2026-12-09) is evidence
    # that a publisher is mis-shaped. It is still in the table and still scanned —
    # but it is not friction, so it must not move the per-day rate or the class mix.
    {friction_rows, unparsed_rows} =
      Enum.split_with(friction_rows, &(text(&1, "status") != "unparsed"))

    right_rows = data["right_turns"] |> rows_of() |> Enum.map(&put_date/1)
    wrong = section(wrong_rows, "error_class")
    friction = section(friction_rows, "friction_class")
    right = right_section(right_rows)
    undated = undated_count(data)

    %{
      "schema_version" => @schema_version,
      "kind" => "nexus.ledger_harvest",
      "as_of" => Date.to_iso8601(today),
      "window_days" => days,
      "window" => %{
        "start" => Date.to_iso8601(start),
        "end" => Date.to_iso8601(today)
      },
      "coverage" => %{
        "wrong_turns" => coverage(data["wrong_turns"]),
        "right_turns" => coverage(data["right_turns"]),
        "friction" => coverage(data["friction"])
      },
      "totals" => %{
        "wrong_turns" => wrong["count"],
        "right_turns" => right["count"],
        "friction" => friction["count"]
      },
      "wrong_turns" => wrong,
      "right_turns" => right,
      "friction" => friction,
      "common_failure_modes" => failure_modes(wrong_rows, friction_rows),
      "signals" =>
        signals(wrong_rows, friction_rows, wrong, friction, right, days, undated, unparsed_rows),
      "attention" => attention(wrong, wrong_rows, friction_rows, right, undated, unparsed_rows),
      "headline" => headline(wrong, friction, start, today)
    }
  end

  defp load(repo, start, today) do
    with {:ok, wrong} <- read(repo, "wrong_turns_curated", @wrong_columns),
         {:ok, friction} <- read(repo, "friction_points_curated", @friction_columns),
         {:ok, right} <- read(repo, "right_turns_curated", @right_columns) do
      {:ok,
       %{
         "wrong_turns" => decorate(wrong, start, today),
         "friction" => decorate(friction, start, today),
         "right_turns" => decorate(right, start, today)
       }}
    end
  end

  defp read(repo, table, columns) do
    sql = "SELECT #{Enum.join(columns, ", ")} FROM #{table} ORDER BY ts DESC LIMIT #{@max_rows}"

    case repo.query(sql) do
      {:ok, %{rows: rows}} when is_list(rows) ->
        {:ok,
         %{
           "rows" => Enum.map(rows, &row_map(&1, columns)),
           "truncated" => length(rows) >= @max_rows
         }}

      {:ok, other} ->
        {:error, {:unexpected_result, table, other}}

      {:error, reason} ->
        {:error, {:read_failed, table, reason}}
    end
  rescue
    error -> {:error, {:read_failed, table, error}}
  catch
    kind, reason -> {:error, {:read_failed, table, {kind, reason}}}
  end

  defp row_map(row, columns) when is_list(row), do: Map.new(Enum.zip(columns, row))
  defp row_map(row, _columns), do: %{"value" => row}

  defp decorate(%{"rows" => rows} = data, start, today) do
    normalized = Enum.map(rows, &put_date/1)
    dated = Enum.filter(normalized, &in_window?(&1, start, today))

    %{
      "rows" => dated,
      "scanned" => length(rows),
      "in_window" => length(dated),
      "undated" => Enum.count(normalized, &(date_of(&1) == nil)),
      "truncated" => Map.get(data, "truncated", false),
      "earliest" => earliest(dated),
      "latest" => latest(dated)
    }
  end

  defp put_date(row) do
    date = parse_date(Map.get(row, "date")) || parse_date(Map.get(row, "ts"))
    Map.put(row, "_date", date)
  end

  defp in_window?(%{"_date" => %Date{} = date}, start, today),
    do: Date.compare(date, start) != :lt and Date.compare(date, today) != :gt

  defp in_window?(_row, _start, _today), do: false

  defp date_of(row), do: Map.get(row, "_date")

  # Date structs are maps, and `Enum.min/2` compares them by term order — day
  # before month — so 2026-11-02 sorted as earlier than 2026-10-30. Compare the
  # ISO string, which is chronological.
  defp earliest(rows) do
    rows
    |> Enum.map(&date_of/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.min_by(&Date.to_iso8601/1, fn -> nil end)
  end

  defp latest(rows) do
    rows
    |> Enum.map(&date_of/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.max_by(&Date.to_iso8601/1, fn -> nil end)
  end

  defp section(rows, class_key) do
    %{
      "count" => length(rows),
      "by_class" => by_field(rows, class_key, "unclassified"),
      "by_model" => by_field(rows, "model", "unrecorded"),
      "by_who" => by_field(rows, "who", "unrecorded"),
      "recurring_lessons" => recurring_lessons(rows),
      "recent" => rows |> Enum.take(@recent_limit) |> Enum.map(&compact(&1, class_key))
    }
  end

  defp right_section(rows) do
    %{
      "count" => length(rows),
      "by_model" => by_field(rows, "model", "unrecorded"),
      "by_who" => by_field(rows, "who", "unrecorded"),
      "recent" => rows |> Enum.take(@recent_limit) |> Enum.map(&compact_right/1)
    }
  end

  defp rows_of(%{"rows" => rows}) when is_list(rows), do: rows
  defp rows_of(_data), do: []

  defp by_field(rows, field, fallback) do
    rows
    |> Enum.group_by(&field_value(&1, field, fallback))
    |> Enum.map(fn {value, group} ->
      %{
        "value" => value,
        "count" => length(group),
        "last_seen" => iso_date(latest(group))
      }
    end)
    |> Enum.sort_by(fn %{"value" => value, "count" => count} -> {-count, value} end)
  end

  defp field_value(row, field, fallback) do
    case Map.get(row, field) do
      value when is_binary(value) ->
        if String.trim(value) == "", do: fallback, else: value

      _ ->
        fallback
    end
  end

  defp recurring_lessons(rows) do
    rows
    |> Enum.filter(&(text(&1, "lesson") != nil))
    |> Enum.group_by(&normalize_text(&1["lesson"]))
    |> Enum.filter(fn {_key, group} -> length(group) > 1 end)
    |> Enum.map(fn {_key, group} ->
      %{
        "lesson" => truncate(text(hd(group), "lesson"), @lesson_limit),
        "count" => length(group),
        "last_seen" => iso_date(latest(group)),
        "ids" => group |> Enum.map(&Map.get(&1, "id")) |> Enum.reject(&is_nil/1) |> Enum.take(5)
      }
    end)
    |> Enum.sort_by(fn %{"lesson" => lesson, "count" => count} -> {-count, lesson} end)
    |> Enum.take(5)
  end

  defp failure_modes(wrong_rows, friction_rows) do
    (modes(wrong_rows, "wrong_turns", "error_class") ++
       modes(friction_rows, "friction", "friction_class"))
    |> Enum.sort_by(fn %{"source" => source, "class" => class, "count" => count} ->
      {-count, source, class}
    end)
    |> Enum.take(8)
  end

  defp modes(rows, ledger, class_key) do
    rows
    |> Enum.group_by(&field_value(&1, class_key, "unclassified"))
    |> Enum.map(fn {class, group} ->
      %{
        "source" => ledger,
        "class" => class,
        "count" => length(group),
        "last_seen" =>
          group
          |> Enum.map(&date_of/1)
          |> Enum.reject(&is_nil/1)
          |> Enum.max(fn -> nil end)
          |> iso_date(),
        "evidence_ids" =>
          group |> Enum.map(&Map.get(&1, "id")) |> Enum.reject(&is_nil/1) |> Enum.take(3),
        "recurring_lesson" => first_recurring_lesson(group)
      }
    end)
  end

  defp first_recurring_lesson(rows) do
    case recurring_lessons(rows) do
      [%{"lesson" => lesson} | _] -> lesson
      _ -> nil
    end
  end

  defp signals(wrong_rows, friction_rows, wrong, friction, right, days, undated, unparsed_rows) do
    %{
      "wrong_turns_per_day" => per_day(wrong["count"], days),
      "friction_per_day" => per_day(friction["count"], days),
      "right_turns_per_day" => per_day(right["count"], days),
      "wrong_turns_without_lesson" => Enum.count(wrong_rows, &(text(&1, "lesson") == nil)),
      "unclassified_friction" => Enum.count(friction_rows, &(text(&1, "friction_class") == nil)),
      "unparsed_friction" => length(unparsed_rows),
      "dominant_wrong_turn_class" => dominant_class(wrong),
      "dominant_friction_class" => dominant_class(friction),
      "undated_rows" => undated
    }
  end

  defp per_day(count, days), do: Float.round(count / max(days, 1), 2)

  defp dominant_class(%{"by_class" => [%{"value" => value, "count" => count} | _]}),
    do: %{"class" => value, "count" => count}

  defp dominant_class(_section), do: nil

  defp attention(wrong, wrong_rows, friction_rows, right, undated, unparsed_rows) do
    []
    |> append(dominant_attention(dominant_class(wrong)))
    |> append(friction_attention(Enum.count(friction_rows, &(text(&1, "friction_class") == nil))))
    |> append(unparsed_attention(Enum.count(unparsed_rows, &(date_of(&1) != nil))))
    |> append(lesson_attention(Enum.count(wrong_rows, &(text(&1, "lesson") == nil))))
    |> append(undated_attention(undated))
    |> append(right_attention(right["count"]))
  end

  defp append(acc, nil), do: acc
  defp append(acc, text), do: acc ++ [text]

  defp dominant_attention(%{"class" => class, "count" => count}) when count >= 3 do
    "Wrong turns in #{class} repeat #{count} times; read the recurring lesson before the next attempt."
  end

  defp dominant_attention(_), do: nil

  defp friction_attention(count) when count > 0,
    do: "#{count} friction rows have no class; they cannot join a failure mode until classified."

  defp friction_attention(_), do: nil

  defp unparsed_attention(count) when count > 0,
    do:
      "#{count} friction rows are marked unparsed: the writer could not read the publisher's " <>
        "shape, so they are evidence about a producer rather than about the work."

  defp unparsed_attention(_), do: nil

  defp lesson_attention(count) when count > 0,
    do:
      "#{count} wrong turns carry no lesson; the harvest can count them but cannot teach from them."

  defp lesson_attention(_), do: nil

  defp undated_attention(count) when count > 0,
    do: "#{count} ledger rows had no usable date and were excluded from the window."

  defp undated_attention(_), do: nil

  defp right_attention(0),
    do:
      "No right turns were logged in this window; the harvest cannot balance failures against wins."

  defp right_attention(_), do: nil

  defp headline(wrong, friction, start, today) do
    wrong_count = wrong["count"]
    friction_count = friction["count"]
    window = "#{Date.to_iso8601(start)}..#{Date.to_iso8601(today)}"

    cond do
      wrong_count == 0 and friction_count == 0 ->
        "No wrong turns or friction points were logged in #{window}."

      wrong_count == 0 ->
        "#{friction_count} friction points and no wrong turns were logged in #{window}."

      true ->
        dominant = dominant_class(wrong)

        "Between #{Date.to_iso8601(start)} and #{Date.to_iso8601(today)}, the ledgers hold " <>
          "#{wrong_count} wrong turns and #{friction_count} friction points; the most common " <>
          "wrong-turn class is #{dominant["class"]} (#{dominant["count"]})."
    end
  end

  defp undated_count(data) do
    ["wrong_turns", "friction", "right_turns"]
    |> Enum.map(fn key -> get_in_coverage(data[key]) end)
    |> Enum.sum()
  end

  defp get_in_coverage(%{"undated" => count}) when is_integer(count), do: count
  defp get_in_coverage(_coverage), do: 0

  defp coverage(nil) do
    %{
      "rows_scanned" => 0,
      "rows_in_window" => 0,
      "undated" => 0,
      "truncated" => false,
      "earliest" => nil,
      "latest" => nil
    }
  end

  defp coverage(data) do
    %{
      "rows_scanned" => Map.get(data, "scanned", 0),
      "rows_in_window" => Map.get(data, "in_window", 0),
      "undated" => Map.get(data, "undated", 0),
      "truncated" => Map.get(data, "truncated", false),
      "earliest" => iso_date(Map.get(data, "earliest")),
      "latest" => iso_date(Map.get(data, "latest"))
    }
  end

  defp compact(row, class_key) do
    %{
      "id" => Map.get(row, "id"),
      "date" => iso_date(date_of(row)),
      "class" => field_value(row, class_key, "unclassified"),
      "reason" => truncate(text(row, "reason"), @text_limit),
      "who" => Map.get(row, "who"),
      "model" => Map.get(row, "model"),
      "task_id" => Map.get(row, "task_id"),
      "lesson" => truncate(text(row, "lesson"), @lesson_limit)
    }
  end

  defp compact_right(row) do
    %{
      "id" => Map.get(row, "id"),
      "date" => iso_date(date_of(row)),
      "who" => Map.get(row, "who"),
      "entry" => truncate(text(row, "entry"), @text_limit),
      "model" => Map.get(row, "model"),
      "task_id" => Map.get(row, "task_id"),
      "source" => Map.get(row, "source")
    }
  end

  defp text(row, key) do
    case Map.get(row, key) do
      value when is_binary(value) ->
        if String.trim(value) == "", do: nil, else: value

      value when is_atom(value) and not is_nil(value) ->
        Atom.to_string(value)

      value when is_integer(value) or is_float(value) ->
        to_string(value)

      _ ->
        nil
    end
  end

  defp truncate(nil, _limit), do: nil

  defp truncate(value, limit) when is_binary(value) do
    if String.length(value) > limit do
      String.slice(value, 0, limit) <> "…"
    else
      value
    end
  end

  # No catch-all clause on purpose: dialyzer measured that nothing reaches `truncate/2`
  # with anything but `nil` or a binary, so a third clause would be a branch no caller
  # can take — and a branch no test can cover is a branch that rots.

  defp normalize_text(value) do
    value
    |> to_string()
    |> String.trim()
    |> String.replace(~r/\s+/, " ")
    |> String.downcase()
  end

  defp parse_date(%Date{} = date), do: date

  defp parse_date(value) when is_binary(value) do
    case value |> String.slice(0, 10) |> Date.from_iso8601() do
      {:ok, date} -> date
      _ -> nil
    end
  end

  defp parse_date(_value), do: nil

  defp iso_date(%Date{} = date), do: Date.to_iso8601(date)
  defp iso_date(_), do: nil

  defp bounded_days(days) when is_integer(days), do: days |> max(1) |> min(@max_days)
  defp bounded_days(days) when is_binary(days), do: bounded_days(parse_integer(days))
  defp bounded_days(_), do: @default_days

  defp parse_integer(value) do
    case Integer.parse(value) do
      {number, ""} -> number
      _ -> @default_days
    end
  end
end
