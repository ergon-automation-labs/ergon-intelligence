defmodule BotArmyIntelligence.DecisionLedgerTest.FakeKV do
  @moduledoc false

  def create_bucket(_conn, _bucket, _opts), do: {:ok, %{}}

  def put_value(conn, _bucket, key, body, _opts) do
    Agent.update(conn, &Map.put(&1, key, body))
    :ok
  end

  def get_value(conn, _bucket, key), do: Agent.get(conn, &Map.get(&1, key))
  def contents(conn, _bucket, _opts), do: {:ok, Agent.get(conn, & &1)}
end

defmodule BotArmyIntelligence.DecisionLedgerTest.FailingKV do
  @moduledoc false

  def create_bucket(_conn, _bucket, _opts), do: {:error, :down}
  def put_value(_conn, _bucket, _key, _body, _opts), do: {:error, :down}
  def get_value(_conn, _bucket, _key), do: {:error, :down}
  def contents(_conn, _bucket, _opts), do: {:error, :down}
end

defmodule BotArmyIntelligence.DecisionLedgerTest do
  use ExUnit.Case, async: true

  @moduletag :core

  alias BotArmyIntelligence.DecisionLedger
  alias BotArmyIntelligence.DecisionLedgerTest.{FailingKV, FakeKV}

  @now ~U[2026-11-17 16:00:00Z]

  test "a decision is recorded once and read back as open" do
    kv = start_kv()

    assert {:ok, decision} =
             DecisionLedger.record(
               %{
                 "id" => "d1",
                 "statement" => "  take the smaller fix  ",
                 "expected_outcome" => "one bot changes, not five",
                 "first_move" => "  edit one file  "
               },
               opts(kv)
             )

    assert decision["statement"] == "take the smaller fix"
    assert decision["trace_id"] == "d1"
    assert decision["decided_by"] == "unknown"
    assert decision["source"] == "sovereign"
    assert decision["first_move"] == "edit one file"
    assert decision["review_on"] == "2026-11-24"

    assert {:ok, read} = DecisionLedger.get("d1", opts(kv))
    assert read["status"] == "open"
    assert read["outcome_count"] == 0
    assert read["outcomes"] == []
    assert read["is_due"] == false
  end

  test "an outcome is appended beside the decision, never into it" do
    kv = start_kv()
    assert {:ok, _} = record(kv, "d1")

    assert {:ok, outcome} =
             DecisionLedger.observe(
               "d1",
               "held",
               opts(kv,
                 id: "o1",
                 note: "the smaller fix landed",
                 recorded_by: "pi",
                 followed: true,
                 rejection_reason: "not applicable"
               )
             )

    assert outcome["decision_id"] == "d1"
    assert outcome["stance"] == "held"
    assert outcome["followed"] == true
    assert outcome["rejection_reason"] == "not applicable"

    assert {:ok, read} = DecisionLedger.get("d1", opts(kv))
    assert read["statement"] == "take the smaller fix"
    assert read["status"] == "held"
    assert read["outcome_count"] == 1
    assert read["latest_outcome"]["note"] == "the smaller fix landed"
    assert read["latest_outcome"]["recorded_by"] == "pi"

    stored_decision = Agent.get(kv, &Map.get(&1, "decisions.d1")) |> Jason.decode!()
    assert stored_decision["statement"] == "take the smaller fix"
    assert Map.get(stored_decision, "outcomes") == nil
  end

  test "a decision due for review comes before a future one" do
    kv = start_kv()
    assert {:ok, _} = record(kv, "old", decided_at: "2026-11-01T00:00:00Z")
    assert {:ok, _} = record(kv, "new", decided_at: "2026-11-17T00:00:00Z")

    assert {:ok, pending} = DecisionLedger.pending(opts(kv))
    assert Enum.map(pending, & &1["id"]) == ["old", "new"]
    assert hd(pending)["is_due"] == true

    card = DecisionLedger.review_card(opts(kv))
    assert card["available"] == true
    assert card["reason"] == "due"
    assert card["decision"]["id"] == "old"
    assert card["decision"]["days_overdue"] == 9
  end

  test "a decision with no due review answers an explicit none" do
    kv = start_kv()
    assert {:ok, _} = record(kv, "d1", decided_at: "2026-11-17T00:00:00Z")

    card = DecisionLedger.review_card(opts(kv))
    assert card["available"] == true
    assert card["decision"] == nil
    assert card["reason"] == "none_due"
    assert card["next_review_on"] == "2026-11-24"
  end

  test "an inconclusive outcome stays in the review queue until it is settled" do
    kv = start_kv()
    assert {:ok, _} = record(kv, "d1", decided_at: "2026-11-01T00:00:00Z")
    assert {:ok, _} = DecisionLedger.observe("d1", "inconclusive", opts(kv))

    assert {:ok, read} = DecisionLedger.get("d1", opts(kv))
    assert read["status"] == "inconclusive"
    assert read["is_due"] == true

    assert {:ok, pending} = DecisionLedger.pending(opts(kv))
    assert Enum.map(pending, & &1["id"]) == ["d1"]
  end

  test "a non-boolean follow-through flag is refused" do
    kv = start_kv()
    assert {:ok, _} = record(kv, "d1")

    assert {:error, {:invalid, :followed}} =
             DecisionLedger.observe("d1", "held", opts(kv, followed: "yes"))
  end

  test "an unreadable ledger is a named blind spot" do
    card = DecisionLedger.review_card(conn: self(), kv: FailingKV, now: @now)
    assert card["available"] == false
    assert card["reason"] =~ "down"
  end

  test "summary counts open, held, reversed, and due decisions" do
    kv = start_kv()
    assert {:ok, _} = record(kv, "d1", decided_at: "2026-11-01T00:00:00Z")
    assert {:ok, _} = record(kv, "d2")
    assert {:ok, _} = DecisionLedger.observe("d2", "held", opts(kv))

    assert {:ok, summary} = DecisionLedger.summary(opts(kv))
    assert summary["counts"]["decisions"] == 2
    assert summary["counts"]["open"] == 1
    assert summary["counts"]["held"] == 1
    assert summary["counts"]["due"] == 1
    assert summary["next_review_on"] == "2026-11-08"
  end

  test "a missing required field is refused" do
    kv = start_kv()

    assert {:error, {:missing, :expected_outcome}} =
             DecisionLedger.record(%{"statement" => "no expected outcome"}, opts(kv))
  end

  test "a zone-less decision time is refused" do
    kv = start_kv()

    assert {:error, {:invalid_time, :missing_offset}} =
             DecisionLedger.record(
               %{
                 "statement" => "it holds",
                 "expected_outcome" => "no timeout",
                 "decided_at" => "2026-11-17T16:00:00"
               },
               opts(kv)
             )
  end

  test "an unknown stance is refused" do
    kv = start_kv()
    assert {:ok, _} = record(kv, "d1")

    assert {:error, {:invalid, :stance}} =
             DecisionLedger.observe("d1", "maybe", opts(kv))
  end

  defp record(kv, id, extra \\ []) do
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
