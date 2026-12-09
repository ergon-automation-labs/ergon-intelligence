defmodule BotArmyIntelligence.AgentStreamTest do
  use ExUnit.Case, async: true
  @moduletag :core

  alias BotArmyIntelligence.AgentStream

  defp attrs(overrides) do
    Map.merge(
      %{
        "session_id" => "pi-abc123",
        "event" => "progress",
        "summary" => "Reading the bridge consumer"
      },
      overrides
    )
  end

  test "builds a zone-stamped event and a matching subject" do
    assert {:ok, event} = AgentStream.build(attrs(%{"progress" => 40}))

    assert event["schema_version"] == "1.0"
    assert event["kind"] == "agent.stream.event"
    assert event["session_id"] == "pi-abc123"
    assert event["progress"] == 40
    assert {:ok, "events.agent.stream.pi-abc123"} = AgentStream.subject("pi-abc123")
    assert {:ok, _datetime, _offset} = DateTime.from_iso8601(event["at"])
  end

  test "accepts every declared event name" do
    for event <- AgentStream.events() do
      assert {:ok, built} = AgentStream.build(attrs(%{"event" => event}))
      assert built["event"] == event
    end
  end

  test "requires a session, a known event, and a summary" do
    assert {:error, {:missing, "session_id"}} = AgentStream.build(%{})
    assert {:error, {:invalid, "event"}} = AgentStream.build(attrs(%{"event" => "thinking"}))
    assert {:error, {:missing, "summary"}} = AgentStream.build(attrs(%{"summary" => "  "}))
  end

  test "bounds the session id and summary" do
    assert {:error, {:too_large, "session_id", 128}} =
             AgentStream.build(attrs(%{"session_id" => String.duplicate("a", 129)}))

    assert {:error, {:invalid, "session_id"}} =
             AgentStream.build(attrs(%{"session_id" => "bad session"}))

    assert {:error, {:too_large, "summary", 280}} =
             AgentStream.build(attrs(%{"summary" => String.duplicate("a", 281)}))
  end

  test "bounds progress and metadata" do
    assert {:error, {:invalid, "progress"}} = AgentStream.build(attrs(%{"progress" => 101}))
    assert {:error, {:invalid, "progress"}} = AgentStream.build(attrs(%{"progress" => "40"}))

    assert {:error, {:too_large, "metadata", 4_096}} =
             AgentStream.build(attrs(%{"metadata" => %{"note" => String.duplicate("x", 5_000)}}))
  end

  test "rejects a zone-less timestamp" do
    assert {:error, {:invalid_time, :missing_offset}} =
             AgentStream.validate(%{
               "schema_version" => "1.0",
               "kind" => "agent.stream.event",
               "session_id" => "pi-abc123",
               "event" => "progress",
               "summary" => "working",
               "at" => "2026-11-17T12:00:00"
             })
  end

  test "watch subjects are separate from a session's own stream" do
    assert {:ok, "events.agent.watch.pi-abc123"} = AgentStream.watch_subject("pi-abc123")
    refute "events.agent.watch.pi-abc123" == elem(AgentStream.subject("pi-abc123"), 1)
  end
end
