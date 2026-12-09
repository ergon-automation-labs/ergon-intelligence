defmodule BotArmyIntelligence.CognitiveRedundancyTest do
  use ExUnit.Case, async: true
  @moduletag :core

  alias BotArmyIntelligence.CognitiveRedundancy, as: Council

  describe "plan/2" do
    test "builds three distinct seats and a synthesis seat" do
      assert {:ok, plan} = Council.plan(%{"question" => "Should we ship the canary?"})

      assert plan["schema_version"] == "1.0"
      assert plan["kind"] == "intelligence.cognitive_redundancy"
      assert plan["stakes"] == "high"
      assert Enum.map(plan["seats"], & &1["role"]) == ["strategy", "implementation", "skeptic"]
      assert Enum.map(plan["seats"], & &1["model_type"]) == ["heavy", "medium", "light"]
      assert plan["synthesis"]["role"] == "synthesis"
      assert plan["synthesis"]["model_type"] == "light"
      refute plan["synthesis"]["system"] =~ "execute the change"
    end

    test "requires a non-blank question" do
      assert {:error, {:missing, :question}} = Council.plan(%{"question" => "  "})
      assert {:error, {:missing, :question}} = Council.plan(%{})
    end

    test "rejects an oversize question and context" do
      assert {:error, {:too_large, :question, 8_192}} =
               Council.plan(%{"question" => String.duplicate("x", 8_193)})

      assert {:error, {:too_large, :context, 16_384}} =
               Council.plan(%{"question" => "q", "context" => String.duplicate("x", 16_385)})
    end

    test "accepts a map context and encodes it as JSON" do
      assert {:ok, plan} =
               Council.plan(%{"question" => "q", "context" => %{"repo" => "bridge"}})

      assert plan["context"] == ~s({"repo":"bridge"})
    end

    test "names the lane and budget each seat earns" do
      assert {:ok, plan} = Council.plan(%{"question" => "q"})

      strategy = Enum.find(plan["seats"], &(&1["role"] == "strategy"))
      implementation = Enum.find(plan["seats"], &(&1["role"] == "implementation"))

      assert strategy["lane"] == "cloud"
      assert strategy["timeout_ms"] == 45_000
      assert implementation["lane"] == "unknown"
      assert implementation["timeout_ms"] == 130_000
    end

    test "a local uncensored seat gets the long lane budget" do
      seats = [
        %{
          "role" => "deep",
          "model_type" => "uncensored",
          "brief" => "Look at the uncomfortable part."
        }
      ]

      assert {:ok, plan} = Council.plan(%{"question" => "q"}, seats: seats)
      assert [seat] = plan["seats"]
      assert seat["lane"] == "local"
      assert seat["timeout_ms"] == 300_000
    end

    test "rejects an empty or oversized panel" do
      assert {:error, {:invalid, :seats}} = Council.plan(%{"question" => "q"}, seats: [])
      assert {:error, {:invalid_seat, %{}}} = Council.plan(%{"question" => "q"}, seats: [%{}])

      too_many = for i <- 1..6, do: %{"role" => "r#{i}", "model_type" => "light", "brief" => "b"}

      assert {:error, {:too_many, :seats, 5}} =
               Council.plan(%{"question" => "q"}, seats: too_many)
    end
  end

  describe "run/2" do
    test "asks every seat, then synthesizes, and keeps every answer" do
      parent = self()

      ask = fn seat, prompt ->
        send(parent, {:asked, seat["role"], prompt["system"]})

        case seat["role"] do
          "synthesis" -> {:ok, "agreement: ship the canary; blind spot: rollback time"}
          role -> {:ok, "#{role} answer"}
        end
      end

      assert {:ok, report} =
               Council.run(%{"question" => "Ship the canary?", "task_id" => "t-1"}, ask: ask)

      roles =
        for {:asked, role, _system} <- collect_messages(), do: role

      assert "strategy" in roles
      assert "implementation" in roles
      assert "skeptic" in roles
      assert "synthesis" in roles

      assert report["counts"] == %{"seats" => 3, "answered" => 3, "failed" => 0}
      assert report["task_id"] == "t-1"
      assert report["synthesis"]["status"] == "ok"
      assert report["synthesis"]["content"] =~ "blind spot"
      assert Enum.all?(report["responses"], &(&1["status"] == "ok"))
      assert report["blind_spots"] == []
      assert report["act_rule"]["verdict"] == "act"
      assert report["act_rule"]["requires_agency"] == true
      assert report["limits"] |> Enum.any?(&(&1 =~ "advisory"))
    end

    test "names a failed seat instead of dropping it" do
      ask = fn seat, _prompt ->
        if seat["role"] == "implementation",
          do: {:error, :model_unavailable},
          else: {:ok, "#{seat["role"]} answer"}
      end

      assert {:ok, report} = Council.run(%{"question" => "q"}, ask: ask)

      implementation = Enum.find(report["responses"], &(&1["role"] == "implementation"))
      assert implementation["status"] == "failed"
      assert implementation["reason"] =~ "model_unavailable"
      assert report["counts"]["failed"] == 1
      assert report["blind_spots"] == ["Seat implementation did not answer: :model_unavailable"]
    end

    test "a crashed seat is reported, not raised" do
      ask = fn seat, _prompt ->
        if seat["role"] == "strategy", do: raise("boom"), else: {:ok, "answer"}
      end

      assert {:ok, report} = Council.run(%{"question" => "q"}, ask: ask)

      strategy = Enum.find(report["responses"], &(&1["role"] == "strategy"))
      assert strategy["status"] == "failed"
      assert strategy["reason"] =~ "boom"
    end

    test "refuses when every seat fails" do
      ask = fn _seat, _prompt -> {:error, :down} end

      assert {:error, {:council_failed, responses}} =
               Council.run(%{"question" => "q"}, ask: ask)

      assert length(responses) == 3
      assert Enum.all?(responses, &(&1["status"] == "failed"))
    end

    test "still returns the panel when synthesis fails" do
      ask = fn seat, _prompt ->
        if seat["role"] == "synthesis",
          do: {:error, :synthesis_timeout},
          else: {:ok, "answer"}
      end

      assert {:ok, report} = Council.run(%{"question" => "q"}, ask: ask)

      assert report["synthesis"]["status"] == "failed"
      assert report["blind_spots"] == ["Synthesis failed: :synthesis_timeout"]
      assert report["act_rule"]["verdict"] == "review"
    end

    test "keeps the lane and model each seat actually used" do
      ask = fn seat, _prompt ->
        case seat["role"] do
          "synthesis" ->
            {:ok,
             %{
               "content" => "synthesis",
               "execution" => "cloud",
               "model_used" => "claude-sonnet-4-5",
               "provider" => "anthropic"
             }}

          _role ->
            {:ok,
             %{
               "content" => "answer",
               "execution" => "local",
               "model_used" => "qwen3.5-uncensored:27B",
               "provider" => "ollama"
             }}
        end
      end

      assert {:ok, report} = Council.run(%{"question" => "q"}, ask: ask)

      assert Enum.all?(report["responses"], &(&1["lane"] == "local"))
      assert Enum.all?(report["responses"], &(&1["model_used"] == "qwen3.5-uncensored:27B"))
      assert report["synthesis"]["lane"] == "cloud"
      assert report["synthesis"]["model_used"] == "claude-sonnet-4-5"
    end

    test "rejects a bad ask function" do
      assert {:error, {:invalid, :ask}} = Council.run(%{"question" => "q"}, ask: :not_a_function)
    end
  end

  defp collect_messages(acc \\ []) do
    receive do
      {:asked, _role, _system} = message -> collect_messages([message | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
