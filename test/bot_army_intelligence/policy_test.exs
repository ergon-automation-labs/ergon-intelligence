defmodule BotArmyIntelligence.PolicyTest do
  use ExUnit.Case, async: true

  @moduletag :core

  alias BotArmyIntelligence.{Policy, Principal}

  @secret "policy-test-secret"
  @now ~U[2026-11-17 15:00:00Z]
  @expires "2026-11-17T16:00:00Z"

  test "a legacy request without a principal still uses Agency" do
    assert {:ok, verdict} = Policy.authorize(nil, %{"action" => "read"}, now: @now)
    assert verdict.mode == :synthesis

    assert {:refused, :principal_required} =
             Policy.authorize(nil, %{"action" => "read"}, now: @now, require_principal: true)
  end

  test "one high-risk action needs a principal while reads stay legacy" do
    policy = start_policy()
    token = principal(policy, ["gtd.task.update"], %{"actions" => 5, "writes" => 1})
    approval = %{"by" => "abby", "scope" => ["gtd.task.update"], "expires_at" => @expires}

    assert {:refused, :principal_required} =
             Policy.authorize(
               nil,
               %{"action" => "gtd.task.update"},
               now: @now,
               required_actions: ["gtd.task.update"]
             )

    assert {:ok, verdict} =
             Policy.authorize(
               token,
               %{"action" => "gtd.task.update", "approval" => approval},
               policy: policy,
               now: @now
             )

    assert verdict.mode == :execution
    assert verdict.policy["result"] == "allowed_execution"
  end

  test "a signed principal allows scoped synthesis and reports its budget" do
    policy = start_policy()
    token = principal(policy, ["read"], %{"actions" => 2, "writes" => 0})

    assert {:ok, verdict} =
             Policy.authorize(token, %{"action" => "read"}, policy: policy, now: @now)

    assert verdict.mode == :synthesis
    refute verdict.may_execute
    assert verdict.principal["sub"] == "agent:pi-nexus"
    assert verdict.policy["result"] == "allowed_synthesis"
    assert verdict.policy["budget"]["actions_used"] == 1
    assert verdict.policy["budget"]["actions_remaining"] == 1
  end

  test "a principal outside its scope is refused before Agency" do
    policy = start_policy()
    token = principal(policy, ["read"], %{})

    approval = %{"by" => "abby", "scope" => ["gtd.task.update"], "expires_at" => @expires}

    assert {:refused, {:principal_scope_missing, "gtd.task.update"}} =
             Policy.authorize(
               token,
               %{"action" => "gtd.task.update", "approval" => approval},
               policy: policy,
               now: @now
             )
  end

  test "an execution needs both a write budget and Agency approval" do
    policy = start_policy()
    token = principal(policy, ["gtd.task.*"], %{"actions" => 5, "writes" => 1})
    approval = %{"by" => "abby", "scope" => ["gtd.task.update"], "expires_at" => @expires}

    assert {:refused, :approval_required} =
             Policy.authorize(
               token,
               %{"action" => "gtd.task.update"},
               policy: policy,
               now: @now
             )

    assert {:ok, verdict} =
             Policy.authorize(
               token,
               %{"action" => "gtd.task.update", "approval" => approval},
               policy: policy,
               now: @now
             )

    assert verdict.mode == :execution
    assert verdict.may_execute
    assert verdict.policy["budget"]["writes_used"] == 1
    assert verdict.policy["budget"]["writes_remaining"] == 0

    assert {:refused, {:budget_exhausted, "writes", 1, "agent:pi-nexus"}} =
             Policy.authorize(
               token,
               %{"action" => "gtd.task.update", "approval" => approval},
               policy: policy,
               now: @now
             )
  end

  test "a denied action consumes no budget" do
    policy = start_policy()
    token = principal(policy, ["*"], %{"actions" => 1})

    assert {:refused, :approval_required} =
             Policy.authorize(token, %{"action" => "deploy"}, policy: policy, now: @now)

    assert {:ok, %{policy: %{"budget" => %{"actions_used" => 1}}}} =
             Policy.authorize(token, %{"action" => "read"}, policy: policy, now: @now)

    assert {:refused, {:budget_exhausted, "actions", 1, "agent:pi-nexus"}} =
             Policy.authorize(token, %{"action" => "read"}, policy: policy, now: @now)
  end

  test "revocation refuses the next request and lifting it restores access" do
    policy = start_policy()
    token = principal(policy, ["read"], %{})

    assert {:ok, revocation} =
             Policy.revoke("agent:pi-nexus",
               by: "abby",
               reason: "off the wire",
               policy: policy,
               now: @now
             )

    assert revocation["persisted"] == true

    assert {:refused, {:principal_revoked, "agent:pi-nexus", summary}} =
             Policy.authorize(token, %{"action" => "read"}, policy: policy, now: @now)

    assert summary["reason"] == "off the wire"
    assert summary["by"] == "abby"

    assert {:ok, _} =
             Policy.lift("agent:pi-nexus",
               by: "abby",
               reason: "back on",
               policy: policy,
               now: @now
             )

    assert {:ok, _} = Policy.authorize(token, %{"action" => "read"}, policy: policy, now: @now)
  end

  test "a trace freeze refuses only that trace" do
    policy = start_policy()
    token = principal(policy, ["read"], %{"actions" => 5, "actions_per_trace" => 2})

    assert {:ok, _} =
             Policy.revoke("agent:pi-nexus",
               trace_id: "trace-1",
               by: "abby",
               reason: "loop",
               policy: policy,
               now: @now
             )

    assert {:refused, {:trace_frozen, "trace-1", %{"reason" => "loop"}}} =
             Policy.authorize(
               token,
               %{"action" => "read", "trace_id" => "trace-1"},
               policy: policy,
               now: @now
             )

    assert {:ok, _} =
             Policy.authorize(
               token,
               %{"action" => "read", "trace_id" => "trace-2"},
               policy: policy,
               now: @now
             )
  end

  test "a per-trace budget is separate from the principal budget" do
    policy = start_policy()
    token = principal(policy, ["read"], %{"actions" => 10, "actions_per_trace" => 1})

    assert {:ok, _} =
             Policy.authorize(
               token,
               %{"action" => "read", "trace_id" => "trace-1"},
               policy: policy,
               now: @now
             )

    assert {:refused, {:budget_exhausted, "trace_actions", 1, "trace-1"}} =
             Policy.authorize(
               token,
               %{"action" => "read", "trace_id" => "trace-1"},
               policy: policy,
               now: @now
             )

    assert {:ok, _} =
             Policy.authorize(
               token,
               %{"action" => "read", "trace_id" => "trace-2"},
               policy: policy,
               now: @now
             )
  end

  test "a request without an action is refused without crashing the audit" do
    policy = start_policy()
    token = principal(policy, ["*"], %{})

    assert {:refused, :action_required} =
             Policy.authorize(token, %{}, policy: policy, now: @now)

    assert {:ok, status} = Policy.status(policy: policy, now: @now)
    assert [%{"result" => "refused", "action" => nil}] = status["recent_events"]
  end

  test "an expired principal is refused" do
    policy = start_policy()

    assert {:ok, view} =
             Principal.issue(%{"sub" => "agent:pi-nexus", "scopes" => ["read"]},
               secret: @secret,
               now: @now,
               ttl_ms: 1_000
             )

    assert {:refused, :principal_expired} =
             Policy.authorize(view["token"], %{"action" => "read"},
               policy: policy,
               now: DateTime.add(@now, 2, :second)
             )
  end

  test "an unreadable revocation store refuses governed actions" do
    policy =
      start_policy(loader: fn _opts -> {:error, :kv_down} end, revocations: nil)

    token = principal(policy, ["read"], %{})

    assert {:refused, {:policy_not_ready, :kv_down}} =
             Policy.authorize(token, %{"action" => "read"}, policy: policy, now: @now)

    assert {:ok, status} = Policy.status(policy: policy, now: @now)
    assert status["ready"] == false
    assert status["load_error"] == ":kv_down"
  end

  test "a revocation that cannot be persisted still takes effect locally" do
    policy =
      start_policy(
        persister: fn _row -> {:error, :kv_down} end,
        loader: fn _opts -> {:ok, []} end
      )

    token = principal(policy, ["read"], %{})

    assert {:ok, %{"persisted" => false}} =
             Policy.revoke("agent:pi-nexus",
               by: "abby",
               reason: "safe locally",
               policy: policy,
               now: @now
             )

    assert {:refused, {:principal_revoked, "agent:pi-nexus", _}} =
             Policy.authorize(token, %{"action" => "read"}, policy: policy, now: @now)
  end

  test "status names principals, usage, and active revocations without payloads" do
    policy = start_policy()
    token = principal(policy, ["read"], %{"actions" => 5})

    assert {:ok, _} = Policy.authorize(token, %{"action" => "read"}, policy: policy, now: @now)

    assert {:ok, _} =
             Policy.revoke("agent:pi-nexus",
               by: "abby",
               reason: "audit",
               policy: policy,
               now: @now
             )

    assert {:ok, status} = Policy.status(policy: policy, now: @now)
    assert status["kind"] == "intelligence.policy_status"
    assert status["ready"] == true
    assert status["required_actions"] == ["gtd.task.update"]
    assert [%{"sub" => "agent:pi-nexus", "actions" => 1}] = status["principals"]
    assert [%{"subject" => "agent:pi-nexus", "reason" => "audit"}] = status["revocations"]

    refute inspect(status) =~ "payload"
    assert Enum.any?(status["recent_events"], &(&1["result"] == "revoked"))
    assert Enum.any?(status["recent_events"], &(&1["result"] == "allowed"))
  end

  test "an unknown policy server fails closed" do
    token =
      Principal.issue(%{"sub" => "agent:pi-nexus", "scopes" => ["read"]},
        secret: @secret,
        now: @now
      )
      |> elem(1)
      |> Map.fetch!("token")

    assert {:error, {:policy_unavailable, _reason}} =
             Policy.authorize(token, %{"action" => "read"}, policy: :no_such_policy)
  end

  defp principal(policy, scopes, budget) do
    assert {:ok, view} =
             Principal.issue(
               %{"sub" => "agent:pi-nexus", "scopes" => scopes, "budget" => budget},
               secret: @secret,
               now: @now
             )

    assert {:ok, _} = Policy.status(policy: policy, now: @now)
    view["token"]
  end

  defp start_policy(opts \\ []) do
    name = :"policy_#{System.unique_integer([:positive])}"

    opts =
      [name: name, secret: @secret, persister: fn _row -> :ok end]
      |> Keyword.merge(opts)
      |> then(fn opts ->
        if Keyword.get(opts, :loader) do
          Keyword.delete(opts, :revocations)
        else
          Keyword.put(opts, :revocations, Keyword.get(opts, :revocations, []))
        end
      end)

    start_supervised!(Supervisor.child_spec({Policy, opts}, id: name))
    name
  end
end
