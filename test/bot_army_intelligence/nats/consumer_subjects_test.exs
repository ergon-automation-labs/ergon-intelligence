defmodule BotArmyIntelligence.NATS.ConsumerSubjectsTest do
  @moduledoc """
  The consumer's doors are declared durably, not subscribed once.

  `Gnat.sub/4` hands the socket a subscription and forgets it on reconnect; the only thing
  that would re-subscribe this process is a `{:nats, :connected}` message it must be free to
  receive. On 2027-01-01 it was not free — one blackboard read was parked inside gnat's
  pager — so the doors went dark at 08:37 and stayed dark for ninety minutes while the beam
  was up, the registry was answering and the health light was green.

  The declaration now goes through `Connection.subscribe/1`, which records the subjects in
  the `:nats_resubscribe` registry the connection re-subscribes from on every connect. What
  is pinned here is that the list is the consumer's own door list: a subject this bot
  answers and does not declare is a door that dies with the next reconnect.
  """

  use ExUnit.Case, async: false

  @moduletag :core

  alias BotArmyIntelligence.NATS.Consumer

  @registry BotArmyLibraryRuntime.NATS.ConnectionRegistry

  setup do
    unless Process.whereis(@registry) do
      start_supervised!({Registry, keys: :duplicate, name: @registry})
    end

    :ok
  end

  defp declared do
    @registry
    |> Registry.lookup(:nats_resubscribe)
    |> Enum.flat_map(fn {_pid, subjects} -> subjects end)
    |> Enum.uniq()
  end

  defp door_subjects, do: Enum.map(Consumer.subjects(), & &1.subject)

  test "every door subject is declared to the connection, so a reconnect restores it" do
    subjects = Consumer.declare_subjects()

    assert Enum.sort(subjects) == Enum.sort(door_subjects())

    for subject <- door_subjects() do
      assert subject in declared(),
             "#{subject} is a door this bot answers and does not declare; a reconnect takes it"
    end
  end

  test "the declaration is what a reconnect reads, and it is the whole door list" do
    Consumer.declare_subjects()
    doors = door_subjects()

    assert length(doors) > 20, "the door list looks truncated: #{length(doors)} subjects"
    assert Enum.sort(declared()) |> Enum.filter(&(&1 in doors)) == Enum.sort(doors)
  end
end
