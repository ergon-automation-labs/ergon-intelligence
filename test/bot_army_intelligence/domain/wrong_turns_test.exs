defmodule BotArmyIntelligence.Domain.WrongTurnsTest do
  use ExUnit.Case, async: true

  @moduletag :core

  alias BotArmyIntelligence.Domain.RightTurns
  alias BotArmyIntelligence.Domain.WrongTurns

  defp row(overrides \\ %{}) do
    Map.merge(
      %{
        "id" => "wt-1",
        "ts" => "2026-11-17T10:00:00Z",
        "date" => "2026-11-17",
        "error_class" => "wrong_approach",
        "reason" => "Read the test broker",
        "who" => "agent",
        "model" => "pi",
        "task_id" => "task-1",
        "status" => "classified",
        "lesson" => "Prove the port."
      },
      overrides
    )
  end

  defp raw_row(turn) do
    [
      turn["id"],
      turn["ts"],
      turn["date"],
      turn["error_class"],
      turn["reason"],
      turn["who"],
      turn["model"],
      turn["task_id"],
      turn["status"],
      turn["lesson"]
    ]
  end

  test "filters by class, task_id, model, and query" do
    rows = [
      raw_row(row()),
      raw_row(row(%{"id" => "wt-2", "error_class" => "near_miss", "task_id" => "task-2"}))
    ]

    assert [%{"id" => "wt-1"}] =
             WrongTurns.map_rows(rows, class: "wrong_approach", model: "pi", task_id: "task-1")

    assert [%{"id" => "wt-2"}] = WrongTurns.map_rows(rows, query: "broker") |> Enum.take(-1)
  end

  test "a question finds the row whose words it shares" do
    # A worker asks a question; it does not quote the ledger. Before TextMatch this
    # returned [] and collective memory answered "no lesson matched" (2026-12-01).
    rows = [
      raw_row(row(%{"reason" => "The deploy built on the node's checkout and shipped 0.2.6"}))
    ]

    assert [%{"id" => "wt-1"}] =
             WrongTurns.map_rows(rows, query: "why did the deploy ship the older version")
  end

  test "a bad row is dropped instead of crashing the read" do
    assert WrongTurns.map_rows([[:not, :enough]], []) == []
  end

  test "recent_strict names the table and reason when the read fails" do
    defmodule FailingRepo do
      def query(_sql), do: {:error, :econnrefused}
    end

    assert {:error, {:read_failed, "wrong_turns_curated", :econnrefused}} =
             WrongTurns.recent_strict(repo: FailingRepo)
  end

  test "right turns expose the same strict read failure" do
    defmodule FailingRightRepo do
      def query(_sql), do: {:error, :timeout}
    end

    assert {:error, {:read_failed, "right_turns_curated", :timeout}} =
             RightTurns.recent_strict(repo: FailingRightRepo)
  end
end
