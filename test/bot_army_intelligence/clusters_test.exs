defmodule BotArmyIntelligence.ClustersTest do
  use ExUnit.Case, async: true

  @moduletag :core

  alias BotArmyIntelligence.Clusters

  defp row(id, summary), do: %{"id" => id, "summary" => summary, "stance" => "support"}

  # The shape `bot_army_rss_polling` actually posts: a summary that wraps the headline in the
  # producer's own prefix, and the headline itself as metadata.title.
  defp feed_row(id, title) do
    %{
      "id" => id,
      "summary" => "High-signal RSS item: #{title}",
      "stance" => "support",
      "metadata" => %{"title" => title, "url" => "https://example.test/#{id}"}
    }
  end

  describe "tokens/1" do
    test "keeps subject words and drops function words, numbers and ids" do
      tokens =
        Clusters.tokens(
          "The model was released and the vendor reports 3 benchmarks, see https://x.y/a3f9c2e1"
        )

      assert MapSet.member?(tokens, "model")
      assert MapSet.member?(tokens, "released")
      assert MapSet.member?(tokens, "vendor")
      assert MapSet.member?(tokens, "benchmarks")
      refute MapSet.member?(tokens, "the")
      refute MapSet.member?(tokens, "reports")
      refute MapSet.member?(tokens, "a3f9c2e1")
    end

    test "a bare number is not a subject" do
      refute MapSet.member?(Clusters.tokens("2026 1491 42"), "2026")
    end

    test "text that is not text has no tokens" do
      assert Clusters.tokens(nil) == MapSet.new()
    end
  end

  describe "default_text/1" do
    test "a row is about its title, not the sentence the producer wrapped it in" do
      assert Clusters.default_text(feed_row("e1", "Beyond Booleans")) == "Beyond Booleans"
    end

    test "a row with no title is about its summary" do
      assert Clusters.default_text(row("e1", "the model was slow")) == "the model was slow"
    end
  end

  describe "jaccard/2" do
    test "is the share of vocabulary two rows have in common" do
      left = Clusters.tokens("gpu memory bandwidth bound inference")
      right = Clusters.tokens("gpu memory bandwidth bound training")
      # 4 shared of 6 distinct
      assert_in_delta Clusters.jaccard(left, right), 4 / 6, 0.001
    end

    test "empty over empty is 0.0, not a division by zero" do
      assert Clusters.jaccard(MapSet.new(), MapSet.new()) == 0.0
    end
  end

  describe "group/2" do
    test "rows that share vocabulary land together, unrelated rows stay out" do
      rows = [
        row("e1", "gpu memory bandwidth bounds inference throughput on the new accelerator"),
        row("e2", "inference throughput is memory bandwidth bound, not compute bound"),
        row("e3", "memory bandwidth, not flops, decides inference throughput"),
        row("e4", "sourdough starter needs feeding every day in winter")
      ]

      assert [cluster] = Clusters.group(rows, threshold: 0.18, min_size: 3)
      assert cluster.size == 3
      assert Enum.map(cluster.rows, & &1["id"]) == ["e1", "e2", "e3"]
    end

    test "a group below min_size is not a group" do
      rows = [
        row("e1", "gpu memory bandwidth bounds inference throughput"),
        row("e2", "sourdough starter needs feeding every day")
      ]

      assert Clusters.group(rows, min_size: 3) == []
    end

    # The measured failure mode of single linkage: one generic row bridges two unrelated topics
    # through a shared word, and the whole tail collapses into one group.
    # The measured failure mode of single linkage: a row that resembles any *member* joins, so
    # one row that resembles two topics bridges them. Here r3 shares 0.4 with r2 and only 0.2 with
    # the seed r1; single linkage would pull it in, star clustering leaves it out.
    test "a row joins the seed it resembles, not a member it resembles" do
      rows = [
        row("r1", "alpha beta gamma"),
        row("r2", "alpha beta gamma delta"),
        row("r3", "gamma delta epsilon")
      ]

      assert [cluster] = Clusters.group(rows, threshold: 0.3, min_size: 2)
      assert Enum.map(cluster.rows, & &1["id"]) == ["r1", "r2"]
    end

    test "the biggest group comes first" do
      rows = [
        row("a1", "rust borrow checker rejects the patch"),
        row("a2", "rust borrow checker error on the patch"),
        row("a3", "rust borrow checker caught the bug"),
        row("b1", "sourdough starter feeds"),
        row("b2", "sourdough starter winter"),
        row("b3", "sourdough starter flour"),
        row("b4", "sourdough starter hydration")
      ]

      groups = Clusters.group(rows, threshold: 0.1, min_size: 3)
      assert [first | _] = groups
      assert first.size == 4
    end

    # Measured on the live board 2026-12-10: every stream's tail has its producer's summary prefix
    # on all forty rows, so those three tokens were in common with every other row and the whole
    # tail became ONE group of forty unrelated headlines. A hand-written fixture cannot fail this
    # way, which is why the fixture is the real producer's shape.
    test "a producer's summary prefix does not become the subject" do
      unrelated =
        [
          "Beyond Booleans (2025)",
          "The x86-64 levels do not match the hardware",
          "Today is my last day at Anthropic",
          "Wonder where generic drug names come from",
          "Unpatched critical vulnerabilities in Orjson"
        ]
        |> Enum.with_index(1)
        |> Enum.map(fn {title, n} -> feed_row("u#{n}", title) end)

      assert Clusters.group(unrelated) == []
    end

    test "rows that share a subject still group when their summaries share a prefix" do
      rows = [
        feed_row("e1", "Software engineering at Google"),
        feed_row("e2", "How software engineering is changing"),
        feed_row("e3", "Inference engineering for software engineers"),
        feed_row("e4", "Unpatched critical vulnerabilities in Orjson")
      ]

      assert [%{size: 3, rows: grouped}] = Clusters.group(rows)
      refute Enum.any?(grouped, &(&1["id"] == "e4"))
    end

    test "a fingerprint names the exact rows, so a re-run over the same rows keeps the id" do
      rows = [row("e2", "b"), row("e1", "a"), row("e3", "c")]

      assert Clusters.fingerprint(rows) == Clusters.fingerprint(Enum.reverse(rows))
      refute Clusters.fingerprint(rows) == Clusters.fingerprint(tl(rows))
      assert String.length(Clusters.fingerprint(rows)) == 12
    end
  end
end
