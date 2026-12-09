defmodule BotArmyIntelligence.DecisionAuditTest.FakeKV do
  @moduledoc false

  def create_bucket(_conn, _bucket, _opts), do: {:ok, %{}}

  def put_value(conn, _bucket, key, body, _opts) do
    Agent.update(conn, &Map.put(&1, key, body))
    :ok
  end

  def get_value(conn, _bucket, key), do: Agent.get(conn, &Map.get(&1, key))
  def contents(conn, _bucket, _opts), do: {:ok, Agent.get(conn, & &1)}
end

defmodule BotArmyIntelligence.DecisionAuditTest.FailingKV do
  @moduledoc false

  def create_bucket(_conn, _bucket, _opts), do: {:error, :down}
  def put_value(_conn, _bucket, _key, _body, _opts), do: {:error, :down}
  def get_value(_conn, _bucket, _key), do: {:error, :down}
  def contents(_conn, _bucket, _opts), do: {:error, :down}
end

defmodule BotArmyIntelligence.DecisionAuditTest do
  use ExUnit.Case, async: true

  @moduletag :core

  alias BotArmyIntelligence.{DecisionAudit, DecisionLedger}
  alias BotArmyIntelligence.DecisionAuditTest.{FailingKV, FakeKV}

  @now ~U[2026-11-17 16:00:00Z]

  test "an empty ledger is an explicit empty, not a quiet zero" do
    kv = start_kv()

    assert {:ok, report} = DecisionAudit.report(opts(kv))

    assert report["available"] == true
    assert report["counts"]["decisions"] == 0
    assert report["closure_rate"] == nil
    assert report["median_close_hours"] == nil
    assert report["first_move"]["follow_through_rate"] == nil
    assert report["headline"] == "0 decisions recorded; none has an outcome yet."
    assert length(report["lines"]) == 4
    assert report["note"] =~ "No decisions have been recorded yet"
  end

  test "closure, time-to-close, follow-through, and rejection reasons are counted" do
    kv = start_kv()

    assert {:ok, _} =
             record(kv, "d1",
               decided_at: "2026-11-01T00:00:00Z",
               first_move: "ship one file"
             )

    assert {:ok, _} =
             DecisionLedger.observe(
               "d1",
               "held",
               opts(kv, observed_at: "2026-11-02T06:00:00Z", followed: true)
             )

    assert {:ok, _} =
             record(kv, "d2",
               decided_at: "2026-11-03T00:00:00Z",
               first_move: "write the note"
             )

    assert {:ok, _} =
             DecisionLedger.observe(
               "d2",
               "reversed",
               opts(kv,
                 observed_at: "2026-11-05T00:00:00Z",
                 followed: false,
                 rejection_reason: "too vague"
               )
             )

    assert {:ok, _} = record(kv, "d3", decided_at: "2026-11-10T00:00:00Z")

    assert {:ok, report} = DecisionAudit.report(opts(kv))

    assert report["counts"] == %{
             "decisions" => 3,
             "open" => 1,
             "held" => 1,
             "reversed" => 1,
             "inconclusive" => 0,
             "due" => 1
           }

    assert report["closure_rate"] == 0.667
    assert report["median_close_hours"] == 39.0
    assert report["first_move"]["tracked"] == 2
    assert report["first_move"]["followed"] == 1
    assert report["first_move"]["not_followed"] == 1
    assert report["first_move"]["unreported"] == 0
    assert report["first_move"]["follow_through_rate"] == 0.5
    assert report["rejection_reasons"] == [%{"reason" => "too vague", "count" => 1}]
    assert report["headline"] =~ "2 of 3 decisions closed"
    assert report["headline"] =~ "median 39.0 h"
    assert report["headline"] =~ "first move followed 1 of 2"
    assert Enum.any?(report["lines"], &(&1 =~ "Most common rejection: “too vague” (1)."))
  end

  test "an open decision older than the stale window is named" do
    kv = start_kv()
    assert {:ok, _} = record(kv, "old", decided_at: "2026-10-01T00:00:00Z")

    assert {:ok, report} = DecisionAudit.report(opts(kv))
    assert report["stale_open"] == 1
  end

  test "an unreadable ledger is a named blind spot" do
    assert {:ok, report} = DecisionAudit.report(conn: self(), kv: FailingKV, now: @now)

    assert report["available"] == false
    assert report["headline"] == "The decision ledger could not be read."
    assert report["lines"] == []
    assert report["reason"] =~ "down"
    assert report["note"] =~ "blind spot"
  end

  defp record(kv, id, extra) do
    DecisionLedger.record(
      Map.merge(
        %{
          "id" => id,
          "statement" => "take the smaller fix",
          "expected_outcome" => "one bot changes, not five"
        },
        Map.new(extra)
      ),
      opts(kv)
    )
  end

  defp opts(kv, extra \\ []) do
    Keyword.merge([conn: kv, kv: FakeKV, now: @now], extra)
  end

  defp start_kv, do: start_supervised!({Agent, fn -> %{} end})
end
