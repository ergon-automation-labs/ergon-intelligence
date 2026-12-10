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

  # An outage pass is retried on a short clock. The lane was down, so nothing was decided; a
  # minute-long outage that waits for the six-hour tick is a silent half-day of no insights, and
  # it is indistinguishable from a quiet board unless something tries again.
  @default_retry_interval :timer.minutes(15)

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(opts) do
    interval = Keyword.get(opts, :interval, @default_interval)
    retry_interval = Keyword.get(opts, :retry_interval, @default_retry_interval)
    # The pass itself is injectable so the guard below can be tested with a pass
    # that raises. Production always gets the real one.
    analyze = Keyword.get(opts, :analyze, &Analyst.analyze_blackboard/0)
    schedule_analysis(interval)
    {:ok, %{interval: interval, retry_interval: retry_interval, analyze: analyze}}
  end

  @impl true
  def handle_info(:analyze, state) do
    Logger.info("[AnalystLoop] Periodic trigger: analyzing blackboard...")
    next = next_delay(run_pass(state.analyze, "periodic"), state)

    schedule_analysis(next)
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

        :raised
    catch
      kind, reason ->
        Logger.error(
          "[AnalystLoop] #{label} pass #{kind}: #{inspect(reason)} — " <>
            "the loop stays up and the next tick is still armed"
        )

        :raised
    end
  end

  defp next_delay({:error, :degraded_providers}, state) do
    Logger.warning(
      "[AnalystLoop] last pass hit an llm outage, not an empty board; retrying in " <>
        "#{div(state.retry_interval, 60_000)} min instead of #{div(state.interval, 60_000)} min"
    )

    state.retry_interval
  end

  defp next_delay(_result, state), do: state.interval

  defp schedule_analysis(interval) do
    Process.send_after(self(), :analyze, interval)
  end
end
