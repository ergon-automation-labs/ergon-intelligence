defmodule BotArmyIntelligence.AnalystTest do
  use ExUnit.Case, async: true

  @moduletag :core

  alias BotArmyIntelligence.Analyst

  defmodule NoSignalDecision do
    def query_with_provenance(_prompt) do
      Process.put(:decision_calls, Process.get(:decision_calls, 0) + 1)
      {:ok, %{"insight" => "NO_SIGNAL"}, %{}}
    end
  end

  defmodule DegradedDecision do
    def query_with_provenance(_prompt) do
      Process.put(:decision_calls, Process.get(:decision_calls, 0) + 1)
      {:error, {:degraded_provider, "{:queue_full, :anthropic}"}}
    end
  end

  @gate_pair %{gate: "local", threshold: 0.5, partner: "test-writer"}

  defp gate_answer(probability) do
    fn _body, _timeout ->
      {:ok,
       %{
         "payload" => %{
           "ok" => true,
           "answers" => %{
             "worth_writing" => %{
               "probabilities" => %{"already" => 1.0 - probability, "changes" => probability}
             }
           }
         }
       }}
    end
  end

  setup do
    Process.delete(:decision_calls)
    :ok
  end

  test "an insight id is stable for a parent at a given evidence count" do
    assert Analyst.insight_id("rss_culinary_stream", 4) ==
             Analyst.insight_id("rss_culinary_stream", 4)
  end

  test "new evidence on the parent yields a new insight id, old ones are kept" do
    refute Analyst.insight_id("rss_culinary_stream", 4) ==
             Analyst.insight_id("rss_culinary_stream", 5)

    refute Analyst.insight_id("rss_culinary_stream", 4) ==
             Analyst.insight_id("rss_gaming_stream", 4)
  end

  test "the synthesis prompt cannot grow with the board" do
    evidence =
      for i <- 1..600 do
        %{
          "stance" => "support",
          "summary" => "row #{i} " <> String.duplicate("x", 2_000),
          "source" => "rss"
        }
      end

    theory = %{"id" => "rss_ai_stream", "statement" => "A claim", "evidence" => evidence}

    prompt = Analyst.synthesis_prompt(theory)

    # 600 unbounded rows are ~1.2 MB of evidence; the prompt must stay small.
    assert byte_size(prompt) < 30_000
    assert prompt =~ "showing the 40 most recent of 600 rows"
    assert prompt =~ "row 600"
    refute prompt =~ "row 1 "
  end

  test "a short evidence list is stated as a complete list, not as a window" do
    theory = %{
      "id" => "rss_culinary_stream",
      "statement" => "A claim",
      "evidence" => [%{"stance" => "support", "summary" => "one", "source" => "rss"}]
    }

    prompt = Analyst.synthesis_prompt(theory)

    assert prompt =~ "Evidence:"
    refute prompt =~ "showing the"
  end

  test "the gate sees the statement and the evidence tail, not the instructions" do
    theory = %{
      "id" => "rss_ai_stream",
      "statement" => "A claim",
      "evidence" => [
        %{"stance" => "support", "summary" => "a fact", "source" => "rss"},
        %{"stance" => "contradict", "summary" => "another", "source" => "rss"}
      ]
    }

    state = Analyst.gate_state(theory)

    assert state =~ "Theory: A claim"
    assert state =~ "[support] a fact"
    assert state =~ "[contradict] another"
    refute state =~ "Format your response"
    refute state =~ "Strategic Insight"
  end

  test "the gate's tail is smaller than the writer's, so the gate can answer" do
    long = String.duplicate("x", 1_000)

    theory = %{
      "id" => "rss_ai_stream",
      "statement" => "A claim",
      "evidence" =>
        Enum.map(1..40, fn i ->
          %{"stance" => "support", "summary" => "row#{i} #{long}", "source" => "rss"}
        end)
    }

    state = Analyst.gate_state(theory)

    # 40 rows in, 12 shown (measured budget: see @gate_evidence_rows).
    assert state =~ "row40"
    assert state =~ "row29"
    refute state =~ "row28 "
    refute state =~ "row1 "

    # A row is cut to the gate's own width, not the writer's 400.
    assert String.length(state) < 4_000
  end

  test "a gate skip keeps the writer out of the pass" do
    theory = theory()

    assert {:error, :gate_skip} =
             Analyst.synthesize_insight(theory,
               pair: @gate_pair,
               request: gate_answer(0.1),
               decision: NoSignalDecision
             )

    assert Process.get(:decision_calls) == nil
  end

  test "a gate go asks the writer" do
    assert {:error, :no_signal} =
             Analyst.synthesize_insight(theory(),
               pair: @gate_pair,
               request: gate_answer(0.9),
               decision: NoSignalDecision
             )

    assert Process.get(:decision_calls) == 1
  end

  test "no gate fails open: analysis still runs" do
    assert {:error, :no_signal} =
             Analyst.synthesize_insight(theory(),
               pair: %{gate: nil, threshold: 0.5, partner: "writer"},
               decision: NoSignalDecision
             )

    assert Process.get(:decision_calls) == 1
  end

  # 2026-12-10 02:22: every candidate in a pass hit the degraded fallback and the pass logged
  # "Generated 0 insights" — the line a quiet board produces. An outage is its own answer.
  test "a degraded reply is an outage, not a no-signal" do
    assert {:error, :degraded} =
             Analyst.synthesize_insight(theory(),
               pair: %{gate: nil, threshold: 0.5, partner: "writer"},
               decision: DegradedDecision
             )
  end

  test "the pass stops at the first degraded answer instead of asking every candidate" do
    theories =
      for i <- 1..3,
          do:
            Map.merge(theory(), %{"id" => "theory-#{i}", "evidence_counts" => %{"support" => 4}})

    assert {:error, :degraded_providers} =
             Analyst.analyze_blackboard(
               list: fn -> {:ok, theories} end,
               pair: %{gate: nil, threshold: 0.5, partner: "writer"},
               decision: DegradedDecision
             )

    # Three candidates, one call: the lane is down for all of them.
    assert Process.get(:decision_calls) == 1
  end

  defp theory do
    %{
      "id" => "rss_ai_stream",
      "statement" => "A claim",
      "evidence" => [%{"stance" => "support", "summary" => "a fact", "source" => "rss"}]
    }
  end
end
