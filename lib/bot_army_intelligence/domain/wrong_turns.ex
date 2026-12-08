defmodule BotArmyIntelligence.Domain.WrongTurns do
  @moduledoc """
  The one strict reader for the wrong-turn ledger.

  Wrong turns live in Postgres (`wrong_turns_curated`). `RightTurns.recent/1` is
  deliberately fail-soft for chat context; this reader exists because a lesson
  that has gone missing is not the same thing as a lesson that never existed.
  `recent_strict/1` returns `{:error, {:read_failed, table, reason}}` when the
  table cannot be read, so a caller that claims to have checked the ledger can
  say *which* source failed instead of quietly drawing a calm picture over it.

  Every reader still shares `map_rows/2` and the same column list, so the wire
  shape cannot drift between the `bridge.wrong_turns.list` façade and the
  collective-memory path.
  """

  alias BotArmyIntelligence.Domain.TextMatch

  @default_limit 100
  @max_rows 500
  @columns "id, ts, date, error_class, reason, who, model, task_id, status, lesson"

  @doc """
  Recent wrong turns, newest first, failing soft to `[]`.
  """
  def recent_deduped(opts \\ []) do
    recent_strict(Keyword.put(opts, :dedupe, true))
  end

  def recent(opts \\ []) do
    case recent_strict(opts) do
      {:ok, turns} -> turns
      {:error, _reason} -> []
    end
  end

  @doc """
  Recent wrong turns, newest first, or a named read failure.

  Options: `:limit`, `:query` (case-insensitive substring over the whole row),
  `:who`, `:model`, `:class`, `:task_id`, and `:repo` for tests.
  """
  def recent_strict(opts \\ []) do
    opts =
      if is_integer(opts[:limit]) and opts[:limit] > 0 do
        opts
      else
        Keyword.put(opts, :limit, @default_limit)
      end

    repo = Keyword.get(opts, :repo) || BotArmyIntelligence.Repo

    "SELECT #{@columns} FROM wrong_turns_curated ORDER BY ts DESC LIMIT #{@max_rows}"
    |> repo.query()
    |> case do
      {:ok, %{rows: rows}} when is_list(rows) ->
        {:ok, map_rows(rows, opts)}

      {:ok, other} ->
        {:error, {:read_failed, "wrong_turns_curated", {:unexpected_result, other}}}

      {:error, reason} ->
        {:error, {:read_failed, "wrong_turns_curated", reason}}
    end
  rescue
    error -> {:error, {:read_failed, "wrong_turns_curated", Exception.message(error)}}
  catch
    kind, reason -> {:error, {:read_failed, "wrong_turns_curated", {kind, reason}}}
  end

  @doc false
  def map_rows(rows, opts) do
    rows
    |> Enum.map(&row_to_map/1)
    |> Enum.reject(&Map.has_key?(&1, "error"))
    |> filter(opts)
    |> dedupe(opts)
    |> apply_limit(opts[:limit])
  end

  defp filter(turns, opts) do
    turns
    |> Enum.filter(fn turn ->
      (opts[:who] == nil or turn["who"] == opts[:who]) and
        (opts[:model] == nil or turn["model"] == opts[:model]) and
        (opts[:class] == nil or turn["error_class"] == opts[:class]) and
        (opts[:task_id] == nil or turn["task_id"] == opts[:task_id])
    end)
    |> filter_by_query(opts[:query])
  end

  defp filter_by_query(turns, query) when is_binary(query) and query != "" do
    Enum.filter(turns, &TextMatch.matches?(&1, query))
  end

  defp filter_by_query(turns, _query), do: turns

  defp dedupe(turns, opts) do
    if opts[:dedupe] do
      turns
      |> Enum.group_by(fn t -> {t["error_class"], t["reason"]} end)
      |> Enum.map(fn {_key, group} ->
        group
        |> hd()
        |> Map.put("count", length(group))
      end)
      |> Enum.sort_by(& &1["ts"], :desc)
    else
      turns
    end
  end

  defp apply_limit(turns, limit) when is_integer(limit) and limit > 0,
    do: Enum.take(turns, limit)

  defp apply_limit(turns, _limit), do: turns

  defp row_to_map([id, ts, date, error_class, reason, who, model, task_id, status, lesson]) do
    %{
      "id" => id,
      "ts" => ts,
      "date" => date,
      "error_class" => error_class,
      "reason" => reason,
      "who" => who,
      "model" => model,
      "task_id" => task_id,
      "status" => status,
      "lesson" => lesson
    }
  end

  defp row_to_map(row), do: %{"error" => "unexpected row format: #{inspect(row)}"}
end
