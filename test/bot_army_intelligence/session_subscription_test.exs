defmodule BotArmyIntelligence.SessionSubscriptionTest do
  use ExUnit.Case, async: true
  @moduletag :core

  alias BotArmyIntelligence.AgentStream
  alias BotArmyIntelligence.SessionSubscription

  defp start_subscription do
    parent = self()

    publish = fn subject, payload, _opts ->
      send(parent, {:published, subject, payload})
      :ok
    end

    {:ok, pid} =
      SessionSubscription.start_link(name: nil, connect: false, publish: publish)

    pid
  end

  defp event!(session_id, overrides \\ %{}) do
    attrs =
      Map.merge(
        %{
          "session_id" => session_id,
          "event" => "progress",
          "summary" => "Working"
        },
        overrides
      )

    {:ok, event} = AgentStream.build(attrs)
    event
  end

  defp deliver(pid, session_id, event) do
    {:ok, subject} = AgentStream.subject(session_id)
    send(pid, {:msg, %{sid: :test, topic: subject, body: Jason.encode!(event)}})
  end

  test "a session can watch another and receives a relay on its own watch subject" do
    pid = start_subscription()

    assert {:ok, view} = GenServer.call(pid, {:subscribe, "pi-watcher", "pi-worker"})
    assert view["targets"] == ["pi-worker"]
    assert view["watch_subject"] == "events.agent.watch.pi-watcher"

    deliver(pid, "pi-worker", event!("pi-worker"))

    assert_receive {:published, "events.agent.watch.pi-watcher", relayed}, 1_000
    assert relayed["session_id"] == "pi-worker"
    assert relayed["relayed_from"] == "pi-worker"
    assert is_binary(relayed["relayed_at"])
  end

  test "recent keeps newest first and is bounded" do
    pid = start_subscription()

    for n <- 1..3 do
      deliver(pid, "pi-worker", event!("pi-worker", %{"summary" => "step #{n}"}))
    end

    Process.sleep(10)

    assert {:ok, events} = GenServer.call(pid, {:recent, "pi-worker", limit: 2})
    assert Enum.map(events, & &1["summary"]) == ["step 3", "step 2"]
  end

  test "a subject mismatch is dropped, not stored" do
    pid = start_subscription()
    event = event!("pi-worker")

    send(
      pid,
      {:msg, %{sid: :test, topic: "events.agent.stream.pi-other", body: Jason.encode!(event)}}
    )

    Process.sleep(10)

    assert {:ok, []} = GenServer.call(pid, {:recent, "pi-worker", []})
    assert {:ok, status} = GenServer.call(pid, :status)
    assert status["dropped"] == 1
  end

  test "self-subscription is refused" do
    pid = start_subscription()
    assert {:error, :self_subscription} = GenServer.call(pid, {:subscribe, "pi-a", "pi-a"})
  end

  test "unsubscribe stops the relay" do
    pid = start_subscription()

    assert {:ok, _} = GenServer.call(pid, {:subscribe, "pi-watcher", "pi-worker"})
    assert {:ok, view} = GenServer.call(pid, {:unsubscribe, "pi-watcher", "pi-worker"})
    assert view["targets"] == []

    deliver(pid, "pi-worker", event!("pi-worker"))
    refute_receive {:published, _, _}, 100
  end

  test "invalid session ids are refused" do
    pid = start_subscription()

    assert {:error, {:missing, "subscriber"}} = GenServer.call(pid, {:subscribe, "", "pi-worker"})
    assert {:error, {:invalid, "target"}} = GenServer.call(pid, {:subscribe, "pi-a", "bad id"})
  end
end
