defmodule BotArmyIntelligence.BlackboardTest.FakeKV do
  @moduledoc false

  def create_bucket(_conn, _bucket, _opts), do: {:ok, %{}}

  def put_value(conn, _bucket, key, body, _opts) do
    Agent.update(conn, &Map.put(&1, key, body))
    :ok
  end

  def get_value(conn, _bucket, key), do: Agent.get(conn, &Map.get(&1, key))

  def contents(conn, _bucket, _opts), do: {:ok, Agent.get(conn, & &1)}
end

defmodule BotArmyIntelligence.BlackboardTest.FailingKV do
  @moduledoc false

  def create_bucket(_conn, _bucket, _opts), do: {:error, :down}
  def put_value(_conn, _bucket, _key, _body, _opts), do: {:error, :down}
  def get_value(_conn, _bucket, _key), do: {:error, :down}
  def contents(_conn, _bucket, _opts), do: {:error, :down}
end

# The measured failure: Gnat's pager matches `:ok =` on the consumer delete, so a
# JetStream 404/timeout on cleanup raises *after* every message has been read.
defmodule BotArmyIntelligence.BlackboardTest.RaisingKV do
  @moduledoc false

  def create_bucket(_conn, _bucket, _opts), do: {:ok, %{}}

  # `MatchError.exception/1` takes no binary in OTP 27; build the struct, as Gnat does.
  def contents(_conn, _bucket, _opts), do: raise(%MatchError{term: {:error, %{"code" => 404}}})
end

defmodule BotArmyIntelligence.BlackboardTest do
  use ExUnit.Case, async: true

  @moduletag :core

  alias BotArmyIntelligence.{Blackboard, Sieve}
  alias BotArmyIntelligence.BlackboardTest.{FailingKV, FakeKV, RaisingKV}

  @now ~U[2026-11-17 16:00:00Z]
  @later ~U[2026-11-17 16:01:00Z]
  @later2 ~U[2026-11-17 16:02:00Z]

  test "a theory is posted, read back, and starts open" do
    kv = start_kv()

    assert {:ok, theory} =
             Blackboard.post_theory(
               %{
                 "id" => "t1",
                 "statement" => "  the bus is quiet  ",
                 "topic" => "bus",
                 "proposed_by" => "pi"
               },
               opts(kv)
             )

    assert theory["kind"] == "theory"
    assert theory["statement"] == "the bus is quiet"
    assert theory["created_at"] == "2026-11-17T16:00:00Z"

    assert {:ok, read} = Blackboard.get_theory("t1", opts(kv))
    assert read["id"] == "t1"
    assert read["standing"] == "open"
    assert read["evidence"] == []
    assert read["evidence_counts"] == %{"support" => 0, "refute" => 0, "context" => 0}
  end

  describe "last checked" do
    setup do
      kv = start_kv()

      assert {:ok, _} =
               Blackboard.post_theory(%{"id" => "c", "statement" => "a claim"}, opts(kv))

      {:ok, kv: kv}
    end

    defp row(kv, id, stance, attrs) do
      attrs = Map.merge(%{"id" => id, "summary" => id, "stance" => stance}, attrs)
      assert {:ok, _} = Blackboard.post_evidence("c", attrs, opts(kv))
    end

    defp read_at(kv, extra \\ []) do
      assert {:ok, read} =
               Blackboard.get_theory("c", opts(kv, [now: ~U[2026-12-17 16:00:00Z]] ++ extra))

      read
    end

    test "an untested claim is never checked and ages from creation", %{kv: kv} do
      assert %{"last_checked_at" => nil, "check_age_days" => 30} = read_at(kv)
    end

    test "weight halves toward the floor and only a check restores it", %{kv: kv} do
      assert Blackboard.weight_for_age(0) == 1.0
      assert Blackboard.weight_for_age(30) == 0.75
      assert_in_delta Blackboard.weight_for_age(90), 0.5625, 0.0001
      assert_in_delta Blackboard.weight_for_age(3650), 0.5, 0.0001

      row(kv, "x", "context", %{"created_at" => "2026-12-16T16:00:00Z"})
      assert %{"freshness_weight" => 0.75} = read_at(kv)

      row(kv, "s", "support", %{"created_at" => "2026-12-17T16:00:00Z"})
      assert %{"freshness_weight" => 1.0} = read_at(kv)
    end

    test "context does not count as a check", %{kv: kv} do
      row(kv, "x", "context", %{"created_at" => "2026-12-16T16:00:00Z"})
      assert %{"last_checked_at" => nil, "check_age_days" => 30} = read_at(kv)
    end

    test "newer context does not reset an older support", %{kv: kv} do
      row(kv, "s", "support", %{"created_at" => "2026-12-07T16:00:00Z"})
      row(kv, "x", "context", %{"created_at" => "2026-12-16T16:00:00Z"})

      assert %{"last_checked_at" => "2026-12-07T16:00:00Z", "check_age_days" => 10} =
               read_at(kv)
    end

    test "when it was observed beats when it was posted", %{kv: kv} do
      row(kv, "s", "support", %{
        "observed_at" => "2026-11-27T16:00:00Z",
        "created_at" => "2026-12-16T16:00:00Z"
      })

      assert %{"check_age_days" => 20} = read_at(kv)
    end

    test "a capped list still sees a check outside the kept rows", %{kv: kv} do
      row(kv, "r", "refute", %{
        "observed_at" => "2026-12-12T16:00:00Z",
        "created_at" => "2026-12-01T16:00:00Z"
      })

      row(kv, "x", "context", %{"created_at" => "2026-12-16T16:00:00Z"})

      assert {:ok, [listed]} =
               Blackboard.list_theories(
                 opts(kv, now: ~U[2026-12-17 16:00:00Z], evidence_limit: 1)
               )

      assert %{"last_checked_at" => "2026-12-12T16:00:00Z", "check_age_days" => 5} = listed
    end
  end

  describe "get_theory/2 evidence window" do
    setup do
      kv = start_kv()

      assert {:ok, _} =
               Blackboard.post_theory(%{"id" => "feed", "statement" => "a stream"}, opts(kv))

      for n <- 1..6 do
        stance = if n == 6, do: "refute", else: "support"

        assert {:ok, _} =
                 Blackboard.post_evidence(
                   "feed",
                   %{
                     "id" => "e#{n}",
                     "summary" => "row #{n}",
                     "stance" => stance,
                     "created_at" => "2026-12-06T10:00:0#{n}Z"
                   },
                   opts(kv)
                 )
      end

      {:ok, kv: kv}
    end

    test "no window keeps every row and adds no window keys", %{kv: kv} do
      assert {:ok, read} = Blackboard.get_theory("feed", opts(kv))
      assert length(read["evidence"]) == 6
      refute Map.has_key?(read, "evidence_returned")
    end

    test "evidence_limit returns the newest N, oldest first, with the true counts", %{kv: kv} do
      assert {:ok, read} = Blackboard.get_theory("feed", opts(kv, evidence_limit: 2))

      assert Enum.map(read["evidence"], & &1["id"]) == ["e5", "e6"]
      assert read["evidence_returned"] == 2
      assert read["evidence_total"] == 6
      assert read["evidence_counts"] == %{"support" => 5, "refute" => 1, "context" => 0}
      assert read["standing"] == "contested"
    end

    test "since returns only rows created after it, and combines with a limit", %{kv: kv} do
      assert {:ok, read} = Blackboard.get_theory("feed", opts(kv, since: "2026-12-06T10:00:03Z"))
      assert Enum.map(read["evidence"], & &1["id"]) == ["e4", "e5", "e6"]

      assert {:ok, read} =
               Blackboard.get_theory(
                 "feed",
                 opts(kv, since: "2026-12-06T10:00:03Z", evidence_limit: 2)
               )

      assert Enum.map(read["evidence"], & &1["id"]) == ["e5", "e6"]
      assert read["evidence_total"] == 6
    end

    test "a limit or since that is not usable is refused, not ignored", %{kv: kv} do
      for bad <- [0, -1, 5_001, "10", 1.5] do
        assert {:error, {:invalid, :evidence_limit}} =
                 Blackboard.get_theory("feed", opts(kv, evidence_limit: bad))
      end

      assert {:error, {:invalid, :since}} =
               Blackboard.get_theory("feed", opts(kv, since: "yesterday"))

      assert {:error, {:invalid, :since}} = Blackboard.get_theory("feed", opts(kv, since: 5))
    end
  end

  describe "fit_evidence/2" do
    defp big_theory(n) do
      rows =
        for i <- 1..n,
            do: %{
              "id" => "e#{i}",
              "created_at" => "2026-12-06T10:00:#{String.pad_leading("#{i}", 2, "0")}Z",
              "summary" => String.duplicate("x", 200)
            }

      %{
        "id" => "feed",
        "standing" => "supported",
        "evidence_counts" => %{"support" => n, "refute" => 0, "context" => 0},
        "evidence" => rows
      }
    end

    defp size(t), do: t |> Jason.encode!() |> byte_size()

    test "a theory that fits is returned as it is" do
      t = big_theory(5)
      assert Blackboard.fit_evidence(t, size(t)) == t
      refute Map.has_key?(Blackboard.fit_evidence(t, size(t)), "evidence_truncated")
    end

    test "an oversize theory keeps the newest rows that fit, oldest first, and says so" do
      t = big_theory(40)
      budget = div(size(t), 3)

      fit = Blackboard.fit_evidence(t, budget)

      assert size(fit) <= budget
      assert fit["evidence_truncated"] == true
      assert fit["evidence_total"] == 40
      assert fit["evidence_returned"] == length(fit["evidence"])
      assert fit["evidence_returned"] in 1..39
      assert List.last(fit["evidence"])["id"] == "e40"
      ids = Enum.map(fit["evidence"], & &1["id"])
      assert ids == Enum.sort_by(ids, &String.to_integer(String.trim_leading(&1, "e")))
      assert fit["evidence_counts"] == t["evidence_counts"]
      assert fit["standing"] == "supported"
    end

    test "it keeps as many rows as fit, not fewer: one more row would break the budget" do
      t = big_theory(40)
      budget = div(size(t), 3)
      fit = Blackboard.fit_evidence(t, budget)
      one_more = Blackboard.fit_evidence(t, budget + size(big_theory(1)["evidence"]) - 2)

      assert length(one_more["evidence"]) >= length(fit["evidence"])

      assert size(
               Map.put(fit, "evidence", Enum.take(t["evidence"], -(fit["evidence_returned"] + 1)))
             ) > budget
    end

    test "a budget below the theory's own text still answers, with no rows" do
      fit = Blackboard.fit_evidence(big_theory(10), 10)
      assert fit["evidence"] == []
      assert fit["evidence_returned"] == 0
      assert fit["evidence_total"] == 10
    end

    test "an already-windowed theory keeps the true total" do
      t = big_theory(40) |> Map.put("evidence_total", 1_500)
      fit = Blackboard.fit_evidence(t, div(size(t), 3))
      assert fit["evidence_total"] == 1_500
    end
  end

  describe "fit_theories/2" do
    defp page(n) do
      for i <- 1..n do
        %{
          "id" => "t#{i}",
          "created_at" => "2026-12-11T10:00:#{String.pad_leading("#{i}", 2, "0")}Z",
          "statement" => String.duplicate("y", 200),
          "evidence_counts" => %{"support" => 3, "refute" => 0, "context" => 0},
          "evidence" =>
            for(j <- 1..3, do: %{"id" => "e#{i}-#{j}", "summary" => String.duplicate("z", 200)})
        }
      end
    end

    defp page_size(rows), do: rows |> Jason.encode!() |> byte_size()

    test "a page that fits is returned as it is, newest first" do
      rows = page(4)
      assert Blackboard.fit_theories(rows, page_size(rows)) == rows
    end

    test "an oversize page keeps the newest theories that fit and drops the oldest first" do
      rows = page(20)
      budget = div(page_size(rows), 4)

      fit = Blackboard.fit_theories(rows, budget)

      assert page_size(fit) <= budget
      assert length(fit) in 1..19
      assert Enum.map(fit, & &1["id"]) == Enum.map(Enum.take(rows, length(fit)), & &1["id"])
      assert List.last(fit)["id"] == "t#{length(fit)}"
    end

    test "it keeps as many theories as fit, not fewer" do
      rows = page(20)
      budget = div(page_size(rows), 4)
      fit = Blackboard.fit_theories(rows, budget)

      refute page_size(Enum.take(rows, length(fit) + 1)) <= budget
    end

    test "a budget too small for one theory keeps the newest one with no rows, not an empty page" do
      fit = Blackboard.fit_theories(page(10), 10)

      assert length(fit) == 1
      assert hd(fit)["id"] == "t1"
      assert hd(fit)["evidence"] == []
      assert hd(fit)["evidence_total"] == 3
      assert hd(fit)["evidence_counts"] == %{"support" => 3, "refute" => 0, "context" => 0}
    end

    test "an empty board is an empty page, not an error" do
      assert Blackboard.fit_theories([], 10) == []
    end
  end

  test "a list read caps rows per theory but keeps the counts" do
    kv = start_kv()
    assert {:ok, _} = Blackboard.post_theory(%{"id" => "t1", "statement" => "it holds"}, opts(kv))

    for i <- 1..4 do
      assert {:ok, _} =
               Blackboard.post_evidence(
                 "t1",
                 %{
                   "id" => "e#{i}",
                   "stance" => "support",
                   "summary" => "row #{i}",
                   "source" => "test",
                   "created_at" => "2026-11-17T16:0#{i}:00Z"
                 },
                 opts(kv)
               )
    end

    assert {:ok, [full]} = Blackboard.list_theories(opts(kv))
    assert length(full["evidence"]) == 4
    assert full["evidence_counts"]["support"] == 4

    assert {:ok, [capped]} = Blackboard.list_theories(opts(kv, evidence_limit: 2))
    assert Enum.map(capped["evidence"], & &1["id"]) == ["e3", "e4"]
    assert capped["evidence_counts"] == full["evidence_counts"]
    assert capped["standing"] == full["standing"]

    assert {:ok, [none]} = Blackboard.list_theories(opts(kv, evidence_limit: 0))
    assert none["evidence"] == []
    assert none["evidence_counts"] == full["evidence_counts"]

    # No `evidence_limit` at all: the page keeps the newest five rows per theory, not
    # every row the theory ever collected. `evidence_total` says what is missing.
    for i <- 5..7 do
      assert {:ok, _} =
               Blackboard.post_evidence(
                 "t1",
                 %{
                   "id" => "e#{i}",
                   "stance" => "support",
                   "summary" => "row #{i}",
                   "source" => "test",
                   "created_at" => "2026-11-17T16:0#{i}:00Z"
                 },
                 opts(kv)
               )
    end

    assert {:ok, [page]} = Blackboard.list_theories(opts(kv))
    assert Enum.map(page["evidence"], & &1["id"]) == ["e3", "e4", "e5", "e6", "e7"]
    assert page["evidence_total"] == 7
    assert page["evidence_counts"]["support"] == 7
  end

  test "support and refute make a theory contested without editing it" do
    kv = start_kv()
    assert {:ok, _} = Blackboard.post_theory(%{"id" => "t1", "statement" => "it holds"}, opts(kv))

    assert {:ok, support} =
             Blackboard.support(
               "t1",
               %{"id" => "e1", "summary" => "I saw it hold"},
               opts(kv, now: @later)
             )

    assert support["stance"] == "support"

    assert {:ok, _} =
             Blackboard.refute(
               "t1",
               %{"id" => "e2", "summary" => "I saw it fail"},
               opts(kv, now: @later2)
             )

    assert {:ok, theory} = Blackboard.get_theory("t1", opts(kv))
    assert theory["standing"] == "contested"
    assert theory["evidence_counts"] == %{"support" => 1, "refute" => 1, "context" => 0}
    assert Enum.map(theory["evidence"], & &1["id"]) == ["e1", "e2"]
  end

  test "a refutation alone refutes, support alone supports" do
    kv = start_kv()
    assert {:ok, _} = Blackboard.post_theory(%{"id" => "t1", "statement" => "a"}, opts(kv))
    assert {:ok, _} = Blackboard.refute("t1", %{"id" => "e1", "summary" => "no"}, opts(kv))
    assert {:ok, %{"standing" => "refuted"}} = Blackboard.get_theory("t1", opts(kv))

    assert {:ok, _} = Blackboard.post_theory(%{"id" => "t2", "statement" => "b"}, opts(kv))
    assert {:ok, _} = Blackboard.support("t2", %{"id" => "e2", "summary" => "yes"}, opts(kv))
    assert {:ok, %{"standing" => "supported"}} = Blackboard.get_theory("t2", opts(kv))
  end

  test "evidence keeps a source_url pointer; absent is nil; a non-http pointer is refused" do
    kv = start_kv()
    assert {:ok, _} = Blackboard.post_theory(%{"id" => "t1", "statement" => "a"}, opts(kv))

    assert {:ok, linked} =
             Blackboard.support(
               "t1",
               %{
                 "id" => "e1",
                 "summary" => "found",
                 "source_url" => "https://example.com/story?id=7"
               },
               opts(kv)
             )

    assert linked["source_url"] == "https://example.com/story?id=7"

    assert {:ok, bare} =
             Blackboard.support("t1", %{"id" => "e2", "summary" => "no link"}, opts(kv))

    assert bare["source_url"] == nil

    assert {:error, {:invalid, :source_url}} =
             Blackboard.support(
               "t1",
               %{"id" => "e3", "summary" => "x", "source_url" => "javascript:alert(1)"},
               opts(kv)
             )

    assert {:error, {:invalid, :source_url}} =
             Blackboard.support(
               "t1",
               %{"id" => "e4", "summary" => "x", "source_url" => "not a url"},
               opts(kv)
             )
  end

  test "an analyst insight can be rated 1-5; a re-rating by the same rater overwrites" do
    kv = start_kv()

    assert {:ok, _} =
             Blackboard.post_theory(
               %{"id" => "insight-a", "statement" => "s", "topic" => "Analyst Insight"},
               opts(kv)
             )

    assert {:ok, %{"usefulness" => 2}} =
             Blackboard.post_rating("insight-a", %{"by" => "abby", "usefulness" => 2}, opts(kv))

    assert {:ok, %{"usefulness" => 5, "note" => "acted on"}} =
             Blackboard.post_rating(
               "insight-a",
               %{"by" => "abby", "usefulness" => 5, "note" => "acted on"},
               opts(kv)
             )

    assert {:ok, [row]} = Blackboard.model_scorecard(opts(kv))
    assert row["ratings"] == 1
    assert row["mean_usefulness"] == 5.0
  end

  test "a rating rides back on the theory, so the card can say what she said" do
    kv = start_kv()

    assert {:ok, _} =
             Blackboard.post_theory(
               %{"id" => "insight-r", "statement" => "s", "topic" => "Analyst Insight"},
               opts(kv)
             )

    # Nobody has rated it: an empty map, not an error and not a missing key — the card reads
    # `ratings` without asking whether the bridge was old.
    assert {:ok, %{"ratings" => %{}}} = Blackboard.get_theory("insight-r", opts(kv))

    assert {:ok, _} =
             Blackboard.post_rating("insight-r", %{"by" => "abby", "usefulness" => 4}, opts(kv))

    assert {:ok, %{"ratings" => ratings}} = Blackboard.get_theory("insight-r", opts(kv))
    assert ratings["abby"]["usefulness"] == 4

    # Her rating is hers: a bot rating the same insight writes its own row.
    assert {:ok, _} =
             Blackboard.post_rating(
               "insight-r",
               %{"by" => "analyst", "usefulness" => 2},
               opts(kv)
             )

    assert {:ok, %{"ratings" => ratings}} = Blackboard.get_theory("insight-r", opts(kv))
    assert ratings["abby"]["usefulness"] == 4
    assert ratings["analyst"]["usefulness"] == 2

    # The listing is the big reply: the key is always there (one shape for the reader), and it
    # carries nothing — the ratings are only worth reading on the card she is standing on.
    assert {:ok, [listed]} = Blackboard.list_theories(opts(kv))
    assert listed["ratings"] == %{}
  end

  test "a listing without evidence keeps counts and standing" do
    kv = start_kv()
    assert {:ok, _} = Blackboard.post_theory(%{"id" => "lean", "statement" => "s"}, opts(kv))

    assert {:ok, _} =
             Blackboard.post_evidence(
               "lean",
               %{"stance" => "refute", "summary" => "r", "observed_by" => "t"},
               opts(kv)
             )

    assert {:ok, [full]} = Blackboard.list_theories(opts(kv))
    assert length(full["evidence"]) == 1

    assert {:ok, [lean]} = Blackboard.list_theories(opts(kv, evidence: false))
    assert lean["evidence"] == []
    assert lean["evidence_counts"] == full["evidence_counts"]
    assert lean["standing"] == "refuted"
  end

  test "only analyst insights can be rated, and usefulness is 1-5" do
    kv = start_kv()
    assert {:ok, _} = Blackboard.post_theory(%{"id" => "plain", "statement" => "p"}, opts(kv))

    assert {:error, :not_analyst_insight} =
             Blackboard.post_rating("plain", %{"by" => "abby", "usefulness" => 3}, opts(kv))

    assert {:ok, _} =
             Blackboard.post_theory(
               %{"id" => "insight-b", "statement" => "s", "topic" => "Analyst Insight"},
               opts(kv)
             )

    assert {:error, {:invalid, :usefulness}} =
             Blackboard.post_rating("insight-b", %{"by" => "abby", "usefulness" => 6}, opts(kv))

    assert {:error, {:invalid, :usefulness}} =
             Blackboard.post_rating("insight-b", %{"by" => "abby", "usefulness" => "4"}, opts(kv))
  end

  test "the scorecard groups insights by the model that produced them; unknown stays unrecorded" do
    kv = start_kv()

    for {id, model} <- [{"i1", "clef:27b-cloud"}, {"i2", "clef:27b-cloud"}, {"i3", nil}] do
      metadata = if model, do: %{"model_used" => model, "provider" => "cloud"}, else: %{}

      assert {:ok, _} =
               Blackboard.post_theory(
                 %{
                   "id" => id,
                   "statement" => id,
                   "topic" => "Analyst Insight",
                   "metadata" => metadata
                 },
                 opts(kv)
               )
    end

    assert {:ok, _} = Blackboard.post_rating("i1", %{"by" => "abby", "usefulness" => 4}, opts(kv))
    assert {:ok, _} = Blackboard.post_rating("i2", %{"by" => "abby", "usefulness" => 2}, opts(kv))

    assert {:ok, rows} = Blackboard.model_scorecard(opts(kv))

    assert [
             %{
               "model_used" => "clef:27b-cloud",
               "provider" => "cloud",
               "insights" => 2,
               "rated_insights" => 2,
               "ratings" => 2,
               "mean_usefulness" => 3.0
             },
             %{
               "model_used" => "unrecorded",
               "insights" => 1,
               "rated_insights" => 0,
               "ratings" => 0,
               "mean_usefulness" => nil
             }
           ] = rows
  end

  test "list_evidence returns the newest evidence first, even with several rows" do
    kv = start_kv()
    assert {:ok, _} = Blackboard.post_theory(%{"id" => "t1", "statement" => "a"}, opts(kv))

    for {id, posted} <- [
          {"old", ~U[2026-11-20 10:00:00Z]},
          {"new", ~U[2026-11-22 10:00:00Z]},
          {"mid", ~U[2026-11-21 10:00:00Z]}
        ] do
      assert {:ok, _} =
               Blackboard.support("t1", %{"id" => id, "summary" => id}, opts(kv, now: posted))
    end

    assert {:ok, evidence} = Blackboard.list_evidence(opts(kv))
    assert Enum.map(evidence, & &1["id"]) == ["new", "mid", "old"]
  end

  test "evidence for a missing theory is refused" do
    kv = start_kv()

    assert {:error, :theory_not_found} =
             Blackboard.post_evidence(
               "missing",
               %{"summary" => "orphan", "stance" => "support"},
               opts(kv)
             )
  end

  test "an unknown stance is refused" do
    kv = start_kv()
    assert {:ok, _} = Blackboard.post_theory(%{"id" => "t1", "statement" => "a"}, opts(kv))

    assert {:error, {:invalid, :stance}} =
             Blackboard.post_evidence(
               "t1",
               %{"summary" => "maybe", "stance" => "vibes"},
               opts(kv)
             )
  end

  test "listing is newest first and bounded" do
    kv = start_kv()
    assert {:ok, _} = Blackboard.post_theory(%{"id" => "t1", "statement" => "old"}, opts(kv))

    assert {:ok, _} =
             Blackboard.post_theory(%{"id" => "t2", "statement" => "new"}, opts(kv, now: @later))

    assert {:ok, theories} = Blackboard.list_theories(opts(kv, limit: 1))
    assert length(theories) == 1
    assert hd(theories)["id"] == "t2"

    assert {:ok, all} = Blackboard.list_theories(opts(kv))
    assert Enum.map(all, & &1["id"]) == ["t2", "t1"]
  end

  test "a re-post is a rewrite, not a new thought: created_at is kept" do
    # The Analyst re-posts `insight-<parent>-<evidence_count>` whenever its parent's evidence is
    # unchanged, and `list_theories/1` sorts by created_at. Stamping the overwrite with `now`
    # moved a 2026-12-11 insight to `created_at` 2026-12-14T21:15Z, third-newest of 40 fleet
    # theories — so the Dreamer, which is offered the 15 newest every night, cited the same
    # insight on every dream. Measured on the live board 2026-12-14.
    kv = start_kv()

    assert {:ok, first} =
             Blackboard.post_theory(%{"id" => "t1", "statement" => "old"}, opts(kv))

    assert first["created_at"] == "2026-11-17T16:00:00Z"

    assert {:ok, again} =
             Blackboard.post_theory(
               %{"id" => "t1", "statement" => "rewritten"},
               opts(kv, now: @later2)
             )

    assert again["statement"] == "rewritten"
    assert again["created_at"] == "2026-11-17T16:00:00Z"

    assert {:ok, _} =
             Blackboard.post_theory(
               %{"id" => "t2", "statement" => "later"},
               opts(kv, now: @later)
             )

    assert {:ok, listed} = Blackboard.list_theories(opts(kv))
    assert Enum.map(listed, & &1["id"]) == ["t2", "t1"]

    # A caller that knows the real age can still say so explicitly.
    assert {:ok, dated} =
             Blackboard.post_theory(
               %{"id" => "t1", "statement" => "old", "created_at" => "2026-11-01T00:00:00Z"},
               opts(kv, now: @later2)
             )

    assert dated["created_at"] == "2026-11-01T00:00:00Z"
  end

  test "a supported theory is promoted into a separate snapshot" do
    kv = start_kv()

    assert {:ok, _} =
             Blackboard.post_theory(%{"id" => "t1", "statement" => "the bus is quiet"}, opts(kv))

    assert {:ok, _} = Blackboard.support("t1", %{"id" => "e1", "summary" => "it held"}, opts(kv))

    assert {:ok, promotion} =
             Blackboard.promote(
               "t1",
               %{
                 "id" => "p1",
                 "by" => "abby",
                 "scope" => ["nexus", "deploy"],
                 "reason" => "This held twice under load.",
                 "trust" => 0.8,
                 "decision_id" => "d1"
               },
               opts(kv, now: @later)
             )

    assert promotion["kind"] == "promotion"
    assert promotion["theory_id"] == "t1"
    assert promotion["statement"] == "the bus is quiet"
    assert promotion["standing_at_promotion"] == "supported"
    assert promotion["scope"] == ["nexus", "deploy"]
    assert promotion["trust"] == 0.8
    assert promotion["decision_id"] == "d1"

    assert {:ok, theory} = Blackboard.get_theory("t1", opts(kv))
    assert theory["standing"] == "supported"
    assert theory["evidence"] |> length() == 1
    assert Enum.map(theory["promotions"], & &1["id"]) == ["p1"]

    assert {:ok, [stored]} = Blackboard.promotions("t1", opts(kv))
    assert stored["id"] == "p1"

    assert {:ok, [listed]} = Blackboard.list_promotions(opts(kv))
    assert listed["id"] == "p1"
  end

  test "an open theory cannot be promoted" do
    kv = start_kv()
    assert {:ok, _} = Blackboard.post_theory(%{"id" => "t1", "statement" => "a"}, opts(kv))

    assert {:error, {:not_supported, "open"}} =
             Blackboard.promote(
               "t1",
               %{"by" => "abby", "scope" => ["nexus"], "reason" => "premature"},
               opts(kv)
             )
  end

  test "a promotion names its author, scope, and reason" do
    kv = start_kv()
    assert {:ok, _} = Blackboard.post_theory(%{"id" => "t1", "statement" => "a"}, opts(kv))
    assert {:ok, _} = Blackboard.support("t1", %{"id" => "e1", "summary" => "yes"}, opts(kv))

    assert {:error, {:missing, :by}} =
             Blackboard.promote(
               "t1",
               %{"scope" => ["nexus"], "reason" => "held"},
               opts(kv)
             )

    assert {:error, {:missing, :reason}} =
             Blackboard.promote(
               "t1",
               %{"by" => "abby", "scope" => ["nexus"]},
               opts(kv)
             )

    assert {:error, {:missing, :scope}} =
             Blackboard.promote(
               "t1",
               %{"by" => "abby", "reason" => "held"},
               opts(kv)
             )
  end

  describe "closing a theory" do
    test "a close is a fact about the row, not a stance: it keeps its reason and projects standing closed" do
      kv = start_kv()
      assert {:ok, _} = Blackboard.post_theory(%{"id" => "t1", "statement" => "a"}, opts(kv))
      assert {:ok, _} = Blackboard.context("t1", %{"id" => "e1", "summary" => "a link"}, opts(kv))

      assert {:ok, closed} =
               Blackboard.close_theory(
                 "t1",
                 %{"by" => "agent:pi", "reason" => "written, never tested"},
                 opts(kv, now: @later)
               )

      assert closed["standing"] == "closed"
      assert closed["closed"]["reason"] == "written, never tested"
      assert closed["closed"]["by"] == "agent:pi"
      assert closed["closed"]["standing_at_close"] == "open"
      refute closed["closed"]["at"] == closed["created_at"]

      # The evidence is still there: closing retires the question, it does not erase what was said.
      assert closed["evidence_counts"]["context"] == 1

      assert {:ok, read} = Blackboard.get_theory("t1", opts(kv))
      assert read["standing"] == "closed"

      assert {:ok, [listed]} = Blackboard.list_theories(opts(kv))
      assert listed["standing"] == "closed"
    end

    test "a close without an author or a reason is refused" do
      kv = start_kv()
      assert {:ok, _} = Blackboard.post_theory(%{"id" => "t1", "statement" => "a"}, opts(kv))

      assert {:error, {:missing, :by}} =
               Blackboard.close_theory("t1", %{"reason" => "nope"}, opts(kv))

      assert {:error, {:missing, :reason}} =
               Blackboard.close_theory("t1", %{"by" => "agent:pi"}, opts(kv))

      assert {:error, {:missing, :reason}} =
               Blackboard.close_theory("t1", %{"by" => "agent:pi", "reason" => "  "}, opts(kv))
    end

    test "closing twice, or closing nothing, is refused" do
      kv = start_kv()
      assert {:ok, _} = Blackboard.post_theory(%{"id" => "t1", "statement" => "a"}, opts(kv))

      assert {:ok, _} =
               Blackboard.close_theory("t1", %{"by" => "abby", "reason" => "done"}, opts(kv))

      assert {:error, :closed} =
               Blackboard.close_theory("t1", %{"by" => "abby", "reason" => "again"}, opts(kv))

      assert {:error, :theory_not_found} =
               Blackboard.close_theory("missing", %{"by" => "abby", "reason" => "done"}, opts(kv))
    end

    test "a closed theory takes no new evidence and cannot be re-posted over" do
      kv = start_kv()
      assert {:ok, _} = Blackboard.post_theory(%{"id" => "t1", "statement" => "a"}, opts(kv))

      assert {:ok, _} =
               Blackboard.close_theory("t1", %{"by" => "abby", "reason" => "done"}, opts(kv))

      assert {:error, :closed} =
               Blackboard.support("t1", %{"id" => "e2", "summary" => "late"}, opts(kv))

      assert {:error, :closed} =
               Blackboard.post_theory(%{"id" => "t1", "statement" => "rewritten"}, opts(kv))

      assert {:ok, read} = Blackboard.get_theory("t1", opts(kv))
      assert read["statement"] == "a"
    end

    test "a closed theory records what it was standing at, and cannot be promoted" do
      kv = start_kv()
      assert {:ok, _} = Blackboard.post_theory(%{"id" => "t1", "statement" => "a"}, opts(kv))
      assert {:ok, _} = Blackboard.support("t1", %{"id" => "e1", "summary" => "yes"}, opts(kv))

      assert {:ok, closed} =
               Blackboard.close_theory("t1", %{"by" => "abby", "reason" => "known"}, opts(kv))

      assert closed["closed"]["standing_at_close"] == "supported"

      # One vocabulary for "this row is retired": the same :closed that refuses evidence,
      # a re-post, and a second close.
      assert {:error, :closed} =
               Blackboard.promote(
                 "t1",
                 %{"by" => "abby", "scope" => ["nexus"], "reason" => "retired"},
                 opts(kv)
               )
    end
  end

  test "a store failure is named, not swallowed" do
    assert {:error, {:store, :down}} =
             Blackboard.post_theory(
               %{"id" => "t1", "statement" => "a"},
               conn: self(),
               kv: FailingKV
             )

    assert {:error, {:store, :down}} =
             Blackboard.list_theories(conn: self(), kv: FailingKV)
  end

  # Gnat's pager raises `MatchError` on the consumer delete *after* a complete read, so a
  # caller's `with`/`case` never sees an error tuple. Here it sees one.
  test "a store read that raises is an error the caller can answer, not a dead process" do
    assert {:error, {:store, {:raised, "MatchError"}}} =
             Blackboard.list_theories(conn: self(), kv: RaisingKV)
  end

  test "a theory defaults to uncategorized and an unknown category is refused" do
    kv = start_kv()

    assert {:ok, theory} = Blackboard.post_theory(%{"id" => "t1", "statement" => "a"}, opts(kv))
    assert theory["category"] == "uncategorized"

    assert {:ok, theory} =
             Blackboard.post_theory(
               %{"id" => "t2", "statement" => "b", "category" => " Culinary "},
               opts(kv)
             )

    assert theory["category"] == "culinary"

    assert {:error, {:invalid, :category}} =
             Blackboard.post_theory(
               %{"id" => "t3", "statement" => "c", "category" => "cooking"},
               opts(kv)
             )
  end

  test "listing filters by category and hides seeded theories unless asked" do
    kv = start_kv()

    assert {:ok, _} =
             Blackboard.post_theory(
               %{"id" => "real-c", "statement" => "real", "category" => "culinary"},
               opts(kv)
             )

    assert {:ok, _} =
             Blackboard.post_theory(
               %{
                 "id" => "seed-c",
                 "statement" => "seeded",
                 "category" => "culinary",
                 "metadata" => %{"source" => "seed_script"}
               },
               opts(kv, now: @later)
             )

    assert {:ok, _} =
             Blackboard.post_theory(
               %{"id" => "real-g", "statement" => "game", "category" => "gaming"},
               opts(kv)
             )

    assert {:ok, culinary} = Blackboard.list_theories(opts(kv, category: "culinary"))
    assert Enum.map(culinary, & &1["id"]) == ["real-c"]

    assert {:ok, both} =
             Blackboard.list_theories(opts(kv, category: "culinary", include_seed: true))

    assert Enum.map(both, & &1["id"]) == ["seed-c", "real-c"]

    assert {:error, {:invalid, :category}} =
             Blackboard.list_theories(opts(kv, category: "cooking"))
  end

  test "categories lists every group with counts, seeded theories excluded by default" do
    kv = start_kv()

    assert {:ok, _} =
             Blackboard.post_theory(
               %{"id" => "t1", "statement" => "a", "category" => "gaming"},
               opts(kv)
             )

    assert {:ok, _} = Blackboard.support("t1", %{"id" => "e1", "summary" => "s"}, opts(kv))

    assert {:ok, _} =
             Blackboard.post_theory(
               %{
                 "id" => "seed",
                 "statement" => "fake",
                 "category" => "gaming",
                 "metadata" => %{"source" => "seed_script"}
               },
               opts(kv)
             )

    assert {:ok, %{"categories" => groups, "total_theories" => 1}} =
             Blackboard.categories(opts(kv))

    assert Enum.map(groups, & &1["category"]) ==
             ~w(culinary growth gaming local vitality gifts date_night macro ai engineering fleet culture trading-system uncategorized)

    gaming = Enum.find(groups, &(&1["category"] == "gaming"))
    assert gaming == %{"category" => "gaming", "theories" => 1, "evidence" => 1}

    assert {:ok, %{"total_theories" => 2}} = Blackboard.categories(opts(kv, include_seed: true))
  end

  describe "the sieve pass" do
    test "three corroborations inside the window promote the claim in the store" do
      kv = start_kv()

      assert {:ok, _} =
               Blackboard.post_theory(
                 %{
                   "id" => "claim-rss_ai_stream-abc",
                   "statement" => "the ai feed keeps saying one thing",
                   "metadata" => %{"falsified_if" => "the rows stop saying it"}
                 },
                 opts(kv)
               )

      for {id, at} <- [{"e1", @now}, {"e2", @later}, {"e3", @later2}] do
        assert {:ok, _} =
                 Blackboard.support(
                   "claim-rss_ai_stream-abc",
                   %{"id" => id, "summary" => "row #{id} says so"},
                   opts(kv, now: at)
                 )
      end

      assert {:ok, [promotion]} =
               Sieve.pass([board: Blackboard, now: @later2] ++ opts(kv, now: @later2))

      assert promotion["theory_id"] == "claim-rss_ai_stream-abc"
      assert promotion["tier"] == "medium"
      assert promotion["hits"] == 3
      assert promotion["by"] == "sieve"

      assert {:ok, theory} = Blackboard.get_theory("claim-rss_ai_stream-abc", opts(kv))
      assert Enum.map(theory["promotions"], & &1["tier"]) == ["medium"]

      # A second pass is not a second promotion: the level is the id.
      assert {:ok, []} = Sieve.pass([board: Blackboard, now: @later2] ++ opts(kv, now: @later2))
    end

    test "a promotion listing can be asked by level and by day" do
      kv = start_kv()
      assert {:ok, _} = Blackboard.post_theory(%{"id" => "t1", "statement" => "a"}, opts(kv))

      assert {:ok, _} =
               Blackboard.support("t1", %{"id" => "e1", "summary" => "it held"}, opts(kv))

      assert {:ok, _} =
               Blackboard.promote(
                 "t1",
                 %{
                   "id" => "p1",
                   "by" => "abby",
                   "scope" => ["nexus"],
                   "reason" => "held",
                   "tier" => "medium",
                   "hits" => 3
                 },
                 opts(kv, now: @later)
               )

      assert {:ok, [%{"id" => "p1", "tier" => "medium"}]} =
               Blackboard.list_promotions(opts(kv, min_tier: "medium"))

      assert {:ok, []} = Blackboard.list_promotions(opts(kv, min_tier: "high"))

      assert {:ok, [%{"id" => "p1"}]} =
               Blackboard.list_promotions(opts(kv, since: "2026-11-17T15:00:00Z"))

      assert {:ok, []} =
               Blackboard.list_promotions(opts(kv, since: "2026-11-17T17:00:00Z"))

      assert {:error, {:invalid, :min_tier}} =
               Blackboard.list_promotions(opts(kv, min_tier: "urgent"))

      assert {:error, {:invalid, :since}} =
               Blackboard.list_promotions(opts(kv, since: "yesterday"))
    end
  end

  defp start_kv do
    {:ok, pid} = Agent.start_link(fn -> %{} end)
    pid
  end

  defp opts(kv, extra \\ []) do
    Keyword.merge([conn: kv, kv: FakeKV, now: @now], extra)
  end
end
