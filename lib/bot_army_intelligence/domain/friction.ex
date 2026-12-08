defmodule BotArmyIntelligence.Domain.Friction do
  @moduledoc """
  The one strict reader for the friction-point ledger.

  Friction points live in Postgres (`friction_points_curated`). They are the
  third operator ledger: not a mistake and not a win, but a place where the
  work cost more than it should have. Collective memory reads them through this
  module so a tooling complaint cannot be silently confused with a lesson.

  The shape mirrors `WrongTurns`: `recent/1` fails soft to `[]` for callers that
  only need context, while `recent_strict/1` returns
  `{:error, {:read_failed, table, reason}}` so a caller that claims to have
  checked the ledger can name the source that failed.
  """

  alias BotArmyIntelligence.Domain.TextMatch

  @default_limit 100
  @max_rows 500

  @columns "id, ts, date, friction_class, reason, who, model, task_id, status, lesson"

  @doc """
  Recent friction points, newest first, failing soft to `[]`.
  """
  def recent_deduped(opts \\ []) do
    recent_strict(Keyword.put(opts, :dedupe, true))
  end

  def recent(opts \\ []) do
    case recent_strict(opts) do
      {:ok, points} -> points
      {:error, _reason} -> []
    end
  end

  @doc """
  Recent friction points, newest first, or a named read failure.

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

    "SELECT #{@columns} FROM friction_points_curated ORDER BY ts DESC LIMIT #{@max_rows}"
    |> repo.query()
    |> case do
      {:ok, %{rows: rows}} when is_list(rows) ->
        {:ok, map_rows(rows, opts)}

      {:ok, other} ->
        {:error, {:read_failed, "friction_points_curated", {:unexpected_result, other}}}

      {:error, reason} ->
        {:error, {:read_failed, "friction_points_curated", reason}}
    end
  rescue
    error -> {:error, {:read_failed, "friction_points_curated", Exception.message(error)}}
  catch
    kind, reason -> {:error, {:read_failed, "friction_points_curated", {kind, reason}}}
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

  defp filter(points, opts) do
    points
    |> Enum.filter(fn point ->
      (opts[:who] == nil or point["who"] == opts[:who]) and
        (opts[:model] == nil or point["model"] == opts[:model]) and
        (opts[:class] == nil or point["friction_class"] == opts[:class]) and
        (opts[:task_id] == nil or point["task_id"] == opts[:task_id])
    end)
    |> filter_by_query(opts[:query])
  end

  defp filter_by_query(points, query) when is_binary(query) and query != "" do
    Enum.filter(points, &TextMatch.matches?(&1, query))
  end

  defp filter_by_query(points, _query), do: points

  defp dedupe(points, opts) do
    if opts[:dedupe] do
      points
      |> Enum.group_by(fn p -> {p["friction_class"], p["reason"]} end)
      |> Enum.map(fn {_k, group} -> hd(group) |> Map.put("count", length(group)) end)
      |> Enum.sort_by(& &1["ts"], :desc)
    else
      points
    end
  end

  defp apply_limit(points, limit) when is_integer(limit) and limit > 0,
    do: Enum.take(points, limit)

  defp apply_limit(points, _limit), do: points

  defp row_to_map([
         id,
         ts,
         date,
         friction_class,
         reason,
         who,
         model,
         task_id,
         status,
         lesson
       ]) do
    %{
      "id" => id,
      "ts" => ts,
      "date" => date,
      "friction_class" => friction_class,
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
