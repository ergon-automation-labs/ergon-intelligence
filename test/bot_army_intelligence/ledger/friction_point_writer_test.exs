defmodule BotArmyIntelligence.Ledger.FrictionPointWriterTest do
  use ExUnit.Case
  @moduletag :core

  import ExUnit.CaptureLog

  alias BotArmyIntelligence.Ledger.FrictionPointWriter

  # `handle_info/2` is called in the test process, so a double that answers to
  # `self()` is answering the test. No broker, no pool, no sandbox.
  defmodule RecordingRepo do
    def insert_all(table, rows) do
      send(self(), {:insert_all, table, rows})
      {1, nil}
    end
  end

  defmodule RaisingRepo do
    def insert_all(_table, _rows) do
      raise(%RuntimeError{message: "pgbouncer tunnel is down"})
    end
  end

  defp state(repo), do: %{repo: repo}

  test "build_fields produces a full insertable keyword list" do
    fields =
      FrictionPointWriter.build_fields(%{
        "ts" => "2026-08-29T08:00:00Z",
        "date" => "2026-08-29",
        "friction_class" => "cognitive_load",
        "reason" => "looked up path twice",
        "who" => "healer",
        "model" => "model-x",
        "task_id" => "task-1",
        "status" => "confirmed",
        "lesson" => "make a target"
      })

    assert fields[:ts] == "2026-08-29T08:00:00Z"
    assert fields[:date] == "2026-08-29"
    assert fields[:friction_class] == "cognitive_load"
    assert fields[:reason] == "looked up path twice"
    assert fields[:who] == "healer"
    assert fields[:model] == "model-x"
    assert fields[:task_id] == "task-1"
    assert fields[:status] == "confirmed"
    assert fields[:lesson] == "make a target"
    assert %DateTime{} = fields[:inserted_at]
  end

  test "build_fields applies defaults for missing ts/who/status" do
    fields = FrictionPointWriter.build_fields(%{"friction_class" => "other", "reason" => "r"})

    # A literal year is a test that fails on New Year's Day, which is exactly what it did
    # on 2027-01-01. What the writer promises is *now*, so assert that.
    assert String.starts_with?(fields[:ts], Integer.to_string(Date.utc_today().year) <> "-")
    assert fields[:date] == String.slice(fields[:ts], 0, 10)
    assert fields[:who] == "unattributed"
    assert fields[:status] == "confirmed"
    assert %DateTime{} = fields[:inserted_at]
  end

  test "build_fields encodes non-string values" do
    fields =
      FrictionPointWriter.build_fields(%{
        "ts" => "2026-08-29T08:00:00Z",
        "reason" => "r",
        "task_id" => 42
      })

    assert fields[:task_id] == "42"
  end

  test "build_fields reads the plugin dialect (opencode friction-tracker)" do
    fields =
      FrictionPointWriter.build_fields(%{
        "timestamp" => "2026-12-08T22:08:00-0700",
        "model" => "unknown",
        "pattern" => "repeated_command",
        "description" => "ran the same make target three times",
        "tool" => "Bash",
        "file" => "",
        "command" => "make test",
        "repo_name" => "elixir_bots",
        "repo_url" => "https://example.invalid/elixir_bots"
      })

    assert fields[:ts] == "2026-12-08T22:08:00-0700"
    # The local date is preserved, so the row lands in the right week.
    assert fields[:date] == "2026-12-08"
    assert fields[:reason] == "ran the same make target three times"
    assert fields[:who] == "unattributed"
    assert fields[:model] == "unknown"
    assert fields[:status] == "confirmed"
  end

  test "build_fields falls back to the plugin pattern when description is blank" do
    fields =
      FrictionPointWriter.build_fields(%{
        "timestamp" => "2026-12-08T10:00:00Z",
        "pattern" => "repeated_command"
      })

    assert fields[:reason] == "repeated_command"
  end

  test "build_fields prefers the curated dialect when both are present" do
    fields =
      FrictionPointWriter.build_fields(%{
        "ts" => "2026-12-08T10:00:00Z",
        "reason" => "curated reason",
        "timestamp" => "2026-12-09T10:00:00Z",
        "description" => "plugin reason"
      })

    assert fields[:ts] == "2026-12-08T10:00:00Z"
    assert fields[:reason] == "curated reason"
  end

  test "an unrecognised payload warns instead of inserting a silent blank row" do
    log =
      capture_log(fn ->
        fields = FrictionPointWriter.build_fields(%{"model" => "unknown"})
        assert fields[:reason] == nil
      end)

    assert log =~ "neither dialect"
    assert log =~ "model"
  end

  test "a reason-less payload is stored unparsed, not confirmed" do
    # The phantom rows: 4,981 written 2026-08…12 as `status=confirmed` with a null
    # reason, so a publisher's schema miss looked like measured friction and padded
    # every count. The row is still kept — it is evidence — but counted apart.
    log =
      capture_log(fn ->
        fields = FrictionPointWriter.build_fields(%{"model" => "unknown"})
        assert fields[:status] == "unparsed"
      end)

    assert log =~ "status=unparsed"
  end

  test "a known dialect with no reason is unparsed too, and the warning says which" do
    log =
      capture_log(fn ->
        fields = FrictionPointWriter.build_fields(%{"ts" => "2026-12-09T00:00:00Z"})
        assert fields[:status] == "unparsed"
        assert fields[:reason] == nil
      end)

    assert log =~ "known dialect with no reason"
  end

  test "a producer's own verdict survives a blank reason" do
    # `not_wrong` is a decision recorded about a row, not a parse failure.
    fields =
      FrictionPointWriter.build_fields(%{"ts" => "2026-12-09T00:00:00Z", "status" => "not_wrong"})

    assert fields[:status] == "not_wrong"
  end

  test "a recognised payload does not warn" do
    log =
      capture_log(fn ->
        FrictionPointWriter.build_fields(%{"reason" => "r"})
      end)

    refute log =~ "neither dialect"
  end

  test "a message writes the ledger table this bot owns" do
    body = Jason.encode!(%{"ts" => "2026-12-09T00:00:00Z", "reason" => "r"})

    assert {:noreply, _} =
             FrictionPointWriter.handle_info(
               {:msg, %{topic: "system.friction_points.log", body: body}},
               state(RecordingRepo)
             )

    assert_received {:insert_all, "friction_points_curated", [fields]}
    assert fields[:reason] == "r"
  end

  test "the classify subject writes the same table" do
    body = Jason.encode!(%{"ts" => "2026-12-09T00:00:00Z", "reason" => "classified"})

    assert {:noreply, _} =
             FrictionPointWriter.handle_info(
               {:msg, %{topic: "system.friction_points.classify", body: body}},
               state(RecordingRepo)
             )

    assert_received {:insert_all, "friction_points_curated", [fields]}
    assert fields[:reason] == "classified"
  end

  test "a store write that raises is logged, not a dead subscriber" do
    # The bridge learned this the hard way (2026-09-04): `insert_all` raises on a
    # connection error, an unrescued raise kills the GenServer and drops the
    # in-flight message. The move must not lose the rescue.
    body = Jason.encode!(%{"ts" => "2026-12-09T00:00:00Z", "reason" => "r"})

    log =
      capture_log(fn ->
        assert {:noreply, _} =
                 FrictionPointWriter.handle_info(
                   {:msg, %{topic: "system.friction_points.log", body: body}},
                   state(RaisingRepo)
                 )
      end)

    assert log =~ "Postgres write failed"
    assert log =~ "pgbouncer tunnel is down"
  end

  test "a broken payload is skipped without a write" do
    log =
      capture_log(fn ->
        assert {:noreply, _} =
                 FrictionPointWriter.handle_info(
                   {:msg, %{topic: "system.friction_points.log", body: "{not json"}},
                   state(RecordingRepo)
                 )
      end)

    refute_received {:insert_all, _, _}
    assert log =~ "Failed to decode"
  end
end
