defmodule BotArmyIntelligence.Domain.FrictionTest do
  use ExUnit.Case, async: true

  @moduletag :core

  alias BotArmyIntelligence.Domain.Friction

  @rows [
    [
      "fp-1",
      "2026-11-17T10:00:00Z",
      "2026-11-17",
      "tooling",
      "The suite used the production broker",
      "agent",
      "pi",
      "task-1",
      "classified",
      "Pin the test broker port."
    ],
    [
      "fp-2",
      "2026-11-16T10:00:00Z",
      "2026-11-16",
      "manual_toil",
      "Deploy needed three manual steps",
      "agent",
      "pi",
      "task-2",
      "classified",
      "Add a Make target for the deploy."
    ]
  ]

  test "maps rows and filters by class, task_id, and query" do
    assert [%{"id" => "fp-1"}] = Friction.map_rows(@rows, class: "tooling")
    assert [%{"id" => "fp-2"}] = Friction.map_rows(@rows, task_id: "task-2")
    assert [%{"id" => "fp-1"}] = Friction.map_rows(@rows, query: "production broker")
  end

  test "drops malformed rows instead of inventing a friction point" do
    assert Friction.map_rows([[:not, :enough]], []) == []
  end

  test "a read failure is named, not treated as an empty ledger" do
    defmodule FailingRepo do
      def query(_sql), do: {:error, :econnrefused}
    end

    assert {:error, {:read_failed, "friction_points_curated", :econnrefused}} =
             Friction.recent_strict(repo: FailingRepo)
  end
end
