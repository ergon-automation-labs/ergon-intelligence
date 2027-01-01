defmodule BotArmyIntelligence.Ledger.WrongTurnWriterTest do
  use ExUnit.Case
  @moduletag :core

  import ExUnit.CaptureLog

  alias BotArmyIntelligence.Ledger.WrongTurnWriter

  defmodule RecordingRepo do
    def insert_all(table, rows) do
      send(self(), {:insert_all, table, rows})
      {1, nil}
    end
  end

  defmodule RaisingRepo do
    def insert_all(_table, _rows), do: raise(%RuntimeError{message: "connection reset"})
  end

  test "build_fields produces a full insertable keyword list" do
    fields =
      WrongTurnWriter.build_fields(%{
        "ts" => "2026-08-29T08:00:00Z",
        "date" => "2026-08-29",
        "error_class" => "buggy_code",
        "reason" => "bad module ref",
        "who" => "healer",
        "model" => "model-x",
        "task_id" => "task-1",
        "status" => "confirmed",
        "lesson" => "test prod deploy"
      })

    assert fields[:ts] == "2026-08-29T08:00:00Z"
    assert fields[:date] == "2026-08-29"
    assert fields[:error_class] == "buggy_code"
    assert fields[:reason] == "bad module ref"
    assert fields[:who] == "healer"
    assert fields[:model] == "model-x"
    assert fields[:task_id] == "task-1"
    assert fields[:status] == "confirmed"
    assert fields[:lesson] == "test prod deploy"
    assert %DateTime{} = fields[:inserted_at]
  end

  test "build_fields applies defaults for missing ts/who/status" do
    # `who: "healer"` is carried over unchanged from the bridge. The friction
    # writer stopped crediting a human who was not there; this one still does,
    # and a move is not the place to change what a row says.
    fields = WrongTurnWriter.build_fields(%{"error_class" => "other", "reason" => "r"})

    # A literal year is a test that fails on New Year's Day, which is exactly what it did
    # on 2027-01-01. What the writer promises is *now*, so assert that.
    assert String.starts_with?(fields[:ts], Integer.to_string(Date.utc_today().year) <> "-")
    assert fields[:who] == "healer"
    assert fields[:status] == "confirmed"
    assert %DateTime{} = fields[:inserted_at]
  end

  test "build_fields encodes non-string values" do
    fields =
      WrongTurnWriter.build_fields(%{
        "ts" => "2026-08-29T08:00:00Z",
        "reason" => "r",
        "task_id" => 42
      })

    assert fields[:task_id] == "42"
  end

  test "a message writes the ledger table this bot owns" do
    body = Jason.encode!(%{"ts" => "2026-12-09T00:00:00Z", "reason" => "r"})

    assert {:noreply, _} =
             WrongTurnWriter.handle_info(
               {:msg, %{topic: "system.wrong_turns.log", body: body}},
               %{repo: RecordingRepo}
             )

    assert_received {:insert_all, "wrong_turns_curated", [_fields]}
  end

  test "a store write that raises is logged, not a dead subscriber" do
    body = Jason.encode!(%{"ts" => "2026-12-09T00:00:00Z", "reason" => "r"})

    log =
      capture_log(fn ->
        assert {:noreply, _} =
                 WrongTurnWriter.handle_info(
                   {:msg, %{topic: "system.wrong_turns.log", body: body}},
                   %{repo: RaisingRepo}
                 )
      end)

    assert log =~ "Postgres write failed"
  end
end
