defmodule BotArmyIntelligence.StreamReader.Loop do
  @moduledoc """
  The clock for the stream reader: make one claim, then wait.

  Separate from `Analyst.Loop` because it answers a different question on a different cadence.
  The Analyst asks "does a theory's newest evidence change what it says?" — a question that must
  be asked rarely and only of a claim. The reader asks "is there a claim in this bucket at all?",
  which is the question that has to be asked *first*, and often enough that a new stream produces
  something the same day rather than the same day in six hours' time.

  An outage pass is the same shape as the Analyst's: nothing was decided, so the retry is on the
  short clock rather than the four-hour one. A raise is logged and the loop stays up — one bad
  stream must not buy the fleet a silent day.
  """

  use GenServer
  require Logger

  alias BotArmyIntelligence.StreamReader

  @default_interval :timer.hours(4)
  @default_retry_interval :timer.minutes(15)

  # The first tick lands offset from boot, so the reader and the Analyst do not both hit the llm
  # lane in the same second on a restart.
  @default_offset :timer.minutes(20)

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Ask for a pass now (used by the `stream.claim` door and by operators)."
  def trigger_now(name \\ __MODULE__), do: GenServer.cast(name, :trigger_now)

  @impl true
  def init(opts) do
    interval = Keyword.get(opts, :interval, @default_interval)
    retry_interval = Keyword.get(opts, :retry_interval, @default_retry_interval)
    offset = Keyword.get(opts, :offset, @default_offset)
    read = Keyword.get(opts, :read, &StreamReader.run/0)

    schedule(offset)
    {:ok, %{interval: interval, retry_interval: retry_interval, read: read}}
  end

  @impl true
  def handle_info(:read, state) do
    Logger.info("[StreamReaderLoop] Periodic trigger: reading the streams for a claim...")
    next = next_delay(run_pass(state.read, "periodic"), state)

    schedule(next)
    {:noreply, state}
  end

  @impl true
  def handle_cast(:trigger_now, state) do
    Logger.info("[StreamReaderLoop] Manual trigger: reading the streams now...")
    run_pass(state.read, "manual")
    {:noreply, state}
  end

  # A function-level rescue is the implicit try: the whole body is the guarded region.
  defp run_pass(read, label) do
    read.()
  rescue
    e ->
      Logger.error(
        "[StreamReaderLoop] #{label} pass raised: #{Exception.message(e)} — " <>
          "the loop stays up and the next tick is still armed"
      )

      :raised
  catch
    kind, reason ->
      Logger.error(
        "[StreamReaderLoop] #{label} pass #{kind}: #{inspect(reason)} — " <>
          "the loop stays up and the next tick is still armed"
      )

      :raised
  end

  defp next_delay({:error, :degraded_providers}, state) do
    Logger.warning(
      "[StreamReaderLoop] last pass hit an llm outage, not an empty stream; retrying in " <>
        "#{div(state.retry_interval, 60_000)} min instead of #{div(state.interval, 60_000)} min"
    )

    state.retry_interval
  end

  defp next_delay({:ok, claims}, state) do
    if claims != [] do
      Logger.info(
        "[StreamReaderLoop] posted #{length(claims)} claim(s): #{Enum.join(claims, ", ")}"
      )
    end

    state.interval
  end

  defp next_delay(_result, state), do: state.interval

  defp schedule(interval), do: Process.send_after(self(), :read, interval)
end
