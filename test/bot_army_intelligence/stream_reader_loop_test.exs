defmodule BotArmyIntelligence.StreamReaderLoopTest do
  use ExUnit.Case, async: true

  @moduletag :core

  alias BotArmyIntelligence.StreamReader.Loop

  test "a pass that raises does not take the clock down with it" do
    parent = self()

    read = fn ->
      send(parent, :ran)
      raise "a malformed row"
    end

    start_supervised!({Loop, interval: 60_000, read: read})

    # The first tick is four hours out in production; ask for it directly so the test proves the
    # guard, not the timer.
    GenServer.cast(Loop, :trigger_now)

    assert_receive :ran, 1_000
    assert Process.alive?(Process.whereis(Loop))

    GenServer.cast(Loop, :trigger_now)
    assert_receive :ran, 1_000
  end

  # A stream read that dies on a degraded reply decided nothing; keeping the four-hour clock
  # turns a one-minute outage into a quarter of a day with no claims.
  test "a degraded pass is retried on the short clock, not the four-hour one" do
    parent = self()

    read = fn ->
      send(parent, :ran)
      {:error, :degraded_providers}
    end

    start_supervised!({Loop, interval: 60_000, retry_interval: 50, read: read})

    send(Loop, :read)

    assert_receive :ran, 1_000
    assert_receive :ran, 1_000
  end

  test "a pass that posted a claim keeps the four-hour clock" do
    parent = self()

    read = fn ->
      send(parent, :ran)
      {:ok, ["claim-rss_ai_stream-abc123abc123"]}
    end

    start_supervised!({Loop, interval: 60_000, retry_interval: 50, read: read})

    send(Loop, :read)

    assert_receive :ran, 1_000
    refute_receive :ran, 300
  end
end
