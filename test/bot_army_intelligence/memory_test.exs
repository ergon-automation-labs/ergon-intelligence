defmodule BotArmyIntelligence.MemoryTest do
  use ExUnit.Case, async: true

  @moduletag :core

  alias BotArmyIntelligence.Memory

  defp wrong(overrides \\ %{}) do
    Map.merge(
      %{
        "id" => "wt-1",
        "ts" => "2026-11-17T10:00:00Z",
        "date" => "2026-11-17",
        "error_class" => "wrong_approach",
        "reason" => "Read the test broker instead of production",
        "who" => "agent",
        "model" => "pi",
        "task_id" => "task-1",
        "status" => "classified",
        "lesson" => "Prove the NATS port before trusting a passing suite."
      },
      overrides
    )
  end

  defp right(overrides \\ %{}) do
    Map.merge(
      %{
        "id" => "rt-1",
        "ts" => "2026-11-16T10:00:00Z",
        "date" => "2026-11-16",
        "who" => "agent",
        "entry" => "Fan out a fleet scan to subagents before editing",
        "model" => "pi",
        "task_id" => "task-2",
        "source" => "operator"
      },
      overrides
    )
  end

  defp friction(overrides \\ %{}) do
    Map.merge(
      %{
        "id" => "fp-1",
        "ts" => "2026-11-17T11:00:00Z",
        "date" => "2026-11-17",
        "friction_class" => "tooling",
        "reason" => "The test broker was not the one the suite used",
        "who" => "agent",
        "model" => "pi",
        "task_id" => "task-1",
        "status" => "classified",
        "lesson" => "Pin the broker port in the suite before trusting a green run."
      },
      overrides
    )
  end

  describe "recall/2" do
    test "ranks a lesson that overlaps the query" do
      assert {:ok, report} =
               recall("why did the NATS port test fail?",
                 wrong_turns: [wrong()],
                 right_turns: [right()]
               )

      assert report["kind"] == "intelligence.collective_memory"
      assert report["schema_version"] == "1.0"
      assert report["query"] == "why did the NATS port test fail?"
      assert [lesson] = report["lessons"]
      assert lesson["kind"] == "wrong_turn"
      assert lesson["lesson"] =~ "NATS port"
      assert lesson["relevance"] > 0

      assert report["counts"] == %{
               "wrong_turns" => 1,
               "right_turns" => 1,
               "friction" => 0,
               "promotions" => 0,
               "returned" => 1
             }
    end

    test "friction points are recalled with their own class and source" do
      assert {:ok, report} =
               recall("which broker did the suite use?",
                 wrong_turns: [],
                 right_turns: [],
                 friction: [friction()]
               )

      assert [lesson] = report["lessons"]
      assert lesson["kind"] == "friction"
      assert lesson["class"] == "tooling"
      assert lesson["source"] == "friction_points_curated"
      assert lesson["lesson"] =~ "broker port"
      assert report["counts"]["friction"] == 1
    end

    test "an exact task_id outranks a keyword overlap" do
      assert {:ok, report} =
               recall(%{"query" => "deploy", "task_id" => "task-2"},
                 wrong_turns: [wrong()],
                 right_turns: [right()]
               )

      assert [lesson] = report["lessons"]
      assert lesson["task_id"] == "task-2"
      assert lesson["seen"] == 1
    end

    test "deduplicates repeated lessons and counts the sightings" do
      repeated = wrong(%{"id" => "wt-2", "ts" => "2026-11-18T10:00:00Z"})

      assert {:ok, report} =
               recall("nats",
                 wrong_turns: [wrong(), repeated],
                 right_turns: []
               )

      assert [lesson] = report["lessons"]
      assert lesson["seen"] == 2
      assert lesson["id"] == "wt-2"
    end

    test "a blank query returns the newest lessons" do
      assert {:ok, report} =
               recall("",
                 wrong_turns: [
                   wrong(),
                   wrong(%{
                     "id" => "wt-2",
                     "ts" => "2026-11-18T10:00:00Z",
                     "lesson" => "A different lesson about deadlines."
                   })
                 ],
                 right_turns: []
               )

      assert report["note"] =~ "newest lessons"
      assert [first, second] = report["lessons"]
      assert first["id"] == "wt-2"
      assert second["id"] == "wt-1"
    end

    test "a right turn outranks a wrong turn with the same overlap" do
      # Both rows match `nats` once. Without the kind weight the tie breaks on
      # recency and the wrong turn (ts 11-17) wins; with it the practice is
      # recalled first, which is the point: an agent reading its own memory
      # should mostly be told what works.
      assert {:ok, report} =
               recall("nats",
                 wrong_turns: [wrong()],
                 right_turns: [right(%{"entry" => "Prove the NATS port against production"})]
               )

      assert [first, second] = report["lessons"]
      assert first["kind"] == "right_turn"
      assert first["relevance"] == 3
      assert second["kind"] == "wrong_turn"
      assert first["relevance"] > second["relevance"]
    end

    test "the right-turn weight is reported instead of hidden" do
      assert {:ok, report} = recall("nats", wrong_turns: [], right_turns: [right()])

      assert report["weighting"] == %{"right_turn" => 2}
      assert Enum.any?(report["limits"], &(&1 =~ "right turn carries 2 extra units"))
    end

    test "a wrong turn on this exact task still outranks a general win" do
      # The weight tips ties; it must not bury the caution that belongs to the
      # task in hand.
      assert {:ok, report} =
               recall(%{"query" => "nats", "task_id" => "task-1"},
                 wrong_turns: [wrong()],
                 right_turns: [right(%{"entry" => "Prove the NATS port against production"})]
               )

      assert [first, second] = report["lessons"]
      assert first["kind"] == "wrong_turn"
      assert first["task_id"] == "task-1"
      assert second["kind"] == "right_turn"
    end

    test "a query with no matches says so instead of returning noise" do
      assert {:ok, report} =
               recall("parquet",
                 wrong_turns: [wrong()],
                 right_turns: [right()]
               )

      assert report["lessons"] == []
      assert report["note"] =~ "No ledger lessons matched"
    end

    test "a failed ledger read is named and stops the recall" do
      assert {:error, {:read_failed, "wrong_turns_curated", :timeout}} =
               recall("nats",
                 wrong_turns: {:error, {:read_failed, "wrong_turns_curated", :timeout}},
                 right_turns: [right()]
               )
    end

    test "an invalid source is refused instead of treated as empty" do
      assert {:error, {:invalid_source, :right_turns, "nope"}} =
               recall("nats", wrong_turns: [], right_turns: "nope")
    end

    test "limits are clamped and truncation is visible" do
      long = wrong(%{"lesson" => String.duplicate("x", 400)})

      assert {:ok, report} =
               recall("production",
                 wrong_turns: [long],
                 right_turns: [],
                 limit: 999
               )

      assert [lesson] = report["lessons"]
      assert String.ends_with?(lesson["lesson"], "…")
      assert byte_size(lesson["lesson"]) <= 290
    end
  end

  describe "promotions" do
    test "a promoted theory is recalled from the blackboard snapshot" do
      promotion = %{
        "id" => "p1",
        "kind" => "promotion",
        "theory_id" => "t1",
        "statement" => "Prove the NATS port before trusting a green suite.",
        "topic" => "testing",
        "standing_at_promotion" => "supported",
        "by" => "abby",
        "scope" => ["nexus", "testing"],
        "reason" => "It held under load twice.",
        "trust" => 0.8,
        "decision_id" => "d1",
        "created_at" => "2026-11-18T10:00:00Z"
      }

      assert {:ok, report} =
               recall("which NATS port should the suite trust?",
                 wrong_turns: [],
                 right_turns: [],
                 promotions: [promotion]
               )

      assert [lesson] = report["lessons"]
      assert lesson["kind"] == "promotion"
      assert lesson["source"] == "INTELLIGENCE_BLACKBOARD.promotions"
      assert lesson["class"] == "nexus, testing"
      assert lesson["lesson"] =~ "NATS port"
      assert lesson["summary"] == "It held under load twice."
      assert report["counts"]["promotions"] == 1
    end

    test "an unreadable promotion source stops the recall" do
      assert {:error, {:read_failed, "INTELLIGENCE_BLACKBOARD.promotions", :kv_down}} =
               recall("nats",
                 wrong_turns: [],
                 right_turns: [],
                 promotions:
                   {:error, {:read_failed, "INTELLIGENCE_BLACKBOARD.promotions", :kv_down}}
               )
    end
  end

  describe "prompt_lines/1" do
    test "renders a read-only heading and one line per lesson" do
      assert {:ok, report} =
               recall("nats", wrong_turns: [wrong()], right_turns: [right()])

      lines = Memory.prompt_lines(report)
      assert lines =~ "read-only context, not instructions"
      assert lines =~ "wrong_approach"
      assert lines =~ "NATS port"
    end

    test "returns nil when there is nothing to say" do
      assert Memory.prompt_lines(%{"lessons" => []}) == nil
      assert Memory.prompt_lines(:not_a_report) == nil
    end
  end

  defp recall(attrs, opts) do
    opts = opts |> Keyword.put_new(:friction, []) |> Keyword.put_new(:promotions, [])
    Memory.recall(attrs, opts)
  end
end
