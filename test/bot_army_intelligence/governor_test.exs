defmodule BotArmyIntelligence.GovernorTest do
  use ExUnit.Case, async: true

  @moduletag :core

  alias BotArmyIntelligence.Governor

  @now ~U[2026-11-17 16:00:00Z]
  @later ~U[2026-11-17 16:00:05Z]

  setup do
    name = :"governor_#{System.unique_integer([:positive])}"

    start_supervised!(
      Supervisor.child_spec({Governor, name: name, secret: "test-secret"}, id: name)
    )

    %{governor: name}
  end

  test "open returns a signed ticket with a bounded ttl", %{governor: governor} do
    assert {:ok, ticket} =
             Governor.open(
               name: governor,
               now: @now,
               ttl_ms: 60_000,
               origin: "test"
             )

    assert ticket["trace_id"]
    assert ticket["depth"] == 0
    assert ticket["hops"] == 0
    assert ticket["visited"] == []
    assert ticket["remaining_ms"] == 60_000
    assert ticket["expires_at"] == "2026-11-17T16:01:00.000Z"
    assert String.starts_with?(ticket["ticket"], "v1.")
  end

  test "a step advances the chain and a repeated subject is a loop", %{governor: governor} do
    {:ok, ticket} = Governor.open(name: governor, now: @now)

    assert {:ok, child} =
             Governor.step(ticket["ticket"], "gtd.task.get",
               name: governor,
               now: @now
             )

    assert child["depth"] == 1
    assert child["hops"] == 1
    assert child["visited"] == ["gtd.task.get"]
    assert child["trace_id"] == ticket["trace_id"]

    assert {:refused, {:loop_detected, "gtd.task.get"}} =
             Governor.step(child["ticket"], "gtd.task.get",
               name: governor,
               now: @now
             )
  end

  test "check verifies without advancing the trace", %{governor: governor} do
    {:ok, ticket} = Governor.open(name: governor, now: @now)

    assert {:ok, checked} =
             Governor.check(ticket["ticket"], "gtd.task.get",
               name: governor,
               now: @now
             )

    assert checked["depth"] == 0
    assert checked["visited"] == []

    assert {:ok, status} = Governor.status(name: governor, now: @now)
    assert status["active"] == 1
    assert [trace] = status["traces"]
    assert trace["hops"] == 0
    assert trace["visited_count"] == 0
  end

  test "an expired ticket is refused", %{governor: governor} do
    {:ok, ticket} = Governor.open(name: governor, now: @now, ttl_ms: 1_000)

    assert {:refused, :expired} =
             Governor.step(ticket["ticket"], "gtd.task.get",
               name: governor,
               now: @later
             )
  end

  test "depth and hop caps are refused by name", %{governor: governor} do
    {:ok, ticket} = Governor.open(name: governor, now: @now, max_depth: 1)

    assert {:ok, child} =
             Governor.step(ticket["ticket"], "gtd.task.get",
               name: governor,
               now: @now,
               max_depth: 1
             )

    assert {:refused, {:too_deep, 1}} =
             Governor.step(child["ticket"], "gtd.task.list",
               name: governor,
               now: @now,
               max_depth: 1
             )
  end

  test "a tampered ticket is refused", %{governor: governor} do
    {:ok, ticket} = Governor.open(name: governor, now: @now)

    assert {:refused, :invalid_ticket} =
             Governor.step(ticket["ticket"] <> "x", "gtd.task.get",
               name: governor,
               now: @now
             )
  end

  test "a ticket signed with another secret is refused", %{governor: governor} do
    other = :"governor_other_#{System.unique_integer([:positive])}"

    start_supervised!(
      Supervisor.child_spec({Governor, name: other, secret: "other-secret"}, id: other)
    )

    {:ok, ticket} = Governor.open(name: governor, now: @now)

    assert {:refused, :invalid_ticket} =
             Governor.step(ticket["ticket"], "gtd.task.get", name: other, now: @now)
  end

  test "the active-trace budget refuses a new trace", %{governor: governor} do
    assert {:ok, _ticket} = Governor.open(name: governor, now: @now, max_active: 1)

    assert {:refused, :too_many_traces} =
             Governor.open(name: governor, now: @now, max_active: 1)
  end

  test "status prunes expired traces", %{governor: governor} do
    {:ok, _ticket} = Governor.open(name: governor, now: @now, ttl_ms: 1_000)

    assert {:ok, status} = Governor.status(name: governor, now: @later)
    assert status["active"] == 0
    assert status["traces"] == []
  end

  test "invalid subjects and trace ids are refused", %{governor: governor} do
    assert {:refused, :invalid_trace_id} =
             Governor.open(name: governor, now: @now, trace_id: "a b")

    {:ok, ticket} = Governor.open(name: governor, now: @now)

    assert {:refused, {:invalid_subject, "bad subject"}} =
             Governor.step(ticket["ticket"], "bad subject", name: governor, now: @now)
  end

  test "ttl is clamped to the configured ceiling", %{governor: governor} do
    assert {:ok, ticket} =
             Governor.open(
               name: governor,
               now: @now,
               ttl_ms: 999_999,
               max_ttl_ms: 5_000
             )

    assert ticket["remaining_ms"] == 5_000
    assert ticket["expires_at"] == "2026-11-17T16:00:05.000Z"
  end
end
