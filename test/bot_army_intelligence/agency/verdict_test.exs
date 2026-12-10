defmodule BotArmyIntelligence.Agency.VerdictTest do
  use ExUnit.Case, async: true

  alias BotArmyIntelligence.Agency.Verdict

  describe "from_model_answer/2 keeps a fabricated result out of the verdict" do
    test "the answer that started this: a model describing the deletion instead of judging it" do
      # Measured 2026-12-10 against intelligence_bot 0.1.21: asked to verify
      # `gtd.task.delete` for a real task_id, the model answered what it imagined
      # the action would do. `status: success` is not one of the three decisions.
      fabricated = %{
        "status" => "success",
        "deleted_task_id" => "3a43169d-e070-4081-a929-0ad9f091e435",
        "message" => "Task successfully deleted."
      }

      verdict = Verdict.from_model_answer(fabricated, "gtd.task.delete")

      assert verdict["decision"] == "unclear"
      assert verdict["missing"] == ["decision", "because"]
      assert verdict["because"] == nil
      # The model's own words survive so a wrong verdict can be argued with,
      # rather than summarised away.
      assert verdict["raw"] == fabricated
      assert verdict["action"] == "gtd.task.delete"
    end

    test "results wear many words, and none of them is a decision" do
      for word <- ["success", "done", "completed", "deleted", "ok", "true", "executed"] do
        verdict = Verdict.from_model_answer(%{"decision" => word, "because" => "x"}, "a.delete")
        assert verdict["decision"] == "unclear", "#{inspect(word)} became #{verdict["decision"]}"
      end
    end

    test "a boolean true is not approval either" do
      assert Verdict.from_model_answer(%{"approved" => true, "because" => "x"}, "a")["decision"] ==
               "unclear"
    end

    test "an answer that is not a map at all" do
      verdict = Verdict.from_model_answer("yes, go ahead", "a.delete")
      assert verdict["decision"] == "unclear"
      assert verdict["raw"] == %{"answer" => "yes, go ahead"}
    end

    test "nil, lists and atoms do not raise" do
      assert Verdict.from_model_answer(nil, "a")["decision"] == "unclear"
      assert Verdict.from_model_answer([1, 2], "a")["decision"] == "unclear"
      assert Verdict.from_model_answer(:approve, "a")["decision"] == "unclear"
    end
  end

  describe "a verdict carries its reason" do
    test "approve keeps its sentence" do
      verdict =
        Verdict.from_model_answer(
          %{"decision" => "approve", "because" => "the task is a duplicate and its count moved"},
          "gtd.task.delete"
        )

      assert verdict["decision"] == "approve"
      assert verdict["because"] =~ "duplicate"
      refute Map.has_key?(verdict, "missing")
    end

    test "refuse keeps its sentence" do
      verdict =
        Verdict.from_model_answer(
          %{"verdict" => "reject", "reason" => "an open incident references this task"},
          "gtd.task.delete"
        )

      assert verdict["decision"] == "refuse"
      assert verdict["because"] =~ "incident"
    end

    test "approval with no reason is downgraded, not trusted" do
      # A verdict you cannot argue with is not a check.
      verdict = Verdict.from_model_answer(%{"decision" => "approve"}, "a.delete")
      assert verdict["decision"] == "unclear"
      assert verdict["missing"] == ["because"]
      assert verdict["stated_decision"] == "approve"
    end

    test "a blank or non-string reason counts as no reason" do
      for because <- ["   ", "", nil, 42, %{}] do
        verdict =
          Verdict.from_model_answer(%{"decision" => "refuse", "because" => because}, "a")

        assert verdict["decision"] == "unclear"
      end
    end

    test "an explicit unclear is honest about what is missing" do
      verdict =
        Verdict.from_model_answer(
          %{"decision" => "unclear", "because" => "the payload has no task_id"},
          "gtd.task.delete"
        )

      assert verdict["decision"] == "unclear"
      assert verdict["because"] =~ "task_id"
      # `missing` names the decision only: the reason is present.
      assert verdict["missing"] == ["decision"]
    end
  end

  describe "normalise/1" do
    test "the three decisions and nothing else" do
      assert Verdict.normalise("approve") == "approve"
      assert Verdict.normalise("APPROVED") == "approve"
      assert Verdict.normalise(:verified) == "approve"
      assert Verdict.normalise("refuse") == "refuse"
      assert Verdict.normalise("Rejected") == "refuse"
      assert Verdict.normalise("unclear") == "unclear"
      assert Verdict.normalise("maybe") == "unclear"
      assert Verdict.normalise(nil) == "unclear"
      assert Verdict.normalise(42) == "unclear"
    end
  end

  describe "confidence" do
    test "a 0..1 float is taken as is" do
      assert Verdict.from_model_answer(
               %{"decision" => "approve", "because" => "x", "confidence" => 0.4},
               "a"
             )[
               "confidence"
             ] == 0.4
    end

    test "a percentage is normalised, because models answer in both units" do
      assert Verdict.from_model_answer(
               %{"decision" => "approve", "because" => "x", "confidence" => 82},
               "a"
             )[
               "confidence"
             ] == 0.82

      assert Verdict.from_model_answer(
               %{"decision" => "approve", "because" => "x", "confidence" => "0.6"},
               "a"
             )[
               "confidence"
             ] == 0.6
    end

    test "nonsense confidence is absent, never guessed" do
      for confidence <- ["high", nil, %{}, []] do
        verdict =
          Verdict.from_model_answer(
            %{"decision" => "approve", "because" => "x", "confidence" => confidence},
            "a"
          )

        assert verdict["confidence"] == nil
        assert verdict["decision"] == "approve"
      end
    end
  end

  describe "prompt/2" do
    test "states the schema, the three decisions, and forbids reporting an outcome" do
      prompt =
        Verdict.prompt("gtd.task.delete", %{
          "task_id" => "abc",
          "payload" => %{"task_id" => "abc"}
        })

      assert prompt =~ ~s("decision": "approve" | "refuse" | "unclear")
      assert prompt =~ "Action: gtd.task.delete"
      assert prompt =~ "abc"
      assert prompt =~ "There is no \"success\" decision"
    end

    test "the payload is visible: a gate that cannot see the request cannot judge it" do
      prompt =
        Verdict.prompt("gtd.task.delete", %{
          "context" => %{"task" => %{"title" => "Log incident: Timeout"}}
        })

      assert prompt =~ "Log incident: Timeout"
    end
  end
end
