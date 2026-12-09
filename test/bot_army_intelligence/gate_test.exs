defmodule BotArmyIntelligence.GateTest do
  use ExUnit.Case, async: false

  @moduletag :core

  alias BotArmyIntelligence.Gate

  @pair %{gate: "local", threshold: 0.5, partner: "test-writer"}

  # `changes` is the probability the threshold reads; `already` is the other half
  # of the same choice. The recorded live corpus is replayed below as fixed answers.
  defp answering(changes) do
    fn body, _timeout ->
      send(self(), {:gate_body, body})

      {:ok,
       %{
         "payload" => %{
           "ok" => true,
           "answers" => %{
             "worth_writing" => %{
               "probabilities" => %{"already" => 1.0 - changes, "changes" => changes}
             }
           }
         }
       }}
    end
  end

  describe "pair/1" do
    test "reads gate, threshold, and chat partner from one JSON object" do
      raw = ~s({"gate":"local","gate_threshold":0.7,"chat_partner":"gemma4:31b-cloud"})

      assert {:ok, %{gate: "local", threshold: 0.7, partner: "gemma4:31b-cloud"}} =
               Gate.pair(raw)
    end

    test "an empty gate is writer-only, not an error" do
      assert {:ok, %{gate: nil, threshold: 0.5, partner: "writer"}} =
               Gate.pair(~s({"gate":"","chat_partner":"writer"}))
    end

    test "a gate that is not an llm:clef where is refused by name" do
      assert {:error, {:invalid_pair, message}} =
               Gate.pair(~s({"gate":"clef:27b-cloud","chat_partner":"writer"}))

      assert message =~ "local, large, cloud"
      assert message =~ "clef:27b-cloud"
    end

    test "a threshold outside 0..1 is refused" do
      assert {:error, {:invalid_pair, message}} =
               Gate.pair(~s({"gate":"local","gate_threshold":1.5,"chat_partner":"writer"}))

      assert message =~ "gate_threshold"
    end

    test "a JSON array is refused, not read as a pair" do
      assert {:error, {:invalid_pair, message}} =
               Gate.pair(~s(["gate","local"]))

      assert message =~ "JSON object"
    end

    test "invalid JSON is a named refusal" do
      assert {:error, {:invalid_pair, message}} = Gate.pair("{not json")
      assert message =~ "unexpected byte"
    end

    test "a pair with no chat partner is refused: the writer must be named" do
      previous = System.get_env("DECISION_MODEL")
      System.delete_env("DECISION_MODEL")
      on_exit(fn -> restore("DECISION_MODEL", previous) end)

      assert {:error, {:invalid_pair, message}} = Gate.pair(~s({"gate":"local"}))
      assert message =~ "chat_partner"
    end

    test "unset config is :unpaired, and DECISION_MODEL still names a writer-only pair" do
      previous_pair = System.get_env("DECISION_PAIR")
      previous_model = System.get_env("DECISION_MODEL")
      System.delete_env("DECISION_PAIR")

      on_exit(fn ->
        restore("DECISION_PAIR", previous_pair)
        restore("DECISION_MODEL", previous_model)
      end)

      System.delete_env("DECISION_MODEL")
      assert {:error, :unpaired} = Gate.pair()
      assert Gate.partner_model() == nil

      System.put_env("DECISION_MODEL", "legacy-writer")
      assert {:ok, %{gate: nil, partner: "legacy-writer"}} = Gate.pair()
      assert Gate.partner_model() == "legacy-writer"
    end
  end

  describe "worth_writing?/2" do
    test "a probability at or above the threshold writes" do
      assert {:go, 0.5} =
               Gate.worth_writing?("state", pair: @pair, request: answering(0.5))

      assert {:go, 0.9} = Gate.worth_writing?("state", pair: @pair, request: answering(0.9))
    end

    test "below the threshold skips writing" do
      assert {:skip, 0.49} = Gate.worth_writing?("state", pair: @pair, request: answering(0.49))
    end

    test "it asks one choice, with both options defined in the request" do
      assert {:go, _} = Gate.worth_writing?("the facts", pair: @pair, request: answering(0.8))

      assert_received {:gate_body, body}
      assert body["state"] == "the facts"
      assert body["where"] == "local"
      assert body["questions"]["worth_writing"]["type"] == "choice"
      assert body["questions"]["worth_writing"]["instructions"] == Gate.instructions()

      assert body["questions"]["worth_writing"]["criteria"] == %{
               "already" => Gate.criteria()["already"],
               "changes" => Gate.criteria()["changes"]
             }
    end

    # The corpus behind the choice, recorded on the live gate (clef-flash, air,
    # 2026-11-27/28) and reproduced identically in two batches a minute apart.
    # The answers are pinned here so the *decision* is testable without a model;
    # the numbers are Gate's moduledoc table. Re-measure before changing either.
    for {label, already, changes, verdict} <- [
          {"blatant contradiction", 0.022, 0.978, :go},
          {"verbatim duplicate", 0.978, 0.022, :skip},
          {"paraphrase duplicate", 0.972, 0.028, :skip},
          {"real refutation (board row)", 0.024, 0.976, :go},
          {"illustration, not a change", 0.808, 0.192, :skip}
        ] do
      test "the recorded corpus decides #{label} as #{verdict}" do
        recorded = fn _body, _timeout ->
          {:ok,
           %{
             "payload" => %{
               "ok" => true,
               "answers" => %{
                 "worth_writing" => %{
                   "probabilities" => %{
                     "already" => unquote(already),
                     "changes" => unquote(changes)
                   }
                 }
               }
             }
           }}
        end

        assert {unquote(verdict), unquote(changes)} =
                 Gate.worth_writing?("state", pair: @pair, request: recorded)
      end
    end

    test "an answer with only one option is unavailable, not a verdict" do
      # A one-sided answer is not a comparison; reading it as one is how a missing
      # option becomes a silent "go" (or "skip") on a scale nobody measured.
      half = fn _body, _timeout ->
        {:ok,
         %{
           "payload" => %{
             "ok" => true,
             "answers" => %{"worth_writing" => %{"probabilities" => %{"changes" => 0.9}}}
           }
         }}
      end

      assert {:gate_unavailable, {:unexpected_gate_answer, {:incomplete_choice, _}}} =
               Gate.worth_writing?("s", pair: @pair, request: half)
    end

    test "a refused gate is unavailable, never a block" do
      refused = fn _body, _timeout ->
        {:ok, %{"payload" => %{"ok" => false, "error" => "model_not_configured"}}}
      end

      assert {:gate_unavailable, {:gate_refused, "model_not_configured"}} =
               Gate.worth_writing?("s", pair: @pair, request: refused)
    end

    test "an answer with no probabilities is unavailable, not a silent skip" do
      odd = fn _body, _timeout -> {:ok, %{"payload" => %{"ok" => true, "answers" => %{}}}} end

      assert {:gate_unavailable, {:unexpected_gate_answer, _}} =
               Gate.worth_writing?("s", pair: @pair, request: odd)
    end

    test "a transport failure is unavailable" do
      assert {:gate_unavailable, :timeout} =
               Gate.worth_writing?("s",
                 pair: @pair,
                 request: fn _body, _timeout -> {:error, :timeout} end
               )
    end

    test "no gate configured is unavailable, so the writer runs as it did before the pair" do
      pair = %{gate: nil, threshold: 0.5, partner: "writer"}

      assert {:gate_unavailable, :no_gate_configured} =
               Gate.worth_writing?("s", pair: pair, request: answering(0.0))
    end

    test "an unpaired config is unavailable, not an exception" do
      previous_pair = System.get_env("DECISION_PAIR")
      previous_model = System.get_env("DECISION_MODEL")
      System.delete_env("DECISION_PAIR")
      System.delete_env("DECISION_MODEL")

      on_exit(fn ->
        restore("DECISION_PAIR", previous_pair)
        restore("DECISION_MODEL", previous_model)
      end)

      assert {:gate_unavailable, :unpaired} = Gate.worth_writing?("s")
    end
  end

  describe "verify/1" do
    test "proves the configured gate with one cheap question" do
      previous = System.get_env("DECISION_PAIR")

      System.put_env(
        "DECISION_PAIR",
        ~s({"gate":"local","chat_partner":"test-writer"})
      )

      on_exit(fn -> restore("DECISION_PAIR", previous) end)

      assert :ok = Gate.verify(request: answering(0.9))
      assert_received {:gate_body, body}
      assert body["where"] == "local"
    end

    test "a gate the llm bot does not hold is a named, non-fatal error" do
      previous = System.get_env("DECISION_PAIR")

      System.put_env(
        "DECISION_PAIR",
        ~s({"gate":"cloud","chat_partner":"test-writer"})
      )

      on_exit(fn -> restore("DECISION_PAIR", previous) end)

      refusing = fn _body, _timeout ->
        {:ok, %{"payload" => %{"ok" => false, "error" => "model_not_configured"}}}
      end

      assert {:error, {:gate_refused, "model_not_configured"}} =
               Gate.verify(request: refusing)
    end
  end

  defp restore(name, nil), do: System.delete_env(name)
  defp restore(name, value), do: System.put_env(name, value)
end
