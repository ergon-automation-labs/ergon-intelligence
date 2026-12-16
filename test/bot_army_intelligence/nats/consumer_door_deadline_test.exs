defmodule BotArmyIntelligence.NATS.ConsumerDoorDeadlineTest do
  @moduledoc """
  A door that cannot answer says so, and says so by itself.

  Until 2026-12-16 the 23 synchronous doors ran `Board.answer/3` and `Doors.answer/3` inline
  in the consumer, so a slow database read was every caller's wait and a dead one was every
  caller's silence — the census saw two blackboard lists retried after 3.5 s because a
  Postgres connect held the single mailbox. The doors now run in supervised tasks, and this
  module pins the half of that promise the tasks cannot keep on their own: the watchdog.

  What is pinned here: a task still alive at the deadline is killed before its error is
  published (so a late reply cannot follow it), a task that already finished is left alone,
  and neither path disturbs the consumer's state.
  """

  use ExUnit.Case, async: false

  @moduletag :core

  alias BotArmyIntelligence.NATS.Consumer

  @supervisor BotArmyIntelligence.TaskSupervisor

  setup do
    unless Process.whereis(@supervisor) do
      start_supervised!({Task.Supervisor, name: @supervisor})
    end

    :ok
  end

  defp msg, do: %{topic: "blackboard.theories.list", reply_to: nil, body: "{}", headers: []}

  # `conn: nil` keeps `answer/3` off the wire: this test is about the watchdog, not the
  # publish, and a reply with nowhere to go is a no-op by design.
  defp state, do: %{conn: nil}

  test "a door still running at its deadline is killed, then answered as timed out" do
    {:ok, pid} = Task.Supervisor.start_child(@supervisor, fn -> Process.sleep(60_000) end)

    assert {:noreply, _} = Consumer.handle_info({:door_deadline, pid, msg(), state()}, state())

    refute Process.alive?(pid), "a door past its deadline kept running and could still reply"
  end

  test "a door that already answered is not killed and does not disturb the state" do
    {:ok, pid} = Task.Supervisor.start_child(@supervisor, fn -> :answered end)
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}, 1_000

    assert {:noreply, %{conn: nil}} =
             Consumer.handle_info({:door_deadline, pid, msg(), state()}, state())
  end
end
