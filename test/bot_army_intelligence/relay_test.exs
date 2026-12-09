defmodule BotArmyIntelligence.RelayTest do
  use ExUnit.Case, async: true

  @moduletag :core

  alias BotArmyIntelligence.{Governor, Policy, Principal, Relay}

  @now ~U[2026-11-17 16:00:00Z]

  test "patterns match exact subjects, one token, and a tail" do
    assert Relay.subject_matches?("gtd.task.list", "gtd.task.list")
    assert Relay.subject_matches?("gtd.task.*", "gtd.task.list")
    refute Relay.subject_matches?("gtd.task.*", "gtd.task.update.slow")
    assert Relay.subject_matches?("gtd.>", "gtd.task.update")
    refute Relay.subject_matches?("gtd.>", "gtd")
    refute Relay.subject_matches?("gtd.>", "gtdx.task")
    refute Relay.subject_matches?("gtd.*", "gtd")
  end

  test "a relay ticket is advanced, returned, and looped" do
    name = :"relay_governor_#{System.unique_integer([:positive])}"

    start_supervised!(
      Supervisor.child_spec({Governor, name: name, secret: "relay-test-secret"}, id: name)
    )

    assert {:ok, opened} = Governor.open(name: name, origin: "relay-test")

    request = fn _subject, _payload, _opts -> {:ok, %{"ok" => true}} end

    assert {:ok, answer} =
             Relay.request("gtd.task.list", %{},
               allow: ["gtd.task.*"],
               ticket: opened["ticket"],
               governor: name,
               request: request
             )

    assert answer["governor"]["trace_id"] == opened["trace_id"]
    assert answer["governor"]["depth"] == 1
    assert answer["governor"]["visited"] == ["gtd.task.list"]
    assert is_binary(answer["ticket"])

    assert {:refused, {:loop_detected, "gtd.task.list"}} =
             Relay.request("gtd.task.list", %{},
               allow: ["gtd.task.*"],
               ticket: answer["ticket"],
               governor: name,
               request: request
             )
  end

  test "an empty allow-list refuses everything" do
    assert Relay.allowlist(allow: []) == []
    refute Relay.allowed?("gtd.task.list", [])
  end

  test "a subject outside the allow-list is refused before transport" do
    assert {:refused, {:subject_not_allowed, "trading.orders.create"}} =
             Relay.request("trading.orders.create", %{}, allow: ["gtd.>"], now: @now)
  end

  test "an execution action needs an approval, and without one transport never runs" do
    parent = self()

    request = fn subject, payload, opts ->
      send(parent, {:called, subject, payload, opts})
      {:ok, %{"ok" => true}}
    end

    assert {:refused, :approval_required} =
             Relay.request(
               "gtd.task.update",
               %{"task_id" => "t-1"},
               allow: ["gtd.task.*"],
               request: request,
               required_actions: [],
               now: @now
             )

    refute_received {:called, _, _, _}
  end

  test "a required action without a principal is refused on the legacy path" do
    parent = self()

    request = fn subject, payload, opts ->
      send(parent, {:called, subject, payload, opts})
      {:ok, %{"ok" => true}}
    end

    approval = %{
      "by" => "abby",
      "scope" => ["gtd.task.update"],
      "expires_at" => "2026-11-17T17:00:00Z"
    }

    assert {:refused, :principal_required} =
             Relay.request(
               "gtd.task.update",
               %{"task_id" => "t-1"},
               allow: ["gtd.task.*"],
               approval: approval,
               request: request,
               require_principal: false,
               required_actions: ["gtd.task.update"],
               now: @now
             )

    refute_received {:called, _, _, _}
  end

  test "an approved execution is relayed and reports its verdict" do
    parent = self()

    request = fn subject, payload, opts ->
      send(parent, {:called, subject, payload, opts})
      {:ok, %{"ok" => true, "id" => "t-1"}}
    end

    approval = %{
      "by" => "abby",
      "scope" => ["gtd.task.update"],
      "expires_at" => "2026-11-17T17:00:00Z"
    }

    assert {:ok, answer} =
             Relay.request(
               "gtd.task.update",
               %{"task_id" => "t-1"},
               allow: ["gtd.task.*"],
               approval: approval,
               request: request,
               required_actions: [],
               now: @now
             )

    assert answer["mode"] == "execution"
    assert answer["may_execute"] == true
    assert answer["subject"] == "gtd.task.update"
    assert answer["response"] == %{"ok" => true, "id" => "t-1"}
    assert_received {:called, "gtd.task.update", %{"task_id" => "t-1"}, [timeout_ms: 10_000]}
  end

  test "a synthesis read is relayed without approval and cannot execute" do
    request = fn _subject, _payload, _opts -> {:ok, %{"tasks" => []}} end

    assert {:ok, answer} =
             Relay.request(
               "gtd.task.list",
               %{},
               allow: ["gtd.task.*"],
               request: request,
               now: @now
             )

    assert answer["mode"] == "synthesis"
    assert answer["may_execute"] == false
  end

  test "a principal-bearing relay names its principal and policy result" do
    policy = :"relay_policy_#{System.unique_integer([:positive])}"

    start_supervised!(
      Supervisor.child_spec(
        {Policy,
         name: policy,
         secret: "relay-policy-secret",
         revocations: [],
         persister: fn _row -> :ok end},
        id: policy
      )
    )

    assert {:ok, view} =
             Principal.issue(
               %{"sub" => "agent:pi-relay", "scopes" => ["gtd.>"]},
               secret: "relay-policy-secret",
               now: @now
             )

    request = fn _subject, _payload, _opts -> {:ok, %{"tasks" => []}} end

    assert {:ok, answer} =
             Relay.request("gtd.task.list", %{},
               allow: ["gtd.>"],
               principal: view["token"],
               trace_id: "trace-relay",
               policy: policy,
               request: request,
               now: @now
             )

    assert answer["principal"]["sub"] == "agent:pi-relay"
    assert answer["policy"]["result"] == "allowed_synthesis"
    assert answer["policy"]["budget"]["trace"]["trace_id"] == "trace-relay"
    assert answer["mode"] == "synthesis"
  end

  test "a signed ticket trace, not the caller trace id, is what a freeze binds" do
    policy = :"relay_policy_#{System.unique_integer([:positive])}"
    governor = :"relay_governor_#{System.unique_integer([:positive])}"

    start_supervised!(
      Supervisor.child_spec(
        {Policy,
         name: policy,
         secret: "relay-policy-secret",
         revocations: [],
         persister: fn _row -> :ok end},
        id: policy
      )
    )

    start_supervised!(
      Supervisor.child_spec(
        {Governor, name: governor, secret: "relay-governor-secret"},
        id: governor
      )
    )

    assert {:ok, view} =
             Principal.issue(
               %{"sub" => "agent:pi-frozen", "scopes" => ["gtd.>"]},
               secret: "relay-policy-secret",
               now: @now
             )

    assert {:ok, opened} = Governor.open(name: governor, origin: "relay-test", now: @now)

    assert {:ok, _} =
             Policy.revoke("agent:pi-frozen",
               trace_id: opened["trace_id"],
               by: "operator",
               reason: "live-proof freeze",
               policy: policy,
               now: @now
             )

    parent = self()

    request = fn subject, payload, opts ->
      send(parent, {:called, subject, payload, opts})
      {:ok, %{"tasks" => []}}
    end

    assert {:refused, {:trace_frozen, trace, summary}} =
             Relay.request("gtd.task.list", %{},
               allow: ["gtd.>"],
               ticket: opened["ticket"],
               principal: view["token"],
               trace_id: "caller-chosen",
               policy: policy,
               governor: governor,
               request: request,
               now: @now
             )

    assert trace == opened["trace_id"]
    assert summary["reason"] == "live-proof freeze"
    refute_received {:called, _, _, _}

    assert {:ok, _} =
             Policy.lift("agent:pi-frozen",
               trace_id: opened["trace_id"],
               by: "operator",
               reason: "freeze lifted",
               policy: policy,
               now: @now
             )

    assert {:ok, answer} =
             Relay.request("gtd.task.list", %{},
               allow: ["gtd.>"],
               ticket: opened["ticket"],
               principal: view["token"],
               trace_id: "caller-chosen",
               policy: policy,
               governor: governor,
               request: request,
               now: @now
             )

    assert answer["policy"]["trace_id"] == opened["trace_id"]
    assert_received {:called, "gtd.task.list", _, _}
  end

  test "the timeout is clamped to the relay bounds" do
    parent = self()

    request = fn _subject, _payload, opts ->
      send(parent, {:timeout, opts[:timeout_ms]})
      {:ok, %{}}
    end

    assert {:ok, _} =
             Relay.request("gtd.task.list", %{},
               allow: ["gtd.>"],
               request: request,
               timeout_ms: 1
             )

    assert {:ok, _} =
             Relay.request("gtd.task.list", %{},
               allow: ["gtd.>"],
               request: request,
               timeout_ms: 99_999
             )

    assert_received {:timeout, 500}
    assert_received {:timeout, 30_000}
  end

  test "invalid subjects are refused" do
    assert {:refused, :empty_subject} = Relay.request("  ", %{}, allow: ["gtd.>"])

    assert {:refused, {:invalid_subject, "gtd.task.>"}} =
             Relay.request("gtd.task.>", %{}, allow: ["gtd.>"])

    assert {:refused, {:invalid_subject, "gtd..task"}} =
             Relay.request("gtd..task", %{}, allow: ["gtd.>"])

    assert {:refused, {:invalid_subject, "$SYS.>"}} =
             Relay.request("$SYS.>", %{}, allow: ["$SYS.>"])
  end

  test "transport failures are named" do
    request = fn _subject, _payload, _opts -> {:error, :timeout} end

    assert {:error, {:relay_failed, "gtd.task.list", :timeout}} =
             Relay.request("gtd.task.list", %{}, allow: ["gtd.>"], request: request)
  end
end
