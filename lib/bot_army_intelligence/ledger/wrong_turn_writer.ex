defmodule BotArmyIntelligence.Ledger.WrongTurnWriter do
  @moduledoc """
  Consumes wrong-turn events from NATS and writes them to Postgres.

  Moved here from `BotArmyClaudeBridge.NATS.WrongTurnLogger` (2026-12-09), with
  the subject unchanged: producers (the monorepo's `wrong_turn.py`) publish the
  enriched curated shape to `system.wrong_turns.log`, and this GenServer writes
  the canonical record to `wrong_turns_curated`. `model` is captured per entry so
  we can observe whether the acting model changes outcomes.

  One default is carried over unchanged on purpose: `who` falls back to
  `"healer"`, not `"unattributed"`. The friction writer stopped crediting a human
  who was not there; this one still does, and a move is not the place to change
  what a row says. It is a separate decision (and a separate backfill).
  """

  use GenServer
  require Logger

  alias BotArmyLibraryRuntime.NATS.Connection

  @table "wrong_turns_curated"

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(opts) do
    :ok = Connection.subscribe(["system.wrong_turns.log"])
    Logger.info("[WrongTurnWriter] Subscribed to system.wrong_turns.log")

    {:ok, %{repo: Keyword.get(opts, :repo, BotArmyIntelligence.Repo)}}
  end

  @impl true
  def handle_info({:msg, msg}, state) do
    if msg.topic == "system.wrong_turns.log" do
      handle_log_event(msg.body, state.repo)
    end

    {:noreply, state}
  end

  defp handle_log_event(payload, repo) do
    case Jason.decode(payload) do
      {:ok, decoded} when is_map(decoded) ->
        insert_curated(decoded, repo)

      {:ok, _} ->
        Logger.warning("[WrongTurnWriter] Non-map payload, skipping")

      {:error, reason} ->
        Logger.warning("[WrongTurnWriter] Failed to decode JSON payload: #{inspect(reason)}")
    end
  end

  @doc false
  def build_fields(data) do
    [
      ts: get_string(data, "ts") || default_iso(),
      date: get_string(data, "date"),
      error_class: get_string(data, "error_class"),
      reason: get_string(data, "reason"),
      who: get_string(data, "who") || "healer",
      model: get_string(data, "model"),
      task_id: get_string(data, "task_id"),
      status: get_string(data, "status") || "confirmed",
      lesson: get_string(data, "lesson"),
      inserted_at: DateTime.utc_now()
    ]
  end

  defp insert_curated(data, repo) do
    # Repo.insert_all RAISES on connection errors — an unrescued DB blip would
    # crash this GenServer and drop the in-flight NATS message (the pattern that
    # ate the right-turn backfill on 2026-09-04). Log-and-continue.
    try do
      {count, _} = repo.insert_all(@table, [build_fields(data)])

      if count == 0 do
        Logger.warning("[WrongTurnWriter] Insert returned 0 rows")
      end

      :ok
    rescue
      e ->
        Logger.error("[WrongTurnWriter] Postgres write failed: #{Exception.message(e)}")
    catch
      kind, reason ->
        Logger.error("[WrongTurnWriter] Postgres write failed (#{kind}): #{inspect(reason)}")
    end
  end

  defp get_string(map, key) do
    case Map.get(map, key) do
      nil -> nil
      # Curated tables use varchar(255) — overlong text raises 22001 and
      # drops the row (2026-09-07 sync probe). Cap defensively.
      v when is_binary(v) -> cap(v)
      v when is_atom(v) -> v |> Atom.to_string() |> cap()
      v -> v |> Jason.encode!() |> cap()
    end
  end

  defp cap(s), do: String.slice(s, 0, 255)

  defp default_iso do
    DateTime.utc_now() |> DateTime.to_iso8601()
  end
end
