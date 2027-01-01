defmodule BotArmyIntelligence.Health.DoorsTest do
  @moduledoc """
  The health door asks the question a caller asks.

  On 2027-01-01 this bot reported `processes: :ok` for ninety minutes while answering none
  of its doors: the consumer was alive, its mailbox was short, and it was parked inside a
  dependency's `receive`. `Process.alive?/1` cannot see that, and `bot.intelligence.health`
  is answered by a neighbour process that was fine.

  `Health.Doors.check/0` knocks on the consumer itself. What is pinned here is the pair of
  verdicts an operator reads: a free mailbox is `:ok`, a parked one is `{:degraded, reason}`
  that says the doors are silent — and never a crash, because a health check that raises is
  a health door that lies.
  """

  use ExUnit.Case, async: false

  @moduletag :core

  alias BotArmyIntelligence.Health.Doors
  alias BotArmyIntelligence.NATS.Consumer

  setup do
    # The check knocks on the registered name; a real consumer running here would answer
    # for the fake, and this module is about the answer rather than the process.
    if pid = Process.whereis(Consumer) do
      raise "the consumer is already running (#{inspect(pid)}); this test owns its name"
    end

    previous = Application.get_env(:bot_army_intelligence, :door_ping_timeout_ms)
    Application.put_env(:bot_army_intelligence, :door_ping_timeout_ms, 100)

    on_exit(fn ->
      if previous do
        Application.put_env(:bot_army_intelligence, :door_ping_timeout_ms, previous)
      else
        Application.delete_env(:bot_army_intelligence, :door_ping_timeout_ms)
      end
    end)

    :ok
  end

  # A process that holds the consumer's name and then behaves as the test asks. The name is
  # the whole point: the check has to reach the process that answers doors.
  defp start_fake(behaviour) do
    parent = self()

    pid =
      spawn(fn ->
        Process.register(self(), Consumer)
        send(parent, :registered)
        behaviour.()
      end)

    on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)
    assert_receive :registered, 1_000
    pid
  end

  test "a consumer that answers its own mailbox is ok" do
    start_fake(fn ->
      loop = fn loop ->
        receive do
          {:"$gen_call", from, :ping} ->
            GenServer.reply(from, {:ok, %{doors: 42, subjects: 42}})
            loop.(loop)

          _other ->
            loop.(loop)
        end
      end

      loop.(loop)
    end)

    assert :ok = Doors.check()
  end

  test "a consumer parked inside a dependency is degraded, and says the doors are silent" do
    start_fake(fn ->
      # The shape that did the damage: a bare receive that never matches anything we send.
      receive do
        :never -> :ok
      end
    end)

    assert {:degraded, reason} = Doors.check()
    assert reason =~ "did not answer its mailbox"
    assert reason =~ "every door on this bot is silent"
  end

  test "the health responder is told to ask the doors, not only whether the pids are alive" do
    assert BotArmyIntelligence.Health.opts()[:health_check] == Doors,
           "without this option the responder answers `processes: :ok` for a bot that answers nothing"
  end

  test "a consumer that is not running at all is degraded, not a crash" do
    assert {:degraded, reason} = Doors.check()
    assert reason =~ "did not answer its mailbox"
  end
end
