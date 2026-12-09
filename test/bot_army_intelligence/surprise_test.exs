defmodule BotArmyIntelligence.SurpriseTest do
  use ExUnit.Case, async: true

  @moduletag :core

  alias BotArmyIntelligence.{Gate, Surprise}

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

  defp theory(evidence, id \\ "t1") do
    %{
      "id" => id,
      "statement" => "Cold brew is better than espresso.",
      "evidence" => evidence
    }
  end

  defp row(stance, summary) do
    %{"stance" => stance, "summary" => summary}
  end

  describe "instructions/0 — the question the gate is asked" do
    test "is the gate's single choice question, not a per-caller sentence" do
      # Three call sites with three `noul` sentences is what produced a scale that
      # drifted (a duplicate scored 0.63, 0.93, 0.42 in three batches). The
      # question and its options have one home; the corpus that justifies them is
      # measured in `Gate`'s moduledoc. A change to either must re-measure it.
      assert Surprise.instructions() == Gate.instructions()
      assert Gate.instructions() =~ "already says"
      assert Map.keys(Gate.criteria()) |> Enum.sort() == ["already", "changes"]
    end
  end

  describe "judge/2 — the surprise bar" do
    test "a contradicted theory wakes at 0.7 and above" do
      assert {:wake, 0.85} =
               Surprise.judge(
                 theory([row("refute", "A blind trial found the opposite.")]),
                 pair: @gate_pair,
                 request: gate_answer(0.85)
               )
    end

    test "the writer gate's 0.5 is not enough to wake; it is not enough to mean surprise" do
      assert {:quiet, 0.55} =
               Surprise.judge(
                 theory([row("context", "Another café opened.")]),
                 pair: @gate_pair,
                 request: gate_answer(0.55)
               )
    end

    test "a theory with no evidence has nothing to judge" do
      assert {:quiet, :no_new_evidence} =
               Surprise.judge(theory([]), pair: @gate_pair, request: gate_answer(0.99))
    end

    test "an unreachable gate does not wake — unlike the writer gate, it fails closed" do
      request = fn _body, _timeout -> {:error, :timeout} end

      assert {:gate_unavailable, :timeout} =
               Surprise.judge(
                 theory([row("refute", "Something new.")]),
                 pair: @gate_pair,
                 request: request
               )
    end

    test "the gate reads the theory and the row that just arrived, not the whole tail" do
      parent = self()

      request = fn body, _timeout ->
        send(parent, {:state, body["state"]})

        {:ok,
         %{
           "payload" => %{
             "ok" => true,
             "answers" => %{
               "worth_writing" => %{"probabilities" => %{"already" => 0.1, "changes" => 0.9}}
             }
           }
         }}
      end

      evidence = [
        row("support", "Old supporting row."),
        row("refute", "The new, contradicting row.")
      ]

      assert {:wake, 0.9} = Surprise.judge(theory(evidence), pair: @gate_pair, request: request)

      assert_receive {:state, state}
      assert state =~ "Cold brew is better than espresso."
      assert state =~ "The new, contradicting row."
      refute state =~ "Old supporting row."
    end
  end

  describe "consider/2 — debounce and wake" do
    setup do
      start_supervised!(Surprise)
      :ok
    end

    test "one wake per theory per debounce window" do
      parent = self()
      wake = fn t -> send(parent, {:woke, t["id"]}) end

      opts = [
        theory: theory([row("refute", "A contradiction.")]),
        pair: @gate_pair,
        request: gate_answer(0.9),
        debounce_ms: 60_000,
        wake: wake
      ]

      :ok = Surprise.consider("t1", Keyword.put(opts, :now, 1_000))
      assert_receive {:woke, "t1"}, 1_000

      # Same theory, still inside the window: no second writer call.
      :ok = Surprise.consider("t1", Keyword.put(opts, :now, 30_000))
      refute_receive {:woke, "t1"}, 200

      # Another theory is not debounced by the first one's wake.
      :ok =
        Surprise.consider(
          "t2",
          opts
          |> Keyword.put(:now, 31_000)
          |> Keyword.put(:theory, theory([row("refute", "A contradiction.")], "t2"))
        )

      assert_receive {:woke, "t2"}, 1_000

      # Past the window, the same theory may wake again.
      :ok = Surprise.consider("t1", Keyword.put(opts, :now, 61_001))
      assert_receive {:woke, "t1"}, 1_000
    end

    test "a quiet row leaves the theory's window untouched" do
      parent = self()
      wake = fn t -> send(parent, {:woke, t["id"]}) end

      :ok =
        Surprise.consider("t1",
          theory: theory([row("context", "Mild context.")]),
          pair: @gate_pair,
          request: gate_answer(0.2),
          debounce_ms: 60_000,
          wake: wake,
          now: 1_000
        )

      refute_receive {:woke, _}, 200

      # No wake was recorded, so the very next surprising row may still wake.
      :ok =
        Surprise.consider("t1",
          theory: theory([row("refute", "A real contradiction.")]),
          pair: @gate_pair,
          request: gate_answer(0.9),
          debounce_ms: 60_000,
          wake: wake,
          now: 1_100
        )

      assert_receive {:woke, "t1"}, 1_000
    end

    test "a gate failure does not take the process down" do
      request = fn _body, _timeout -> {:error, :timeout} end

      :ok =
        Surprise.consider("t1",
          theory: theory([row("refute", "A contradiction.")]),
          pair: @gate_pair,
          request: request
        )

      # Still serving: the next consideration gets an answer.
      assert Process.alive?(Process.whereis(Surprise))
    end
  end
end
