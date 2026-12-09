defmodule BotArmyIntelligence.Falsifier.Loop do
  @moduledoc """
  The scheduled second opinion: one falsification per tick, in one lane.

  Two instances run. `:claims` (theories and observations) asks the cloud model —
  agents act on these, so the verdict must come back on time. `:feed` (RSS streams
  and their insights) asks the local model: bulk, not on a deadline, and a wedged
  local queue only delays this lane, never the claims lane.

  The first tick lands `offset` after boot so it falls between `Analyst.Loop`
  passes. A raising pass is logged and never costs the clock.
  """

  use GenServer
  require Logger

  alias BotArmyIntelligence.Falsifier

  @default_interval :timer.hours(6)
  @default_offset :timer.hours(3)

  def child_spec(opts) do
    %{
      id: Keyword.get(opts, :name, __MODULE__),
      start: {__MODULE__, :start_link, [opts]}
    }
  end

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "Run one falsification now, asynchronously."
  def trigger_now(name \\ __MODULE__), do: GenServer.cast(name, :trigger_now)

  @impl true
  def init(opts) do
    interval = Keyword.get(opts, :interval, @default_interval)
    offset = Keyword.get(opts, :offset, @default_offset)
    lane = Keyword.get(opts, :lane, :all)
    run_opts = Keyword.take(opts, [:provider, :model_type, :timeout_ms]) ++ [lane: lane]
    falsify = Keyword.get(opts, :falsify, fn -> Falsifier.run_next(run_opts) end)
    schedule(offset)
    {:ok, %{interval: interval, falsify: falsify, lane: lane}}
  end

  @impl true
  def handle_info(:falsify, state) do
    run_pass(state.falsify, "#{state.lane} periodic")
    schedule(state.interval)
    {:noreply, state}
  end

  @impl true
  def handle_cast(:trigger_now, state) do
    run_pass(state.falsify, "#{state.lane} manual")
    {:noreply, state}
  end

  defp run_pass(falsify, label) do
    falsify.() |> log_result(label)
  rescue
    e ->
      Logger.error(
        "[FalsifierLoop] #{label} pass raised: #{Exception.message(e)} — " <>
          "the loop stays up and the next tick is still armed"
      )
  catch
    kind, reason ->
      Logger.error(
        "[FalsifierLoop] #{label} pass #{kind}: #{inspect(reason)} — " <>
          "the loop stays up and the next tick is still armed"
      )
  end

  defp log_result(
         {:ok, %{theory_id: theory_id, verdict: verdict, evidence: evidence, model_used: model}},
         label
       ) do
    Logger.info(
      "[FalsifierLoop] #{label}: theory=#{theory_id} " <>
        "id=#{evidence["id"]} verdict=#{verdict["verdict"]} model_used=#{model || "unrecorded"}"
    )
  end

  defp log_result({:dry_run, _body}, _label), do: :ok

  defp log_result({:skip, reason}, label),
    do: Logger.info("[FalsifierLoop] #{label}: skipped (#{inspect(reason)})")

  defp log_result({:error, reason}, label),
    do: Logger.warning("[FalsifierLoop] #{label}: failed (#{inspect(reason)})")

  defp log_result(other, label),
    do: Logger.warning("[FalsifierLoop] #{label}: unexpected result #{inspect(other)}")

  defp schedule(ms), do: Process.send_after(self(), :falsify, ms)
end
