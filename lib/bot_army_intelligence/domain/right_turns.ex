defmodule BotArmyIntelligence.Domain.RightTurns do
  @moduledoc """
  The one reader for the wins ledger.

  Wins live in Postgres (`right_turns_curated`): the monorepo `right_turn.py`
  publishes `system.right_turns.log`, `RightTurnLogger` writes the row, and every
  reader goes through here — the `bridge.right_turns.list` façade and the chat
  orchestrator's "wins" context both call `recent/1`.

  It exists because the bridge used to answer "what went right lately?" by reading
  a note file in the operator's home directory
  (`~/Documents/personal_os/.../right-turns.md`). That path is iCloud-managed; when
  the file provider wedges, a read blocks forever with no error, and the bridge's
  chat path is one of the things it takes down with it (the same wedge that stalls
  para — docs/runbooks/KNOWN_ISSUE_PARA_FS_BLOCKS_ON_ICLOUD_DOCUMENTS.md). A query
  to a table cannot wedge on a filesystem, and the answer no longer depends on
  which machine is asking.

  Reads are fail-soft: a database that cannot be reached yields `[]`, never an
  exception in the middle of building a chat reply.
  """

  alias BotArmyIntelligence.Domain.TextMatch

  @default_limit 100
  @prompt_limit 20
  @columns "id, ts, date, who, entry, model, task_id, source"

  @doc """
  Recent wins, newest first.

  Options: `:limit`, `:query` (case-insensitive substring over the whole row),
  `:who`, `:model`.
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
  Recent wins, newest first, or a named read failure.

  Same options as `recent/1`, plus `:repo` for tests. A caller that wants to
  distinguish an empty ledger from an unreadable one must use this function.
  """
  def recent_strict(opts \\ []) do
    repo = Keyword.get(opts, :repo) || BotArmyIntelligence.Repo

    "SELECT #{@columns} FROM right_turns_curated ORDER BY ts DESC LIMIT #{@default_limit}"
    |> repo.query()
    |> case do
      {:ok, %{rows: rows}} when is_list(rows) ->
        {:ok, map_rows(rows, opts)}

      {:ok, other} ->
        {:error, {:read_failed, "right_turns_curated", {:unexpected_result, other}}}

      {:error, reason} ->
        {:error, {:read_failed, "right_turns_curated", reason}}
    end
  rescue
    error -> {:error, {:read_failed, "right_turns_curated", Exception.message(error)}}
  catch
    kind, reason -> {:error, {:read_failed, "right_turns_curated", {kind, reason}}}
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

  defp dedupe(turns, opts) do
    if opts[:dedupe] do
      turns
      |> Enum.group_by(fn t -> {t["who"], t["entry"]} end)
      |> Enum.map(fn {_k, group} -> hd(group) |> Map.put("count", length(group)) end)
      |> Enum.sort_by(& &1["ts"], :desc)
    else
      turns
    end
  end

  defp apply_limit(turns, limit) when is_integer(limit) and limit > 0,
    do: Enum.take(turns, limit)

  defp apply_limit(turns, _limit), do: turns

  @doc """
  The ledger as prompt lines — `[date] [who] entry`, oldest first so the newest win
  lands closest to the question — or `nil` when nothing has been recorded.

  `nil` rather than `""` on purpose: the caller omits the section entirely, so an
  empty ledger never renders as a heading with nothing under it.
  """
  def render(turns) when is_list(turns) do
    case turns do
      [] ->
        nil

      turns ->
        turns
        |> Enum.reverse()
        |> Enum.map(fn turn ->
          "[#{turn["date"]}] [#{turn["who"]}] #{turn["entry"]}"
        end)
        |> Enum.join("\n")
    end
  end

  def render(_turns), do: nil

  @doc "Recent wins rendered for a prompt, or `nil` when there are none."
  def prompt_lines(limit \\ @prompt_limit), do: render(recent(limit: limit))

  defp filter(turns, opts) do
    turns
    |> Enum.filter(fn turn ->
      (opts[:who] == nil or turn["who"] == opts[:who]) and
        (opts[:model] == nil or turn["model"] == opts[:model])
    end)
    |> filter_by_query(opts[:query])
  end

  defp filter_by_query(turns, query) when is_binary(query) and query != "" do
    Enum.filter(turns, &TextMatch.matches?(&1, query))
  end

  defp filter_by_query(turns, _query), do: turns

  defp row_to_map([id, ts, date, who, entry, model, task_id, source]) do
    %{
      "id" => id,
      "ts" => ts,
      "date" => date,
      "who" => who,
      "entry" => entry,
      "model" => model,
      "task_id" => task_id,
      "source" => source
    }
  end

  defp row_to_map(row), do: %{"error" => "unexpected row format: #{inspect(row)}"}
end
