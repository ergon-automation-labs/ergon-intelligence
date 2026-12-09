defmodule BotArmyIntelligence.Ledger.RightTurnWriter do
  @moduledoc """
  Consumes right-turn (win) events from NATS and writes them to Postgres.

  Moved here from `BotArmyClaudeBridge.NATS.RightTurnLogger` (2026-12-09), with
  the subject unchanged: producers (the monorepo's `right_turn.py`) publish to
  `system.right_turns.log`, and this GenServer writes the canonical record to
  `right_turns_curated`. Capture remains manual-only by charter
  (right-turns.md: "No capture hooks, ever") — this consumer stores wins humans
  noticed; it never generates them.

  `model` is captured per entry so we can observe whether the acting model
  changes outcomes, mirroring friction_points_curated/wrong_turns_curated.

  Note the `entry` column is `text` (migration 20260904120000), so this writer —
  unlike its two siblings — does not truncate at 255 characters. That asymmetry
  is the schema's, not an oversight: entries are prose sentences.
  """

  use GenServer
  require Logger

  alias BotArmyLibraryRuntime.NATS.Connection

  @table "right_turns_curated"

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(opts) do
    :ok = Connection.subscribe(["system.right_turns.log"])
    Logger.info("[RightTurnWriter] Subscribed to system.right_turns.log")

    {:ok, %{repo: Keyword.get(opts, :repo, BotArmyIntelligence.Repo)}}
  end

  @impl true
  def handle_info({:msg, msg}, state) do
    if msg.topic == "system.right_turns.log" do
      handle_log_event(msg.body, state.repo)
    end

    {:noreply, state}
  end

  defp handle_log_event(payload, repo) do
    case Jason.decode(payload) do
      {:ok, decoded} when is_map(decoded) ->
        insert_curated(decoded, repo)

      {:ok, _} ->
        Logger.warning("[RightTurnWriter] Non-map payload, skipping")

      {:error, reason} ->
        Logger.warning("[RightTurnWriter] Failed to decode JSON payload: #{inspect(reason)}")
    end
  end

  @doc false
  def build_fields(data) do
    [
      ts: get_string(data, "ts") || default_iso(),
      date: get_string(data, "date"),
      who: get_string(data, "who") || "Together",
      entry: get_string(data, "entry"),
      model: get_string(data, "model"),
      task_id: get_string(data, "task_id"),
      source: get_string(data, "source") || "manual",
      inserted_at: DateTime.utc_now()
    ]
  end

  defp insert_curated(data, repo) do
    # Repo.insert_all RAISES on connection errors ({:error, _} tuples never
    # happen) — an unrescued DB blip would crash this GenServer, drop the
    # in-flight NATS message, and force a resubscribe (observed 2026-09-04:
    # DBConnection errors over the pgbouncer tunnel crash-looped the consumer
    # and ate ~90% of a history backfill burst). Log-and-continue instead:
    # NATS is at-most-once, so callers re-publish stragglers.
    try do
      {count, _} = repo.insert_all(@table, [build_fields(data)])

      if count == 0 do
        Logger.warning("[RightTurnWriter] Insert returned 0 rows")
      end

      :ok
    rescue
      e ->
        Logger.error("[RightTurnWriter] Postgres write failed: #{Exception.message(e)}")
    catch
      kind, reason ->
        Logger.error("[RightTurnWriter] Postgres write failed (#{kind}): #{inspect(reason)}")
    end
  end

  defp get_string(map, key) do
    case Map.get(map, key) do
      nil -> nil
      v when is_binary(v) -> v
      v when is_atom(v) -> Atom.to_string(v)
      v -> Jason.encode!(v)
    end
  end

  defp default_iso do
    DateTime.utc_now() |> DateTime.to_iso8601()
  end
end
