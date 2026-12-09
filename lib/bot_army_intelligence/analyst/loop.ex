defmodule BotArmyIntelligence.Analyst.Loop do
  @moduledoc """
  The operational loop for the Sovereign Analyst.

  Manages the periodic execution of the analysis pass and handles external
  trigger requests via NATS.
  """

  use GenServer
  require Logger

  alias BotArmyIntelligence.Analyst

  # Frequency of the background analysis pass.
  @default_interval :timer.hours(6)

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(opts) do
    interval = Keyword.get(opts, :interval, @default_interval)
    # The pass itself is injectable so the guard below can be tested with a pass
    # that raises. Production always gets the real one.
    analyze = Keyword.get(opts, :analyze, &Analyst.analyze_blackboard/0)
    schedule_analysis(interval)
    {:ok, %{interval: interval, analyze: analyze}}
  end

  @impl true
  def handle_info(:analyze, state) do
    Logger.info("[AnalystLoop] Periodic trigger: analyzing blackboard...")
    run_pass(state.analyze, "periodic")

    schedule_analysis(state.interval)
    {:noreply, state}
  end

  @impl true
  def handle_cast(:trigger_now, state) do
    Logger.info("[AnalystLoop] Manual trigger: analyzing blackboard now...")
    run_pass(state.analyze, "manual")
    {:noreply, state}
  end

  # A raise inside a pass used to kill the loop. The supervisor restarted it, and
  # `init/1` re-armed the timer six hours out — so a single bad row bought the
  # fleet another six hours of silence that looked like a healthy, quiet board.
  # The pass's failure is worth a log line; it is not worth the clock.
  defp run_pass(analyze, label) do
    try do
      analyze.()
    rescue
      e ->
        Logger.error(
          "[AnalystLoop] #{label} pass raised: #{Exception.message(e)} — " <>
            "the loop stays up and the next tick is still armed"
        )
    catch
      kind, reason ->
        Logger.error(
          "[AnalystLoop] #{label} pass #{kind}: #{inspect(reason)} — " <>
            "the loop stays up and the next tick is still armed"
        )
    end
  end

  defp schedule_analysis(interval) do
    Process.send_after(self(), :analyze, interval)
  end
end
