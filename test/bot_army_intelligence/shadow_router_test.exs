defmodule BotArmyIntelligence.ShadowRouterTest do
  use ExUnit.Case, async: true

  @moduletag :core

  alias BotArmyIntelligence.ShadowRouter

  test "routes to the canary suffix and back idempotently" do
    assert {:ok, "bridge.task.list.canary"} =
             ShadowRouter.route("bridge.task.list", shadow: true)

    assert {:ok, "bridge.task.list.canary"} =
             ShadowRouter.canary_subject("bridge.task.list.canary")

    assert {:ok, "bridge.task.list"} =
             ShadowRouter.production_subject("bridge.task.list.canary")

    assert {:ok, "bridge.task.list"} = ShadowRouter.route("bridge.task.list.canary")
    assert ShadowRouter.canary?("bridge.task.list.canary")
    refute ShadowRouter.canary?("bridge.task.list")
  end

  test "refuses a malformed or wildcard subject" do
    assert {:error, :empty_subject} = ShadowRouter.route("  ")
    assert {:error, {:invalid_subject, "bridge.task.*"}} = ShadowRouter.route("bridge.task.*")

    assert {:error, {:invalid_subject, "bridge task list"}} =
             ShadowRouter.route("bridge task list")
  end

  test "describes the plan without touching production" do
    assert {:ok, plan} =
             ShadowRouter.plan("bridge.task.list",
               manifest: "bot_army_infra/live_proof/claude_bridge.air.json"
             )

    assert plan.production == "bridge.task.list"
    assert plan.canary == "bridge.task.list.canary"
    assert plan.manifest == "bot_army_infra/live_proof/claude_bridge.air.json"
    assert plan.proof_required
    assert plan.promotion.from == plan.canary
    assert plan.promotion.to == plan.production
    assert plan.promotion.apply == "hot_swap"
  end

  test "promotes only after a live proof answered on the canary subject" do
    proof = %{"ok" => true, "subject" => "bridge.task.list.canary"}

    assert {:ok, promoted} = ShadowRouter.promote("bridge.task.list.canary", proof)
    assert promoted.production == "bridge.task.list"
    assert promoted.canary == "bridge.task.list.canary"
    assert promoted.promoted_at =~ "Z"
  end

  test "refuses a failed, missing, or mismatched proof" do
    assert {:error, :live_proof_required} =
             ShadowRouter.promote("bridge.task.list", nil)

    assert {:error, {:live_proof_failed, "no responder"}} =
             ShadowRouter.promote("bridge.task.list", %{"ok" => false, "reason" => "no responder"})

    assert {:error, {:proof_subject_mismatch, "bridge.task.list.canary", "other.canary"}} =
             ShadowRouter.promote("bridge.task.list", %{
               "ok" => true,
               "subject" => "other.canary"
             })
  end
end
