defmodule BotArmyIntelligence.Sovereign.Watchdog do
  @moduledoc """
  The "Auto-Pilot" engine of the Sovereign Intelligence.
  Watches the fleet's state and the user's bio-signals to trigger proactive nudges.
  """

  use GenServer
  require Logger

  alias BotArmyLibraryRuntime.NATS.{Connection, Publisher}
  alias BotArmyIntelligence.NudgeStore

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    Logger.info("[Sovereign.Watchdog] Engaging Auto-Pilot...")
    # Start the ambient check loop (every 30 minutes)
    Process.send_after(self(), :ambient_check, 1_800_000)
    {:ok, %{subscriptions: [], latest_energy: nil}, {:continue, :connect}}
  end

  @impl true
  def handle_continue(:connect, state) do
    case GenServer.call(Connection, :get_connection, 5_000) do
      {:ok, conn} ->
        # Watch energy records, task completions, and pulse heartbeats
        subjects = [
          "wife_care.energy.record",
          "bridge.task.complete",
          "bridge.sovereign.nudge.clear"
        ]

        subs = Enum.map(subjects, fn s -> Connection.safe_sub(conn, self(), s) end)
        {:noreply, %{state | subscriptions: subs}}

      {:error, _} ->
        Process.send_after(self(), :connect_retry, 5_000)
        {:noreply, state}
    end
  end

  @impl true
  def handle_info(:connect_retry, state), do: {:noreply, state, {:continue, :connect}}

  @impl true
  def handle_info({:msg, msg}, state) do
    # The Watchdog doesn't act on every message, but analyzes patterns
    case msg.topic do
      "wife_care.energy.record" ->
        analyze_energy(msg.body)
        {:noreply, %{state | latest_energy: msg.body}}

      "bridge.task.complete" ->
        analyze_completion(msg.body)
        {:noreply, state}

      "bridge.sovereign.nudge.clear" ->
        BotArmyIntelligence.NudgeStore.clear_nudge()
        {:noreply, state}

      _ ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_info(:ambient_check, state) do
    Logger.info("[Sovereign.Watchdog] Performing ambient state check...")

    if state.latest_energy do
      analyze_energy(state.latest_energy)
    else
      Logger.info("[Sovereign.Watchdog] No energy history available for ambient check.")
    end

    # Schedule next check
    Process.send_after(self(), :ambient_check, 1_800_000)
    {:noreply, state}
  end

  defp analyze_energy(body) do
    case Jason.decode(body) do
      {:ok, payload} ->
        energy = Map.get(payload, "energy")
        _mood = Map.get(payload, "mood")

        # TRIGGER: Low energy + Low Mood = High-priority Vitality Nudge
        if energy in ["low", "exhausted"] do
          trigger_nudge(
            "vitality",
            "Your energy is dipping. A 5-minute reset or a glass of water now will unlock the next hour of focus."
          )
        end

      _ ->
        :ok
    end
  end

  defp analyze_completion(body) do
    case Jason.decode(body) do
      {:ok, payload} ->
        task_id = Map.get(payload, "task_id")

        Logger.info(
          "[Sovereign.Watchdog] Task completed: #{task_id}. Analyzing for experiment alignment..."
        )

        # Fetch task details to check if it's a Growth Experiment
        case fetch_task(task_id) do
          {:ok, task} ->
            if is_experiment?(task) do
              trigger_reflection_nudge(task)
            end

          {:error, _} ->
            :ok
        end

      _ ->
        :ok
    end
  end

  # `Publisher.request/3` rather than a hand-rolled `Gnat.request`: the watchdog runs on a
  # timer, and a request that takes the connection process down with it would silence the
  # loops it watches over. The reply is decoded for us and a dead broker is a returned
  # error, which is what `analyze_completion/1` already knows how to skip.
  defp fetch_task(task_id) do
    case Publisher.request("bridge.task.get", %{"task_id" => task_id}, timeout_ms: 5_000) do
      {:ok, %{"ok" => true, "task" => task}} when is_map(task) -> {:ok, task}
      {:ok, %{"ok" => true, "data" => %{"task" => task}}} when is_map(task) -> {:ok, task}
      {:ok, other} -> {:error, {:malformed_task, other}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp is_experiment?(task) do
    title = Map.get(task, "title", "")
    description = Map.get(task, "description", "")

    # Experiments are tagged with "EXP-" in title or description
    String.contains?(title, "EXP-") or String.contains?(description, "EXP-")
  end

  defp trigger_reflection_nudge(task) do
    title = Map.get(task, "title", "an experiment")

    message =
      "You just completed the experiment: '#{title}'. This is the perfect moment to reflect on the outcome while the signal is fresh."

    trigger_nudge("reflection", message)
  end

  defp trigger_nudge(category, message) do
    Logger.info("[Sovereign.Watchdog] Triggering Proactive Nudge: [#{category}] #{message}")

    payload = %{
      "category" => category,
      "message" => message,
      "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "vibe" => "Ambient"
    }

    NudgeStore.put_nudge(payload)
  end
end
