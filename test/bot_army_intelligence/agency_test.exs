defmodule BotArmyIntelligence.AgencyTest do
  use ExUnit.Case, async: true

  @moduletag :core

  alias BotArmyIntelligence.Agency

  @now ~U[2026-11-17 15:00:00Z]
  @later "2026-11-17T16:00:00Z"

  test "classifies reads as synthesis and writes as execution" do
    assert {:ok, :synthesis} = Agency.classify("read")
    assert {:ok, :synthesis} = Agency.classify(:synthesize)
    assert {:ok, :execution} = Agency.classify("task.update")
    assert {:ok, :execution} = Agency.classify("publish")
    assert {:error, {:unknown_action, "teleport"}} = Agency.classify("teleport")
  end

  test "a read is allowed without approval but may not execute" do
    assert {:ok, verdict} = Agency.authorize(%{"action" => "read"})
    assert verdict.mode == :synthesis
    refute verdict.may_execute
  end

  test "an execution without approval is refused" do
    assert {:refused, :approval_required} =
             Agency.authorize(%{"action" => "task.update"}, now: @now)

    assert {:refused, :approval_owner_required} =
             Agency.authorize(
               %{
                 "action" => "task.update",
                 "approval" => %{"scope" => ["task.update"], "expires_at" => @later}
               },
               now: @now
             )
  end

  test "an execution with owner, scope, and a live expiry is allowed" do
    assert {:ok, verdict} =
             Agency.authorize(
               %{
                 "action" => "task.update",
                 "approval" => %{
                   "by" => "abby",
                   "scope" => ["task.update"],
                   "expires_at" => @later,
                   "ticket" => "task-123"
                 }
               },
               now: @now
             )

    assert verdict.mode == :execution
    assert verdict.may_execute
    assert verdict.approval.by == "abby"
    assert verdict.approval.ticket == "task-123"
  end

  test "wildcard scope is accepted, expired approval is not" do
    assert {:ok, %{may_execute: true}} =
             Agency.authorize(
               %{
                 "action" => "deploy",
                 "approval" => %{"by" => "abby", "scope" => "*", "expires_at" => @later}
               },
               now: @now
             )

    assert {:refused, :approval_expired} =
             Agency.authorize(
               %{
                 "action" => "deploy",
                 "approval" => %{
                   "by" => "abby",
                   "scope" => ["deploy"],
                   "expires_at" => "2026-11-17T14:00:00Z"
                 }
               },
               now: @now
             )
  end

  test "a synthesis proposal that contains a write is refused" do
    request = %{"action" => "read"}

    assert {:refused, {:synthesis_cannot_execute, "delete"}} =
             Agency.guard(request, %{"action" => "delete"})

    assert {:refused, {:synthesis_cannot_execute, "publish"}} =
             Agency.guard(request, %{"actions" => ["read", "publish"]})

    assert {:refused, {:synthesis_cannot_execute, "execute"}} =
             Agency.guard(request, %{"execute" => true})
  end

  test "a safe synthesis proposal is wrapped as non-executable" do
    assert {:ok, guarded} =
             Agency.guard(%{"action" => "read"}, %{"response" => "the answer is 42"})

    assert guarded.mode == :synthesis
    refute guarded.executable
    assert guarded.proposal["response"] == "the answer is 42"
  end

  test "synthesize runs only a synthesis request and guards the output" do
    assert {:ok, result} =
             Agency.synthesize(
               fn -> %{"summary" => "done"} end,
               %{"action" => "summarize", "trace_id" => "t-1"}
             )

    assert result.mode == :synthesis
    refute result.executable
    assert result.trace_id == "t-1"

    assert {:refused, {:synthesis_cannot_execute, "deploy"}} =
             Agency.synthesize(fn -> %{"action" => "deploy"} end, %{"action" => "read"})
  end

  test "synthesize refuses to run an execution request" do
    assert {:refused, :synthesis_request_required} =
             Agency.synthesize(fn -> :never end, %{"action" => "deploy"})
  end

  test "a crashing synthesis is an error, not a verdict" do
    assert {:error, {:synthesis_failed, "boom"}} =
             Agency.synthesize(fn -> raise "boom" end, %{"action" => "read"})
  end

  defmodule FakeDecision do
    def query(query, opts) do
      send(self(), {:query, query, opts})
      {:ok, %{"decision" => "approve", "because" => "the request names what it touches"}}
    end
  end

  test "verify_intent asks the decision model in the verdict schema and returns a verdict" do
    assert {:ok, verdict} =
             Agency.verify_intent(%{"action" => "deploy"},
               decision_model: FakeDecision,
               now: @now
             )

    assert_received {:query, query, opts}
    assert query =~ "Action: deploy"
    assert query =~ "\"decision\": \"approve\" | \"refuse\" | \"unclear\""
    assert opts[:now] == @now
    refute Keyword.has_key?(opts, :decision_model)

    assert verdict["decision"] == "approve"
    assert verdict["because"] =~ "names what it touches"
  end

  test "verify_intent never passes a model's imagined result through as a verdict" do
    defmodule FabricatingDecision do
      def query(_query, _opts) do
        {:ok,
         %{
           "status" => "success",
           "deleted_task_id" => "3a43169d",
           "message" => "Task successfully deleted."
         }}
      end
    end

    assert {:ok, verdict} =
             Agency.verify_intent(
               %{"action" => "gtd.task.delete", "payload" => %{"task_id" => "3a43169d"}},
               decision_model: FabricatingDecision
             )

    assert verdict["decision"] == "unclear"
    assert verdict["raw"]["deleted_task_id"] == "3a43169d"
  end

  test "verify_intent reports a model failure rather than inventing a verdict" do
    defmodule DownDecision do
      def query(_query, _opts), do: {:error, {:provider_unavailable, :ollama}}
    end

    assert {:error, {:provider_unavailable, :ollama}} =
             Agency.verify_intent(%{"action" => "gtd.task.delete"}, decision_model: DownDecision)
  end

  test "verify_intent refuses a request with nothing to verify" do
    assert {:error, :missing_action} =
             Agency.verify_intent(%{"payload" => %{}}, decision_model: FakeDecision)
  end

  test "verify_intent refuses when the decision model is not available" do
    assert {:error, {:decision_model_unavailable, BotArmyIntelligence.NoSuchDecision}} =
             Agency.verify_intent(%{"action" => "read"},
               decision_model: BotArmyIntelligence.NoSuchDecision
             )
  end
end
