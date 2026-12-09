defmodule BotArmyIntelligence.Linker.Loop do
  @moduledoc """
  The scheduled linker: one pass an hour, a few orphans at a time.

  The pass is cheap and reads no model — one board read and at most `max` writes — so it runs far more
  often than the Falsifier's six-hour clock. The two loops are meant to interleave: the linker makes
  an orphan selectable, and the next Falsifier tick finds it has a window.

  A raising pass is logged and never costs the clock. `:dry_run` is the default: a node started without
  `apply: true` plans links, logs them, and writes nothing.
  """

  use GenServer
  require Logger

  alias BotArmyIntelligence.Linker

  @default_interval :timer.hours(1)
  @default_offset :timer.minutes(20)

  def child_spec(opts) do
    %{
      id: Keyword.get(opts, :name, __MODULE__),
      start: {__MODULE__, :start_link, [opts]}
    }
  end

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "Run one pass now, synchronously on the caller."
  def trigger_now(name \\ __MODULE__), do: GenServer.call(name, :trigger_now, :timer.minutes(2))

  @impl true
  def init(opts) do
    interval = Keyword.get(opts, :interval, @default_interval)
    offset = Keyword.get(opts, :offset, @default_offset)
    apply? = Keyword.get(opts, :apply, false)
    max = Keyword.get(opts, :max, 3)
    link = Keyword.get(opts, :link, fn -> Linker.run(apply: apply?, max: max) end)

    schedule(offset)
    {:ok, %{interval: interval, link: link, apply: apply?, max: max}}
  end

  @impl true
  def handle_info(:link, state) do
    run_pass(state)
    schedule(state.interval)
    {:noreply, state}
  end

  @impl true
  def handle_call(:trigger_now, _from, state) do
    {:reply, run_pass(state), state}
  end

  @impl true
  def handle_call(:state, _from, state) do
    {:reply, Map.take(state, [:apply, :max, :interval]), state}
  end

  defp run_pass(state) do
    result = state.link.() |> log_result(state.apply)
    result
  rescue
    e ->
      Logger.error(
        "[LinkerLoop] pass raised: #{Exception.message(e)} — the loop stays up and the next tick is armed"
      )

      {:error, e}
  catch
    kind, reason ->
      Logger.error(
        "[LinkerLoop] pass #{kind}: #{inspect(reason)} — the loop stays up and the next tick is armed"
      )

      {:error, {kind, reason}}
  end

  defp log_result(
         {:ok, %{links: links, orphans: orphans, candidates: candidates, posted: posted?}},
         apply?
       ) do
    for link <- links do
      Logger.info(
        "[LinkerLoop] #{if(apply?, do: "linked", else: "would link")} " <>
          "#{link.orphan_id} -> #{link.candidate_id} " <>
          "(#{length(link.shared)} shared, ratio #{link.ratio}, posted=#{link.posted})"
      )
    end

    Logger.info(
      "[LinkerLoop] pass done: #{length(links)} link(s), #{orphans} orphan(s), #{candidates} candidate(s), apply=#{posted?}"
    )

    {:ok, %{links: length(links), orphans: orphans, candidates: candidates, posted: posted?}}
  end

  defp log_result({:skip, {:no_match, orphans: orphans, candidates: candidates}}, apply?) do
    Logger.info(
      "[LinkerLoop] pass done: nothing to link — #{orphans} orphan(s), #{candidates} candidate(s), apply=#{apply?}. " <>
        "An orphan with no match is a claim whose family is not on this board."
    )

    {:skip, %{orphans: orphans, candidates: candidates}}
  end

  defp log_result({:skip, reason}, _apply?) do
    Logger.info("[LinkerLoop] skipped (#{inspect(reason)})")
    {:skip, reason}
  end

  defp log_result({:error, reason}, _apply?) do
    Logger.warning("[LinkerLoop] failed (#{inspect(reason)})")
    {:error, reason}
  end

  defp log_result(other, _apply?) do
    Logger.warning("[LinkerLoop] unexpected result #{inspect(other)}")
    other
  end

  defp schedule(ms), do: Process.send_after(self(), :link, ms)
end
