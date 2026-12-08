defmodule BotArmyIntelligence.EnvelopeTest do
  use ExUnit.Case, async: true

  @moduletag :core

  alias BotArmyIntelligence.Envelope

  @now ~U[2026-11-17 16:00:00Z]

  test "a finding is an unanswered discovery with a stable schema" do
    assert {:ok, finding} =
             Envelope.finding(%{"statement" => "  the bus is quiet  ", "tags" => ["Bus", "OPS"]},
               now: @now
             )

    assert finding["schema_version"] == "1.0"
    assert finding["kind"] == "finding"
    assert finding["statement"] == "the bus is quiet"
    assert finding["tags"] == ["bus", "ops"]
    assert finding["confidence"] == nil
    assert finding["expects_reply"] == false
    assert finding["created_at"] == "2026-11-17T16:00:00Z"
    assert is_binary(finding["id"])
    assert is_binary(finding["correlation_id"])
  end

  test "a finding requires a statement and bounds confidence" do
    assert {:error, {:missing, :statement}} = Envelope.finding(%{})

    assert {:error, :invalid_confidence} =
             Envelope.finding(%{"statement" => "x", "confidence" => 1.1})

    assert {:error, :invalid_confidence} =
             Envelope.finding(%{"statement" => "x", "confidence" => "high"})
  end

  test "a request names its target and action and expects a reply" do
    assert {:ok, request} =
             Envelope.request(
               %{
                 "target" => "gtd.task.update",
                 "action" => "update",
                 "payload" => %{"task_id" => "t-1"},
                 "priority" => "High"
               },
               now: @now
             )

    assert request["kind"] == "request"
    assert request["expects_reply"] == true
    assert request["priority"] == "high"
    assert request["payload"] == %{"task_id" => "t-1"}
    assert request["deadline"] == nil
  end

  test "a request refuses a missing target, a bad priority, and an oversized payload" do
    assert {:error, {:missing, :target}} =
             Envelope.request(%{"action" => "list"})

    assert {:error, {:invalid, :priority}} =
             Envelope.request(%{
               "target" => "gtd.task.list",
               "action" => "list",
               "priority" => "now"
             })

    assert {:error, {:too_large, :payload, 32_768}} =
             Envelope.request(%{
               "target" => "gtd.task.list",
               "action" => "list",
               "payload" => %{"blob" => String.duplicate("x", 33_000)}
             })
  end

  test "an answer carries the request id and correlation" do
    assert {:ok, request} =
             Envelope.request(%{"target" => "gtd.task.get", "action" => "get"}, now: @now)

    assert {:ok, answer} =
             Envelope.reply(request, %{"statement" => "task is blocked"}, now: @now)

    assert answer["kind"] == "finding"
    assert answer["in_reply_to"] == request["id"]
    assert answer["correlation_id"] == request["correlation_id"]
    assert answer["expects_reply"] == false
  end

  test "encode and decode round-trip a validated envelope" do
    assert {:ok, finding} = Envelope.finding(%{"statement" => "it holds"}, now: @now)
    assert {:ok, encoded} = Envelope.encode(finding)
    assert {:ok, decoded} = Envelope.decode(encoded)
    assert decoded["id"] == finding["id"]
    assert decoded["statement"] == "it holds"
  end

  test "validate refuses an unknown kind and a zone-less timestamp" do
    assert {:error, {:unknown_kind, "rumour"}} = Envelope.validate(%{"kind" => "rumour"})
    assert {:error, :unknown_kind} = Envelope.validate(%{})

    assert {:error, {:invalid_time, :missing_offset}} =
             Envelope.finding(%{"statement" => "x", "observed_at" => "2026-11-17T16:00:00"})

    assert {:error, {:invalid_time, :missing_offset}} =
             Envelope.finding(%{"statement" => "x", "created_at" => "2026-11-17T16:00:00"})

    assert {:error, {:invalid, :id}} = Envelope.finding(%{"statement" => "x", "id" => 123})
  end

  test "decode refuses malformed JSON and a non-map" do
    assert {:error, {:invalid_json, _}} = Envelope.decode("not json")
    assert {:error, :malformed_envelope} = Envelope.decode("[1,2,3]")
  end
end
