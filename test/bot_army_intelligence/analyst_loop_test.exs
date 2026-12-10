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

  # An outage pass decides nothing, so waiting six hours turns a one-minute outage into half a
  # day of no insights. Measured 2026-12-10: the 02:22 pass died entirely on degraded replies and
  # the next one was not until 06:02.
  test "a degraded pass is retried on the short clock, not the six-hour one" do
    parent = self()

    analyze = fn ->
      send(parent, :ran)
      {:error, :degraded_providers}
    end

    start_supervised!({Loop, interval: 60_000, retry_interval: 50, analyze: analyze})

    send(Loop, :analyze)

    assert_receive :ran, 1_000
    # The retry, not the interval: with the 60 s interval this second pass never arrives.
    assert_receive :ran, 1_000
  end

  test "a pass that decided something keeps the six-hour clock" do
    parent = self()

    analyze = fn ->
      send(parent, :ran)
      {:ok, 2}
    end

    start_supervised!({Loop, interval: 60_000, retry_interval: 50, analyze: analyze})

    send(Loop, :analyze)

    assert_receive :ran, 1_000
    refute_receive :ran, 300
  end
end
