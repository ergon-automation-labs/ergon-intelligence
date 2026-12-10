defmodule BotArmyIntelligence.StreamReaderTest.FakeKV do
  @moduledoc false

  def create_bucket(_conn, _bucket, _opts), do: {:ok, %{}}

  def put_value(conn, _bucket, key, body, _opts) do
    Agent.update(conn, &Map.put(&1, key, body))
    :ok
  end

  def get_value(conn, _bucket, key), do: Agent.get(conn, &Map.get(&1, key))

  def contents(conn, _bucket, _opts), do: {:ok, Agent.get(conn, & &1)}
end

defmodule BotArmyIntelligence.StreamReaderTest.ClaimDecision do
  @moduledoc false

  # One claim per call, so a test can tell "asked once" from "asked per stream".
  def query_with_provenance(_prompt) do
    Process.put(:claim_calls, Process.get(:claim_calls, 0) + 1)

    {:ok,
     %{
       "claim" =>
         "Inference throughput is now memory-bound, so accelerator buyers pay for bandwidth.",
       "falsified_if" =>
         "A benchmark where extra flops raise throughput with bandwidth held fixed.",
       "confidence" => 0.71,
       "reasoning" => "Three independent rows say throughput tracks memory, not compute."
     }, %{"model_used" => "test-model", "provider" => "local_ollama"}}
  end
end

defmodule BotArmyIntelligence.StreamReaderTest.NoSignalDecision do
  @moduledoc false
  def query_with_provenance(_prompt), do: {:ok, %{"claim" => "NO_SIGNAL"}, %{}}
end

defmodule BotArmyIntelligence.StreamReaderTest.UnfalsifiableDecision do
  @moduledoc false
  def query_with_provenance(_prompt), do: {:ok, %{"claim" => "AI is important."}, %{}}
end

defmodule BotArmyIntelligence.StreamReaderTest.DegradedDecision do
  @moduledoc false
  def query_with_provenance(_prompt),
    do: {:error, {:degraded_provider, "{:queue_full, :anthropic}"}}
end

defmodule BotArmyIntelligence.StreamReaderTest do
  use ExUnit.Case, async: true

  @moduletag :core

  alias BotArmyIntelligence.{Blackboard, StreamReader}

  alias BotArmyIntelligence.StreamReaderTest.{
    ClaimDecision,
    DegradedDecision,
    FakeKV,
    NoSignalDecision,
    UnfalsifiableDecision
  }

  @now ~U[2026-12-10 16:00:00Z]

  describe "stream?/1" do
    test "an rss stream bucket is a stream, by id or by topic" do
      assert StreamReader.stream?(%{"id" => "rss_ai_stream"})
      assert StreamReader.stream?(%{"id" => "something", "topic" => "RSS stream"})
      refute StreamReader.stream?(%{"id" => "agent-intelligence", "topic" => "claim"})
      refute StreamReader.stream?(%{"id" => "insight-rss_ai_stream-720"})
    end
  end

  describe "claim_prompt/2" do
    test "carries the stream's subject, the group's rows, and demands a falsifier" do
      prompt =
        StreamReader.claim_prompt(
          %{"id" => "rss_ai_stream", "statement" => "AI Research & Capability Intelligence"},
          [
            %{"summary" => "gpu memory bandwidth bounds inference"},
            %{"summary" => "memory bandwidth, not flops, decides throughput"}
          ]
        )

      assert prompt =~ "AI Research & Capability Intelligence"
      assert prompt =~ "[1] gpu memory bandwidth bounds inference"
      assert prompt =~ "[2] memory bandwidth, not flops, decides throughput"
      assert prompt =~ "falsified_if"
      assert prompt =~ "NO_SIGNAL"
    end

    test "the prompt cannot grow with the group" do
      rows = for i <- 1..40, do: %{"summary" => "row#{i} " <> String.duplicate("x", 2_000)}
      prompt = StreamReader.claim_prompt(%{"statement" => "stream"}, rows)

      # 12 rows at 300 chars, not 40 at 2000.
      assert String.length(prompt) < 6_000
      refute prompt =~ "[13]"
    end
  end

  describe "read_stream/2" do
    test "posts one claim, with the group's rows attached as support" do
      kv = start_kv()
      seeded = seed_stream(kv, "rss_ai_stream", rows())

      assert {:ok, claim} =
               StreamReader.read_stream(seeded, opts(kv, decision: ClaimDecision))

      assert claim["id"] =~ ~r/^claim-rss_ai_stream-[0-9a-f]{12}$/
      assert claim["topic"] == "Stream Claim"
      assert claim["category"] == "ai"
      assert claim["metadata"]["kind"] == "stream_claim"
      assert claim["metadata"]["stream"] == "rss_ai_stream"
      assert claim["metadata"]["falsified_if"] =~ "benchmark"
      assert claim["metadata"]["stream_reader"]["cluster_size"] == 3
      assert claim["metadata"]["model_used"] == "test-model"

      {:ok, read} = Blackboard.get_theory(claim["id"], opts(kv))
      assert read["evidence_counts"]["support"] == 3
      assert read["standing"] == "supported"

      assert Enum.all?(
               read["evidence"],
               &(&1["metadata"]["derived_from"]["theory_id"] == "rss_ai_stream")
             )
    end

    # A claim nobody can check is a topic with better grammar. Measured on the board: 4 of 52
    # open claims carried no falsified_if at all.
    test "a reply with no falsified_if is refused, not posted under a missing key" do
      kv = start_kv()
      seeded = seed_stream(kv, "rss_ai_stream", rows())

      assert {:error, :unfalsifiable} =
               StreamReader.read_stream(seeded, opts(kv, decision: UnfalsifiableDecision))

      assert {:ok, theories} = Blackboard.list_theories(Keyword.put(opts(kv), :evidence, false))
      refute Enum.any?(theories, &(&1["topic"] == "Stream Claim"))
    end

    test "NO_SIGNAL is a skip, not a claim" do
      kv = start_kv()
      seeded = seed_stream(kv, "rss_ai_stream", rows())

      assert {:skip, :no_signal} =
               StreamReader.read_stream(seeded, opts(kv, decision: NoSignalDecision))
    end

    test "a group of one or two rows is not a claim" do
      kv = start_kv()

      seeded =
        seed_stream(kv, "rss_ai_stream", [
          %{"id" => "e1", "summary" => "gpu memory bandwidth bounds inference"},
          %{"id" => "e2", "summary" => "sourdough starter needs feeding"}
        ])

      assert {:skip, :no_cluster} =
               StreamReader.read_stream(seeded, opts(kv, decision: ClaimDecision))

      assert Process.get(:claim_calls) == nil
    end

    test "an outage is named as one" do
      kv = start_kv()
      seeded = seed_stream(kv, "rss_ai_stream", rows())

      assert {:error, :degraded} =
               StreamReader.read_stream(seeded, opts(kv, decision: DegradedDecision))
    end

    test "apply: false returns the claim it would post and writes nothing" do
      kv = start_kv()
      seeded = seed_stream(kv, "rss_ai_stream", rows())

      assert {:dry_run, attrs} =
               StreamReader.read_stream(seeded, opts(kv, decision: ClaimDecision, apply: false))

      assert attrs["topic"] == "Stream Claim"
      assert attrs["metadata"]["falsified_if"] =~ "benchmark"

      assert {:ok, theories} = Blackboard.list_theories(Keyword.put(opts(kv), :evidence, false))
      refute Enum.any?(theories, &(&1["topic"] == "Stream Claim"))
    end
  end

  describe "run/1" do
    test "reads the stream with the most evidence first, and stops at one claim" do
      kv = start_kv()
      seed_stream(kv, "rss_ai_stream", rows("small"))
      seed_stream(kv, "rss_macro_stream", rows("macro"))
      seed_stream(kv, "rss_sre_health_stream", rows("sre"))

      assert {:ok, [id]} = StreamReader.run(opts(kv, decision: ClaimDecision))
      assert id =~ "claim-"
      assert Process.get(:claim_calls) == 1
    end

    test "the same rows are not claimed twice" do
      kv = start_kv()
      seed_stream(kv, "rss_ai_stream", rows())

      assert {:ok, [id]} = StreamReader.run(opts(kv, decision: ClaimDecision))

      # Past the cooldown, so what stops the second claim is the fingerprint: the same rows.
      assert {:ok, []} =
               StreamReader.run(
                 opts(kv,
                   decision: ClaimDecision,
                   now: DateTime.add(@now, 25 * 60 * 60, :second)
                 )
               )

      assert id =~ "claim-"
      # The model was never asked the second time.
      assert Process.get(:claim_calls) == 1
    end

    test "a stream claimed today cools down instead of restating itself" do
      kv = start_kv()
      seed_stream(kv, "rss_ai_stream", rows())

      assert {:ok, [first]} = StreamReader.run(opts(kv, decision: ClaimDecision))

      # New evidence rotates the tail, so the group is different — the claim would not be.
      seed_stream(kv, "rss_ai_stream", rows("drift"), extra: true)

      assert {:ok, []} =
               StreamReader.run(
                 opts(kv, decision: ClaimDecision, now: DateTime.add(@now, 60 * 60, :second))
               )

      assert first =~ "claim-"
    end

    # Measured on the board 2026-12-06: 41 of 52 open claims were testable and untested. A reader
    # that asserts faster than the Falsifier can judge makes that number worse.
    test "nothing is posted while untested claims are piling up" do
      kv = start_kv()
      seed_stream(kv, "rss_ai_stream", rows())

      for n <- 1..6 do
        {:ok, _} =
          Blackboard.post_theory(
            %{
              "id" => "claim-untested-#{n}",
              "statement" => "Untested claim #{n}",
              "topic" => "Stream Claim",
              "category" => "ai",
              "proposed_by" => "Sovereign Analyst",
              "metadata" => %{
                "kind" => "stream_claim",
                "stream" => "rss_old_stream_#{n}",
                "falsified_if" => "The observation that would show it wrong"
              }
            },
            opts(kv)
          )
      end

      assert {:ok, []} = StreamReader.run(opts(kv, decision: ClaimDecision))
      assert Process.get(:claim_calls) == nil
    end

    test "a judged claim frees the reader to post again" do
      kv = start_kv()
      seed_stream(kv, "rss_ai_stream", rows())

      for n <- 1..6 do
        {:ok, _} =
          Blackboard.post_theory(
            %{
              "id" => "claim-judged-#{n}",
              "statement" => "Judged claim #{n}",
              "topic" => "Stream Claim",
              "category" => "ai",
              "proposed_by" => "Sovereign Analyst",
              "metadata" => %{
                "kind" => "stream_claim",
                "stream" => "rss_old_stream_#{n}",
                "falsified_if" => "The observation that would show it wrong"
              }
            },
            opts(kv)
          )

        {:ok, _} =
          Blackboard.refute(
            "claim-judged-#{n}",
            %{
              "id" => "falsify-claim-judged-#{n}-0",
              "summary" => "The falsifier found nothing that holds",
              "source" => "falsifier",
              "metadata" => %{"kind" => "falsification", "verdict" => "nothing"}
            },
            opts(kv)
          )
      end

      assert {:ok, [_claim]} = StreamReader.run(opts(kv, decision: ClaimDecision))
    end

    test "an outage stops the pass and is reported as one" do
      kv = start_kv()
      seed_stream(kv, "rss_ai_stream", rows())
      seed_stream(kv, "rss_macro_stream", rows("macro"))

      assert {:error, :degraded_providers} =
               StreamReader.run(opts(kv, decision: DegradedDecision))
    end
  end

  # -- fixtures ---------------------------------------------------------------------------

  defp rows(prefix \\ "ai") do
    [
      %{
        "id" => "#{prefix}1",
        "summary" => "gpu memory bandwidth bounds inference throughput on new accelerators",
        "stance" => "support",
        "source" => "rss",
        "source_url" => "https://example.com/#{prefix}1",
        "observed_at" => "2026-12-10T15:00:00Z"
      },
      %{
        "id" => "#{prefix}2",
        "summary" => "inference throughput is memory bandwidth bound, not compute bound",
        "stance" => "support",
        "source" => "rss",
        "source_url" => "https://example.com/#{prefix}2"
      },
      %{
        "id" => "#{prefix}3",
        "summary" => "memory bandwidth, not flops, decides inference throughput",
        "stance" => "support",
        "source" => "rss"
      },
      %{
        "id" => "#{prefix}4",
        "summary" => "sourdough starter needs feeding every day in winter",
        "stance" => "support",
        "source" => "rss"
      }
    ]
  end

  # A stream theory plus its evidence rows, written the way the RSS poller leaves them.
  defp seed_stream(kv, id, rows, opts \\ []) do
    extra = Keyword.get(opts, :extra, false)

    if extra do
      Enum.each(rows, fn row ->
        body =
          Jason.encode!(%{
            "schema_version" => "1.0",
            "id" => row["id"],
            "kind" => "evidence",
            "theory_id" => id,
            "stance" => "support",
            "summary" => row["summary"],
            "source" => row["source"],
            "created_at" => "2026-12-10T16:04:00Z"
          })

        Agent.update(kv, &Map.put(&1, "evidence.#{id}.#{row["id"]}", body))
      end)
    else
      {:ok, _theory} =
        Blackboard.post_theory(
          %{
            "id" => id,
            "statement" => "AI Research & Capability Intelligence",
            "topic" => "RSS stream",
            "category" => category(id),
            "proposed_by" => "bot_army_rss_polling",
            "metadata" => %{"source" => "bot_army_rss_polling"}
          },
          opts(kv)
        )

      Enum.each(rows, fn row ->
        {:ok, _} = Blackboard.support(id, row, opts(kv))
      end)

      {:ok, full} = Blackboard.get_theory(id, Keyword.put(opts(kv), :evidence_limit, 40))
      full
    end
  end

  defp category("rss_sre_health_stream"), do: "engineering"
  defp category("rss_macro_stream"), do: "macro"
  defp category(_), do: "ai"

  defp start_kv do
    {:ok, pid} = Agent.start_link(fn -> %{} end)
    pid
  end

  defp opts(kv, extra \\ []) do
    Keyword.merge([conn: kv, kv: FakeKV, now: @now, apply: true], extra)
  end
end
