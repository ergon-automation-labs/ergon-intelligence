defmodule BotArmyIntelligence.FalsifierLoopTest do
  use ExUnit.Case, async: false

  @moduletag :core

  alias BotArmyIntelligence.Falsifier.Loop

  test "a pass that raises does not take the clock down, and trigger_now runs a pass" do
    parent = self()

    falsify = fn ->
      send(parent, :ran)
      raise "a malformed row"
    end

    start_supervised!({Loop, interval: 60_000, offset: 60_000, falsify: falsify})

    Loop.trigger_now()
    assert_receive :ran, 1_000
    assert Process.alive?(Process.whereis(Loop))

    Loop.trigger_now()
    assert_receive :ran, 1_000
  end

  test "the first tick fires at the offset, then at the interval" do
    parent = self()
    falsify = fn -> send(parent, :ran) && {:skip, :no_candidate} end

    start_supervised!({Loop, interval: 40, offset: 5, falsify: falsify})

    assert_receive :ran, 500
    assert_receive :ran, 500
  end

  test "a throw is survived too" do
    parent = self()
    falsify = fn -> send(parent, :ran) && throw(:boom) end

    start_supervised!({Loop, interval: 60_000, offset: 60_000, falsify: falsify})
    Loop.trigger_now()
    assert_receive :ran, 1_000
    assert Process.alive?(Process.whereis(Loop))
  end

  test "the deployed tree supervises a claims lane on the default model and a feed lane on local" do
    loops = for {Loop, opts} <- BotArmyIntelligence.Application.children(), do: opts

    assert [lane: :claims] in loops

    feed = Enum.find(loops, &(&1[:lane] == :feed))
    assert feed[:provider] == "local_ollama"
    assert feed[:name] != nil

    ids = Enum.map(loops, &Supervisor.child_spec({Loop, &1}, []).id)
    assert ids == Enum.uniq(ids)
  end

  test "a named instance runs beside the default one and passes its lane through" do
    parent = self()
    falsify = fn -> send(parent, :feed_ran) && {:skip, :no_candidate} end

    start_supervised!({Loop, interval: 60_000, offset: 60_000, falsify: fn -> :ok end})

    start_supervised!(
      {Loop,
       name: :feed_loop_test, lane: :feed, interval: 60_000, offset: 60_000, falsify: falsify}
    )

    Loop.trigger_now(:feed_loop_test)
    assert_receive :feed_ran, 1_000
    assert :sys.get_state(:feed_loop_test).lane == :feed
  end
end
