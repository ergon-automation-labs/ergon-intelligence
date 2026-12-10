defmodule BotArmyIntelligence.Sieve.Loop do
  @moduledoc """
  The clock for the gate: classify the board, promote what recurs, then wait.

  Without a clock the rule is a function nobody calls — the board counted support for
  weeks with a `promotion_count` of 0 on every claim, and the only way to promote a theory
  was for a human to pass a reason by hand. The pass is idempotent and cheap (one bucket
  scan), so the cadence is set by how stale a digest may be, not by cost: ten minutes
  means a claim that crosses three corroborations appears in the digest of the same hour.

  The pass writes promotions; `Interrupt` pages the high ones. They are separate steps on
  purpose: the gate must keep classifying even when the channel that reaches a human is
  down, and a page that could not be sent is retried by the next tick rather than
  blocking the promotion that earned it.

  A raise is logged and the loop stays up. A gate that dies on one unreadable theory is a
  gate that stops classifying the others, which is a quieter version of the silence it
  exists to prevent.
  """

  use GenServer
  require Logger

  alias BotArmyIntelligence.Sieve
  alias BotArmyIntelligence.Sieve.Interrupt

  @default_interval :timer.minutes(10)

  # The first tick lands after boot settles rather than inside it: the pass reads the whole
  # board, and boot is where every loop in this bot is already spending its first minute.
  @default_offset :timer.minutes(2)

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Ask for a pass now (used by the `sieve.pass` door and by operators)."
  def trigger_now(name \\ __MODULE__), do: GenServer.cast(name, :trigger_now)

  @impl true
  def init(opts) do
    interval = Keyword.get(opts, :interval, @default_interval)
    offset = Keyword.get(opts, :offset, @default_offset)
    pass = Keyword.get(opts, :pass, &Sieve.pass/0)
    interrupt = Keyword.get(opts, :interrupt, &Interrupt.sweep/0)

    schedule(offset)
    {:ok, %{interval: interval, pass: pass, interrupt: interrupt}}
  end

  @impl true
  def handle_info(:pass, state) do
    Logger.info("[SieveLoop] Periodic pass: classifying the board...")
    run_pass(state.pass, state.interrupt, "periodic")
    schedule(state.interval)
    {:noreply, state}
  end

  @impl true
  def handle_cast(:trigger_now, state) do
    Logger.info("[SieveLoop] Manual pass: classifying the board now...")
    run_pass(state.pass, state.interrupt, "manual")
    {:noreply, state}
  end

  # A function-level rescue is the implicit try: the whole body is the guarded region.
  defp run_pass(pass, interrupt, label) do
    case pass.() do
      {:ok, promotions} ->
        Logger.info("[SieveLoop] #{label} pass: " <> summary(promotions))

      {:error, reason} ->
        Logger.warning("[SieveLoop] #{label} pass could not read the board: #{inspect(reason)}")
    end

    # After every pass, not only the ones that promoted: a high whose page failed last
    # tick is still undelivered, and the sweep is where that retry lives.
    page(interrupt, label)
  rescue
    error ->
      Logger.error(
        "[SieveLoop] #{label} pass raised: #{Exception.message(error)} — " <>
          "the loop stays up and the next tick is still armed"
      )

      :raised
  catch
    kind, reason ->
      Logger.error(
        "[SieveLoop] #{label} pass #{kind}: #{inspect(reason)} — " <>
          "the loop stays up and the next tick is still armed"
      )

      :raised
  end

  defp page(interrupt, label) do
    Logger.info("[SieveLoop] #{label} interrupt sweep: " <> describe_sweep(interrupt.()))
  rescue
    error ->
      Logger.error(
        "[SieveLoop] #{label} interrupt sweep raised: #{Exception.message(error)} — " <>
          "the loop stays up; the promotions are already durable"
      )

      :raised
  end

  defp describe_sweep(%{high: nil} = report) do
    "unavailable (#{Map.get(report, :unavailable)}) — the board could not be read"
  end

  defp describe_sweep(%{high: 0}), do: "no high promotions (quiet, not unavailable)"

  defp describe_sweep(report) do
    "high=#{report.high} sent=#{length(report.sent)} already_sent=" <>
      "#{length(report.already_sent)} failed=#{length(report.failed)}"
  end

  defp summary([]) do
    "promoted 0 claims (nothing crossed a line this time)"
  end

  defp summary(promotions) do
    "promoted #{length(promotions)}: " <> Enum.map_join(promotions, ", ", &describe/1)
  end

  defp describe(%{"theory_id" => theory_id, "tier" => tier, "hits" => hits}) do
    "#{theory_id}=#{tier}/#{hits}"
  end

  defp describe(other), do: inspect(other)

  defp schedule(interval), do: Process.send_after(self(), :pass, interval)
end
