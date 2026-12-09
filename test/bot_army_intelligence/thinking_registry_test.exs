defmodule BotArmyIntelligence.ThinkingRegistryTest do
  use ExUnit.Case, async: true

  @moduletag :core

  alias BotArmyIntelligence.ThinkingRegistry

  defp tmp_path do
    Path.join(System.tmp_dir!(), "thinking-registry-#{UUID.uuid4()}.jsonl")
  end

  test "records an entry and reads it back newest last" do
    path = tmp_path()

    assert {:ok, first} =
             ThinkingRegistry.record(
               %{"phase" => "fast", "summary" => "the quick answer", "trace_id" => "trace-1"},
               path: path
             )

    assert {:ok, second} =
             ThinkingRegistry.record(
               %{"phase" => "slow", "summary" => "the careful answer", "trace_id" => "trace-1"},
               path: path
             )

    assert first["id"] != second["id"]
    assert first["event"] == "thought.completed"
    assert first["recorded_at"] =~ "Z"

    entries = ThinkingRegistry.list(path: path)
    assert Enum.map(entries, & &1["summary"]) == ["the quick answer", "the careful answer"]
    assert ThinkingRegistry.get(first["id"], path: path)["summary"] == "the quick answer"
    assert ThinkingRegistry.get("missing", path: path) == nil
  end

  test "filters by trace, phase, and session" do
    path = tmp_path()

    ThinkingRegistry.record(
      %{"phase" => "fast", "trace_id" => "a", "session_id" => "s1"},
      path: path
    )

    ThinkingRegistry.record(
      %{"phase" => "slow", "trace_id" => "a", "session_id" => "s1"},
      path: path
    )

    ThinkingRegistry.record(
      %{"phase" => "fast", "trace_id" => "b", "session_id" => "s2"},
      path: path
    )

    assert length(ThinkingRegistry.list(path: path, trace_id: "a")) == 2
    assert length(ThinkingRegistry.list(path: path, phase: "fast")) == 2
    assert length(ThinkingRegistry.list(path: path, session_id: "s2")) == 1
    assert ThinkingRegistry.list(path: path, session_id: "nope") == []
  end

  test "redacts secrets before they reach disk" do
    path = tmp_path()

    assert {:ok, entry} =
             ThinkingRegistry.record(
               %{
                 "phase" => "slow",
                 "metadata" => %{
                   "api_key" => "sk-live-123",
                   "nested" => %{"authorization" => "Bearer abc"},
                   "safe" => "kept"
                 },
                 "steps" => [%{"password" => "hunter2", "note" => "ok"}]
               },
               path: path
             )

    assert entry["metadata"]["api_key"] == "[REDACTED]"
    assert entry["metadata"]["nested"]["authorization"] == "[REDACTED]"
    assert entry["metadata"]["safe"] == "kept"
    assert hd(entry["steps"])["password"] == "[REDACTED]"

    on_disk = File.read!(path)
    refute on_disk =~ "sk-live-123"
    refute on_disk =~ "hunter2"
  end

  test "refuses an oversized entry instead of truncating the chain" do
    path = tmp_path()

    assert {:error, {:entry_too_large, size, max}} =
             ThinkingRegistry.record(
               %{"phase" => "slow", "conclusion" => String.duplicate("x", 70_000)},
               path: path
             )

    assert size > max
    refute File.exists?(path)
  end

  test "skips malformed lines rather than losing the registry" do
    path = tmp_path()
    File.write!(path, "not json\n")

    assert {:ok, entry} =
             ThinkingRegistry.record(%{"phase" => "fast", "summary" => "good"}, path: path)

    assert ThinkingRegistry.list(path: path) == [entry]
  end

  test "rejects an unknown phase or event" do
    path = tmp_path()

    assert {:error, {:unknown_phase, "made-up"}} =
             ThinkingRegistry.record(%{"phase" => "made-up"}, path: path)

    assert {:error, {:unknown_event, "thought.happened"}} =
             ThinkingRegistry.record(
               %{"phase" => "fast", "event" => "thought.happened"},
               path: path
             )
  end
end
