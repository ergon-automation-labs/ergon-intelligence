defmodule BotArmyIntelligence.AnalystLoopTest do
  use ExUnit.Case, async: true

  @moduletag :core

  alias BotArmyIntelligence.Analyst.Loop

  test "a pass that raises does not take the clock down with it" do
    parent = self()

    analyze = fn ->
      send(parent, :ran)
      raise "a malformed row"
    end

    start_supervised!({Loop, interval: 60_000, analyze: analyze})

    # The first tick is six hours out in production; here we ask for it directly
    # so the test proves the guard, not the timer.
    GenServer.cast(Loop, :trigger_now)

    assert_receive :ran, 1_000
    assert Process.alive?(Process.whereis(Loop))

    # A second pass still runs, which is the property that was missing: one raise
    # used to restart the loop and re-arm the timer six hours out.
    GenServer.cast(Loop, :trigger_now)
    assert_receive :ran, 1_000
  end
end
