defmodule BotArmyIntelligence.SplitBrainTest do
  use ExUnit.Case, async: true

  @moduletag :core

  alias BotArmyIntelligence.{SplitBrain, ThinkingRegistry}

  defp supervisor do
    name = :"split-brain-sup-#{System.unique_integer([:positive])}"
    start_supervised!({Task.Supervisor, name: name})
    name
  end

  defp tmp_path do
    Path.join(System.tmp_dir!(), "split-brain-#{UUID.uuid4()}.jsonl")
  end

  test "fast path answers immediately and slow path reports through the callback" do
    path = tmp_path()
    sup = supervisor()
    trace = UUID.uuid4()

    assert {:ok, %{trace_id: ^trace, fast: fast, slow: slow}} =
             SplitBrain.dispatch(
               %{"trace_id" => trace, "query" => "what is true now?", "session_id" => "s1"},
               fast: fn -> "fast answer" end,
               slow: fn ->
                 Process.sleep(20)
                 "slow synthesis"
               end,
               notify: self(),
               task_supervisor: sup,
               registry_path: path
             )

    assert fast.status == :ok
    assert fast.result == "fast answer"
    assert is_pid(slow.pid)
    assert slow.status == :pending

    assert_receive {:thought_callback, ^trace, report}, 15_000
    assert report.phase == :slow
    assert report.status == :completed
    assert report.result == "slow synthesis"
    assert report.entry_id

    entries = ThinkingRegistry.list(path: path)
    assert Enum.map(entries, & &1["phase"]) == ["fast", "slow"]
    assert Enum.all?(entries, &(&1["trace_id"] == trace))
  end

  test "a slow crash is reported as a failed thought, not a caller crash" do
    path = tmp_path()
    sup = supervisor()
    trace = UUID.uuid4()

    assert {:ok, %{trace_id: ^trace, fast: fast}} =
             SplitBrain.dispatch(
               %{"trace_id" => trace},
               fast: fn -> :ok end,
               slow: fn -> raise "slow boom" end,
               notify: self(),
               task_supervisor: sup,
               registry_path: path
             )

    assert fast.status == :ok
    assert_receive {:thought_callback, ^trace, report}, 15_000
    assert report.status == :failed
    assert match?({:slow_path_crashed, _}, report.reason)

    assert [_, slow_entry] = ThinkingRegistry.list(path: path)
    assert slow_entry["event"] == "thought.failed"
    assert slow_entry["status"] == "failed"
  end

  test "fast path has its own deadline and still lets the slow path finish" do
    sup = supervisor()

    assert {:ok, %{trace_id: trace, fast: fast, slow: slow}} =
             SplitBrain.dispatch(
               %{"query" => "slow reflex"},
               fast: fn ->
                 Process.sleep(100)
                 :too_late
               end,
               slow: fn -> :still_runs end,
               fast_timeout_ms: 5,
               notify: self(),
               task_supervisor: sup
             )

    assert fast.status == :error
    assert fast.reason == :fast_path_timeout
    assert is_pid(slow.pid)
    assert_receive {:thought_callback, ^trace, %{status: :completed, result: :still_runs}}, 1_000
  end

  test "slow path timeout is enforced inside the slow task" do
    sup = supervisor()

    assert {:ok, %{trace_id: trace}} =
             SplitBrain.dispatch(
               %{},
               fast: fn -> :ok end,
               slow: fn ->
                 Process.sleep(100)
                 :never
               end,
               slow_timeout_ms: 5,
               notify: self(),
               task_supervisor: sup
             )

    assert_receive {:thought_callback, ^trace, report}, 15_000
    assert report.status == :failed
    assert report.reason == :slow_path_timeout
  end

  test "fast-only work reports that no slow path was started" do
    sup = supervisor()

    assert {:ok, %{fast: %{status: :ok}, slow: slow}} =
             SplitBrain.dispatch(%{}, fast: fn -> :ok end, task_supervisor: sup)

    assert slow.status == :not_started
    assert slow.reason == :no_slow_path
  end

  test "a slow lane is named in the pending result and the report" do
    sup = supervisor()

    assert {:ok, %{trace_id: trace, slow: slow}} =
             SplitBrain.dispatch(
               %{},
               fast: fn -> :ok end,
               slow: fn -> :synthesized end,
               slow_lane: :cloud,
               notify: self(),
               task_supervisor: sup
             )

    assert slow.lane == "cloud"
    assert_receive {:thought_callback, ^trace, report}, 15_000
    assert report.lane == "cloud"
  end

  test "a slow child can be cancelled without a callback" do
    sup = supervisor()

    assert {:ok, %{slow: %{pid: pid}}} =
             SplitBrain.dispatch(
               %{},
               fast: fn -> :ok end,
               slow: fn ->
                 Process.sleep(1_000)
                 :never
               end,
               notify: self(),
               task_supervisor: sup
             )

    assert :ok = SplitBrain.cancel(pid, task_supervisor: sup)
    refute_receive {:thought_callback, _, _}, 100
  end

  test "requires a fast function" do
    assert {:error, :fast_path_required} = SplitBrain.dispatch(%{}, slow: fn -> :ok end)
  end
end
