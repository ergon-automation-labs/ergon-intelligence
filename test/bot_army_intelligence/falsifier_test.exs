defmodule BotArmyIntelligence.FalsifierTest do
  use ExUnit.Case, async: true

  @moduletag :core

  alias BotArmyIntelligence.Falsifier

  @now ~U[2026-11-28 12:00:00Z]

  defmodule FakeBoard do
    def get_theory(id, _opts) do
      case Process.get({:theory, id}) do
        nil -> {:error, :theory_not_found}
        theory -> {:ok, theory}
      end
    end

    def list_theories(_opts), do: {:ok, Process.get(:theories, [])}

    def post_evidence(theory_id, body, _opts) do
      send(Process.get(:test_pid), {:posted, theory_id, body})
      {:ok, body}
    end
  end

  defmodule FakeDecision do
    def query_with_provenance(prompt, opts) do
      send(Process.get(:test_pid), {:asked, prompt, opts})

      {:ok, Process.get(:answer), %{"model_used" => "qwen3:4b", "provider" => "ollama"}}
    end
  end

  defp ev(n, extra \\ %{}) do
    Map.merge(
      %{
        "id" => "e#{n}",
        "stance" => "support",
        "summary" => "finding #{n}",
        "observed_at" => "2026-11-01T00:00:#{String.pad_leading("#{n}", 2, "0")}Z"
      },
      extra
    )
  end

  defp theory(id, evidence, extra \\ %{}) do
    Map.merge(
      %{
        "id" => id,
        "statement" => "claim #{id}",
        "category" => "ai",
        "created_at" => "2026-11-10T00:00:00Z",
        "metadata" => %{},
        "evidence" => evidence
      },
      extra
    )
  end

  defp put_theory(t), do: Process.put({:theory, t["id"]}, t)

  defp opts(extra \\ []) do
    Keyword.merge([decision: FakeDecision, blackboard: FakeBoard, now: @now, apply: true], extra)
  end

  setup do
    Process.put(:test_pid, self())
    :ok
  end

  describe "window" do
    test "is the theory's own newest 25, oldest first" do
      t = theory("t", Enum.map(1..40, &ev/1))
      rows = Falsifier.window(t, nil)

      assert length(rows) == 25
      assert hd(rows)["id"] == "e16"
      assert List.last(rows)["id"] == "e40"
    end

    test "an insight reads its parent's rows, not its own provenance row" do
      parent = theory("p", Enum.map(1..3, &ev/1))
      insight = theory("insight-p-3", [ev(99)], %{"metadata" => %{"parent_theory_id" => "p"}})

      assert Enum.map(Falsifier.window(insight, parent), & &1["id"]) == ["e1", "e2", "e3"]
    end

    test "each row in the prompt is bounded to 300 chars" do
      t = theory("t", [ev(1, %{"summary" => String.duplicate("x", 5_000)})])
      prompt = Falsifier.build_prompt(t)

      line = prompt |> String.split("\n") |> Enum.find(&String.starts_with?(&1, "[1] "))
      assert String.length(line) < 400
      assert line =~ "…"
    end

    test "the prompt numbers rows and states the verdict contract" do
      prompt = Falsifier.build_prompt(theory("t", [ev(1), ev(2)]))

      assert prompt =~ "[1] [support] finding 1"
      assert prompt =~ "[2] [support] finding 2"
      assert prompt =~ "refute"
      assert prompt =~ "one JSON object"
    end
  end

  describe "parse/2" do
    test "refuses an empty answer" do
      assert {:error, "empty answer"} = Falsifier.parse("   ", 3)
      assert {:error, "empty answer"} = Falsifier.parse("", 3)
    end

    test "refuses non-JSON" do
      assert {:error, "not JSON" <> _} = Falsifier.parse("I think it is fine", 3)
    end

    test "refuses an unknown verdict" do
      assert {:error, "verdict is not one of" <> _} =
               Falsifier.parse(~s({"verdict":"maybe"}), 3)

      assert {:error, "verdict is not one of" <> _} = Falsifier.parse(%{"row" => 1}, 3)
    end

    test "refuses refute and support without a reason" do
      assert {:error, "a refute with no reason" <> _} =
               Falsifier.parse(~s({"verdict":"refute","row":1}), 3)

      assert {:error, "a support with no reason" <> _} =
               Falsifier.parse(~s({"verdict":"support","row":1,"reason":"  "}), 3)
    end

    test "refuses a row that is missing, not an integer, or out of range" do
      assert {:error, "a refute must name the row" <> _} =
               Falsifier.parse(~s({"verdict":"refute","reason":"r"}), 3)

      assert {:error, "a refute must name the row" <> _} =
               Falsifier.parse(~s({"verdict":"refute","reason":"r","row":"2"}), 3)

      assert {:error, "a refute must name the row" <> _} =
               Falsifier.parse(~s({"verdict":"refute","reason":"r","row":1.5}), 3)

      assert {:error, "row 0 is not one of the 3" <> _} =
               Falsifier.parse(~s({"verdict":"refute","reason":"r","row":0}), 3)

      assert {:error, "row 4 is not one of the 3" <> _} =
               Falsifier.parse(~s({"verdict":"support","reason":"r","row":4}), 3)
    end

    test "refuses a bad confidence" do
      assert {:error, "confidence out of range" <> _} =
               Falsifier.parse(~s({"verdict":"nothing","confidence":1.5}), 3)

      assert {:error, "confidence is not a number" <> _} =
               Falsifier.parse(~s({"verdict":"nothing","confidence":"high"}), 3)
    end

    test "accepts refute, support and nothing" do
      assert {:ok, %{"verdict" => "refute", "row" => 2, "reason" => "r", "confidence" => 0.8}} =
               Falsifier.parse(~s({"verdict":"refute","row":2,"reason":"r","confidence":0.8}), 3)

      assert {:ok, %{"verdict" => "support", "row" => 3}} =
               Falsifier.parse(~s({"verdict":"Support","row":3,"reason":"r"}), 3)

      assert {:ok, %{"verdict" => "nothing", "row" => nil}} =
               Falsifier.parse(~s({"verdict":"nothing","row":2}), 3)
    end

    test "tolerates fences and prose around the object" do
      assert {:ok, %{"verdict" => "nothing"}} =
               Falsifier.parse(~s(```json\n{"verdict":"nothing"}\n```), 3)

      assert {:ok, %{"verdict" => "nothing"}} =
               Falsifier.parse(~s(Sure! {"verdict":"nothing"} Hope that helps.), 3)
    end
  end

  describe "falsify/2" do
    test "a refute posts evidence with the ported body shape and the class-only request" do
      put_theory(theory("t", Enum.map(1..4, &ev/1)))

      Process.put(:answer, %{
        "verdict" => "refute",
        "row" => 2,
        "reason" => "row 2 differs",
        "confidence" => 0.7
      })

      assert {:ok, %{model_used: "qwen3:4b", theory_id: "t"}} = Falsifier.falsify("t", opts())

      assert_received {:asked, _prompt, request}
      assert request == [model_type: "light", provider: "ollama"]

      assert_received {:posted, "t", body}
      assert body["id"] == "falsify-t-4"
      assert body["stance"] == "refute"
      assert body["summary"] == "row 2 differs"
      assert body["source"] == "claude_bridge Falsifier"
      assert body["observed_by"] == "Sovereign Falsifier"
      assert body["observed_at"] == "2026-11-28T12:00:00Z"

      assert body["metadata"] == %{
               "kind" => "falsification",
               "verdict" => "refute",
               "model_used" => "qwen3:4b",
               "provider" => "ollama",
               "model_type" => "light",
               "confidence" => 0.7,
               "evidence_count" => 4,
               "read_theory_id" => "t",
               "cited_evidence_id" => "e2",
               "read_count" => 4,
               "evidence_window" => 4
             }
    end

    test "an insight is judged against its parent's rows" do
      put_theory(theory("p", Enum.map(1..30, &ev/1)))

      put_theory(theory("insight-p-30", [ev(99)], %{"metadata" => %{"parent_theory_id" => "p"}}))

      Process.put(:answer, %{"verdict" => "support", "row" => 25, "reason" => "corroborated"})

      assert {:ok, _} = Falsifier.falsify("insight-p-30", opts())

      assert_received {:asked, prompt, _}
      assert prompt =~ "a reading of the board `p`, drawn from 30 findings"

      assert_received {:posted, "insight-p-30", body}
      assert body["id"] == "falsify-insight-p-30-1"
      assert body["stance"] == "support"
      assert body["metadata"]["read_theory_id"] == "p"
      assert body["metadata"]["read_count"] == 30
      assert body["metadata"]["evidence_window"] == 25
      assert body["metadata"]["cited_evidence_id"] == "e30"
    end

    test "nothing posts one context marker row" do
      put_theory(theory("t", Enum.map(1..3, &ev/1)))
      Process.put(:answer, %{"verdict" => "nothing"})

      assert {:ok, _} = Falsifier.falsify("t", opts())

      assert_received {:posted, "t", body}
      assert body["id"] == "falsify-t-3"
      assert body["stance"] == "context"
      assert body["summary"] == "Falsifier found nothing to refute or support in rows 1–3 of t"
      assert body["metadata"]["kind"] == "falsification"
      assert body["metadata"]["verdict"] == "nothing"
      assert body["metadata"]["cited_evidence_id"] == nil
      refute_received {:posted, _, _}
    end

    test "a parseable row outside the window cites nothing" do
      rows = Falsifier.window(theory("t", Enum.map(1..3, &ev/1)), nil)
      verdict = %{"verdict" => "refute", "row" => 9, "reason" => "r", "confidence" => nil}
      theory = theory("t", Enum.map(1..3, &ev/1))

      body = Falsifier.evidence_body(theory, verdict, %{}, nil, rows, now: @now)
      assert body["metadata"]["cited_evidence_id"] == nil
    end

    test "an empty window makes no LLM call" do
      put_theory(theory("t", []))
      Process.put(:answer, %{"verdict" => "nothing"})

      assert {:skip, :no_evidence} = Falsifier.falsify("t", opts())
      refute_received {:asked, _, _}
      refute_received {:posted, _, _}
    end

    test "a dry run judges but never posts, and returns the would-be body" do
      put_theory(theory("t", Enum.map(1..4, &ev/1)))
      Process.put(:answer, %{"verdict" => "refute", "row" => 2, "reason" => "row 2 differs"})

      assert {:dry_run, body} = Falsifier.falsify("t", opts(apply: false))
      assert_received {:asked, _, _}
      refute_received {:posted, _, _}
      assert body["id"] == "falsify-t-4"
      assert body["stance"] == "refute"
    end

    test "a dry run of nothing posts no context row" do
      put_theory(theory("t", [ev(1)]))
      Process.put(:answer, %{"verdict" => "nothing"})

      assert {:dry_run, %{"stance" => "context"}} = Falsifier.falsify("t", opts(apply: false))
      refute_received {:posted, _, _}
    end

    test "run_next honours :apply" do
      Process.put(:theories, [theory("t", [ev(1)])])
      Process.put(:answer, %{"verdict" => "nothing"})

      assert {:dry_run, _} = Falsifier.run_next(opts(apply: false))
      refute_received {:posted, _, _}
      assert {:ok, _} = Falsifier.run_next(opts(apply: true))
      assert_received {:posted, "t", _}
    end

    test "only the literal 1 or true turns apply on" do
      assert Falsifier.apply_env?("1")
      assert Falsifier.apply_env?("true")

      for off <- ["", "0", nil, "yes", "TRUE", "false"] do
        refute Falsifier.apply_env?(off)
      end
    end

    test "an unparseable answer posts nothing and names the refusal" do
      put_theory(theory("t", [ev(1)]))
      Process.put(:answer, %{"verdict" => "refute", "row" => 7, "reason" => "r"})

      assert {:error, {:no_verdict, "row 7 is not one of the 1" <> _}} =
               Falsifier.falsify("t", opts())

      refute_received {:posted, _, _}
    end

    test "class and provider are overridable" do
      put_theory(theory("t", [ev(1)]))
      Process.put(:answer, %{"verdict" => "nothing"})

      assert {:ok, _} = Falsifier.falsify("t", opts(model_type: "medium", provider: "openrouter"))
      assert_received {:asked, _, [model_type: "medium", provider: "openrouter"]}
    end
  end

  describe "next_candidate/1" do
    test "prefers claims with a falsified_if, then non-seed, then insights (newest first), then seed" do
      claim =
        theory("claim", [ev(1)], %{
          "metadata" => %{"falsified_if" => "a row showing X"},
          "created_at" => "2026-11-01T00:00:00Z"
        })

      blank_claim =
        theory("blank-claim", [ev(1)], %{
          "metadata" => %{"falsified_if" => "  "},
          "created_at" => "2026-11-28T00:00:00Z"
        })

      seed =
        theory("seed", [ev(1)], %{
          "metadata" => %{"source" => "seed_script"},
          "created_at" => "2026-11-27T00:00:00Z"
        })

      plain = theory("plain", [ev(1)], %{"created_at" => "2026-11-26T00:00:00Z"})
      parent = theory("p", [ev(1)], %{"created_at" => "2026-11-01T00:00:00Z"})

      old =
        theory("i-old", [ev(9)], %{
          "metadata" => %{"parent_theory_id" => "p"},
          "created_at" => "2026-11-05T00:00:00Z"
        })

      new =
        theory("i-new", [ev(9)], %{
          "metadata" => %{"parent_theory_id" => "p"},
          "created_at" => "2026-11-06T00:00:00Z"
        })

      assert {%{"id" => "claim"}, nil} =
               Falsifier.next_candidate([seed, plain, parent, old, new, blank_claim, claim])

      assert {%{"id" => "blank-claim"}, nil} =
               Falsifier.next_candidate([seed, plain, parent, old, new, blank_claim])

      judged_parent =
        theory("p", [ev(1), ev(2, %{"metadata" => %{"kind" => "falsification"}})], %{
          "created_at" => "2026-11-01T00:00:00Z"
        })

      assert {%{"id" => "plain"}, nil} =
               Falsifier.next_candidate([seed, plain, judged_parent, old, new])

      assert {%{"id" => "i-new"}, %{"id" => "p"}} =
               Falsifier.next_candidate([seed, judged_parent, old, new])

      assert {%{"id" => "i-old"}, _} = Falsifier.next_candidate([seed, judged_parent, old])

      assert {%{"id" => "seed"}, nil} = Falsifier.next_candidate([seed])
    end

    test "skips a theory whose newest evidence is already a falsification" do
      judged =
        theory("judged", [ev(1), ev(2, %{"metadata" => %{"kind" => "falsification"}})])

      fresh = theory("fresh", [ev(1)], %{"created_at" => "2026-11-01T00:00:00Z"})

      assert {%{"id" => "fresh"}, nil} = Falsifier.next_candidate([judged, fresh])
      assert Falsifier.next_candidate([judged]) == nil
    end

    test "new real evidence after a falsification makes the theory eligible again" do
      t =
        theory("t", [
          ev(1, %{"metadata" => %{"kind" => "falsification"}}),
          ev(2)
        ])

      assert {%{"id" => "t"}, nil} = Falsifier.next_candidate([t])
    end

    test "skips a theory with no evidence window, and an insight whose parent is gone" do
      empty = theory("empty", [])
      orphan = theory("orphan", [ev(1)], %{"metadata" => %{"parent_theory_id" => "gone"}})
      empty_parent = theory("p", [])
      child = theory("child", [ev(1)], %{"metadata" => %{"parent_theory_id" => "p"}})

      assert Falsifier.next_candidate([empty, orphan, empty_parent, child]) == nil
    end
  end

  describe "run_next/1" do
    test "reads the board, judges the best candidate" do
      t = theory("t", [ev(1)])
      Process.put(:theories, [t])
      Process.put(:answer, %{"verdict" => "nothing"})

      assert {:ok, %{theory_id: "t"}} = Falsifier.run_next(opts())
    end

    test "an empty board is a named skip" do
      Process.put(:theories, [])
      assert {:skip, :no_candidate} = Falsifier.run_next(opts())
    end

    test "a lane narrows the board, and timeout_ms reaches the model request" do
      claim = theory("c", [ev(1)], %{"metadata" => %{"falsified_if" => "x"}})
      stream = theory("rss_ai_stream", [ev(1)])
      Process.put(:theories, [claim, stream])
      Process.put(:answer, %{"verdict" => "nothing"})

      assert {:ok, %{theory_id: "rss_ai_stream"}} =
               Falsifier.run_next(opts(lane: :feed, timeout_ms: 300_000))

      assert_received {:asked, _, request}
      assert request[:timeout_ms] == 300_000

      assert {:ok, %{theory_id: "c"}} = Falsifier.run_next(opts(lane: :claims))
    end
  end

  describe "lanes" do
    test "feed? is an RSS stream or an insight drawn from one" do
      assert Falsifier.feed?(theory("rss_ai_stream", []))

      assert Falsifier.feed?(
               theory("insight-rss_ai_stream-7", [], %{
                 "metadata" => %{"parent_theory_id" => "rss_ai_stream"}
               })
             )

      refute Falsifier.feed?(
               theory("insight-system-friction-16", [], %{
                 "metadata" => %{"parent_theory_id" => "system-friction"}
               })
             )

      refute Falsifier.feed?(theory("claim-x", []))
      refute Falsifier.feed?(theory("rss_ai_stream_notes", []))
    end

    test "the claims lane never picks a feed row, the feed lane never picks a claim" do
      stream = theory("rss_macro_stream", [ev(1)], %{"created_at" => "2026-12-01T00:00:00Z"})

      feed_insight =
        theory("insight-rss_macro_stream-1", [ev(9)], %{
          "metadata" => %{"parent_theory_id" => "rss_macro_stream"},
          "created_at" => "2026-12-02T00:00:00Z"
        })

      claim =
        theory("claim", [ev(1)], %{
          "metadata" => %{"falsified_if" => "x"},
          "created_at" => "2026-11-01T00:00:00Z"
        })

      board = [stream, feed_insight, claim]

      assert {%{"id" => "claim"}, nil} = Falsifier.next_candidate(board, :claims)
      assert {%{"id" => "rss_macro_stream"}, nil} = Falsifier.next_candidate(board, :feed)
      assert Falsifier.next_candidate([stream, feed_insight], :claims) == nil
      assert Falsifier.next_candidate([claim], :feed) == nil
    end
  end
end
