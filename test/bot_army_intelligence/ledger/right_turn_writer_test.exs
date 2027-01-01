defmodule BotArmyIntelligence.Ledger.RightTurnWriterTest do
  use ExUnit.Case
  @moduletag :core

  import ExUnit.CaptureLog

  alias BotArmyIntelligence.Ledger.RightTurnWriter

  defmodule RecordingRepo do
    def insert_all(table, rows) do
      send(self(), {:insert_all, table, rows})
      {1, nil}
    end
  end

  defmodule RaisingRepo do
    def insert_all(_table, _rows), do: raise(%RuntimeError{message: "connection reset"})
  end

  # This writer had no tests in the bridge; the move is the cheapest moment to
  # give it the two that matter — which table, and what it does with a long entry.
  test "build_fields produces the row right_turns_curated expects" do
    fields =
      RightTurnWriter.build_fields(%{
        "ts" => "2026-12-09T00:00:00Z",
        "date" => "2026-12-09",
        "who" => "abby+pi",
        "entry" => "found the writer by counting replies",
        "model" => "claude",
        "task_id" => "task-1",
        "source" => "manual"
      })

    assert fields[:ts] == "2026-12-09T00:00:00Z"
    assert fields[:date] == "2026-12-09"
    assert fields[:who] == "abby+pi"
    assert fields[:entry] == "found the writer by counting replies"
    assert fields[:model] == "claude"
    assert fields[:source] == "manual"
    assert %DateTime{} = fields[:inserted_at]
  end

  test "defaults: who is Together and source is manual" do
    fields = RightTurnWriter.build_fields(%{"entry" => "a win"})

    assert fields[:who] == "Together"
    assert fields[:source] == "manual"
    # A literal year is a test that fails on New Year's Day, which is exactly what it did
    # on 2027-01-01. What the writer promises is *now*, so assert that.
    assert String.starts_with?(fields[:ts], Integer.to_string(Date.utc_today().year) <> "-")
  end

  test "a long entry is kept whole — that column is text, not varchar(255)" do
    long = String.duplicate("a sentence that is longer than the cap. ", 20)

    fields = RightTurnWriter.build_fields(%{"entry" => long})

    assert fields[:entry] == long
    assert String.length(fields[:entry]) > 255
  end

  test "a message writes right_turns_curated" do
    body = Jason.encode!(%{"ts" => "2026-12-09T00:00:00Z", "entry" => "a win"})

    assert {:noreply, _} =
             RightTurnWriter.handle_info(
               {:msg, %{topic: "system.right_turns.log", body: body}},
               %{repo: RecordingRepo}
             )

    assert_received {:insert_all, "right_turns_curated", [fields]}
    assert fields[:entry] == "a win"
  end

  test "a store write that raises is logged, not a dead subscriber" do
    body = Jason.encode!(%{"ts" => "2026-12-09T00:00:00Z", "entry" => "a win"})

    log =
      capture_log(fn ->
        assert {:noreply, _} =
                 RightTurnWriter.handle_info(
                   {:msg, %{topic: "system.right_turns.log", body: body}},
                   %{repo: RaisingRepo}
                 )
      end)

    assert log =~ "Postgres write failed"
  end
end
