defmodule BotArmyIntelligence.LinkerLoopTest do
  use ExUnit.Case, async: false

  @moduletag :core

  alias BotArmyIntelligence.Linker.Loop

  test "the first tick fires at the offset, then at the interval" do
    parent = self()
    started = System.monotonic_time(:millisecond)

    link = fn ->
      send(parent, {:ran, System.monotonic_time(:millisecond)})
      {:skip, {:no_match, orphans: 0, candidates: 0}}
    end

    start_supervised!({Loop, interval: 40, offset: 5, link: link})

    # The claim is about when the loop fires *relative to itself*, so the assertions are
    # about the gap between ticks. The receive window is only an outer bound: a 40 ms timer
    # slips by hundreds of milliseconds when the suite is loaded, and a tick that lands at
    # 500 ms failed this test on 2026-12-08 while the loop was behaving correctly.
    assert_receive {:ran, first}, 5_000
    assert_receive {:ran, second}, 5_000

    assert first - started >= 5
    assert second - first >= 40
  end

  test "a raising pass does not take the clock down, and trigger_now answers" do
    parent = self()

    link = fn ->
      send(parent, :ran)
      raise "a malformed row"
    end

    start_supervised!({Loop, interval: 60_000, offset: 60_000, link: link})

    assert {:error, %RuntimeError{}} = Loop.trigger_now()
    assert_receive :ran, 1_000
    assert Process.alive?(Process.whereis(Loop))
  end

  test "a dry-run pass reports the plan without claiming a write" do
    link = fn ->
      {:ok,
       %{
         links: [
           %{orphan_id: "o", candidate_id: "c", shared: ~w(a b c), ratio: 0.75, posted: false}
         ],
         orphans: 1,
         candidates: 1,
         posted: false
       }}
    end

    pid = start_supervised!({Loop, interval: 60_000, offset: 60_000, link: link})

    assert {:ok, %{links: 1, orphans: 1, candidates: 1, posted: false}} = Loop.trigger_now()
    assert %{apply: false, max: 3} = :sys.get_state(pid) |> Map.take([:apply, :max])
  end

  test "an apply pass says so" do
    link = fn ->
      {:ok,
       %{
         links: [
           %{orphan_id: "o", candidate_id: "c", shared: ~w(a b c), ratio: 0.6, posted: true}
         ],
         orphans: 1,
         candidates: 1,
         posted: true
       }}
    end

    start_supervised!({Loop, interval: 60_000, offset: 60_000, link: link, apply: true})

    assert {:ok, %{posted: true}} = Loop.trigger_now()
  end
end
