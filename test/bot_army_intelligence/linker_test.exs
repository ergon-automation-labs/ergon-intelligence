defmodule BotArmyIntelligence.LinkerTest do
  use ExUnit.Case, async: true

  @moduletag :core

  alias BotArmyIntelligence.Linker

  @now ~U[2026-12-07 18:00:00Z]

  defmodule FakeBoard do
    def list_theories(_opts), do: {:ok, Process.get(:theories, [])}

    def post_evidence(theory_id, body, _opts) do
      send(Process.get(:test_pid), {:posted, theory_id, body})
      {:ok, body}
    end
  end

  defp theory(id, statement, extra \\ %{}) do
    Map.merge(
      %{
        "id" => id,
        "statement" => statement,
        "standing" => "open",
        "created_at" => "2026-12-01T00:00:00Z",
        "metadata" => %{},
        "evidence_counts" => %{"support" => 0, "refute" => 0, "context" => 0}
      },
      extra
    )
  end

  defp with_evidence(theory, n) do
    Map.put(theory, "evidence_counts", %{"support" => n, "refute" => 0, "context" => 0})
  end

  @orphan "The premium is a large-book premium: the cheap names carry the right tail."
  @parent "The cheap names in the deep bucket carry a right tail the large book cannot."

  describe "who can be linked, and to what" do
    test "an orphan is a theory with no evidence row of its own and no parent" do
      theories = [
        theory("bare", "a claim with nothing behind it"),
        with_evidence(theory("fed", "a claim with a row"), 1),
        theory("child", "a claim under a parent", %{"metadata" => %{"parent_theory_id" => "fed"}})
      ]

      assert Enum.map(Linker.orphans(theories), & &1["id"]) == ["bare"]
      assert Enum.sort(Enum.map(Linker.candidates(theories), & &1["id"])) == ["child", "fed"]
    end

    test "a closed theory is neither an orphan nor a candidate" do
      theories = [
        theory("gone", "a retired claim", %{"standing" => "closed"}),
        with_evidence(theory("here", "a live claim"), 2)
      ]

      assert Linker.orphans(theories) == []
      assert Enum.map(Linker.candidates(theories), & &1["id"]) == ["here"]
    end

    test "two orphans are not candidates for each other — a link with no data is a louder silence" do
      theories = [
        theory("a", "the premium lives in the cheap names and nowhere else"),
        theory("b", "the premium lives in the cheap names and nowhere else")
      ]

      assert Linker.candidates(theories) == []
      assert Linker.match(hd(theories), Linker.candidates(theories)) == nil
    end

    test "the newest orphan comes first, because that is the one the Falsifier reaches next" do
      theories = [
        theory("old", "an older claim", %{"created_at" => "2026-11-01T00:00:00Z"}),
        theory("new", "a newer claim", %{"created_at" => "2026-12-06T00:00:00Z"})
      ]

      assert Enum.map(Linker.orphans(theories), & &1["id"]) == ["new", "old"]
    end
  end

  describe "the rule" do
    test "three shared content words and half the shorter statement is a match" do
      orphan = theory("orphan", @orphan)
      candidate = with_evidence(theory("parent", @parent), 4)

      assert %{candidate: %{"id" => "parent"}, shared: shared, ratio: ratio} =
               Linker.match(orphan, [candidate])

      assert "cheap" in shared
      assert ratio >= 0.5
    end

    test "one shared word is not a family" do
      orphan = theory("orphan", "the premium sits above the average")
      candidate = with_evidence(theory("other", "the premium"), 5)

      assert Linker.match(orphan, [candidate]) == nil
    end

    test "a theory is not its own candidate, and neither is its own child" do
      orphan = theory("orphan", @orphan)

      child =
        with_evidence(theory("child", @orphan), 1)
        |> Map.update!("metadata", &Map.put(&1, "parent_theory_id", "orphan"))

      assert Linker.match(orphan, [orphan]) == nil
      assert Linker.match(orphan, [child]) == nil
    end

    test "ties go to the candidate with more evidence, so a link is worth something" do
      orphan = theory("orphan", @orphan)
      thin = with_evidence(theory("thin", @parent), 1)
      fat = with_evidence(theory("fat", @parent), 9)

      assert %{candidate: %{"id" => "fat"}} = Linker.match(orphan, [thin, fat])
    end

    test "the same board matches the same way twice" do
      orphan = theory("orphan", @orphan)
      a = with_evidence(theory("a", @parent), 2)
      b = with_evidence(theory("b", @parent), 2)

      assert Linker.match(orphan, [a, b]) == Linker.match(orphan, [b, a])
    end
  end

  describe "why nothing matched" do
    test "a near miss is measured, not guessed: the closest miss and how short it fell" do
      orphan = theory("orphan", "the cheap names carry the premium above the average")
      candidate = with_evidence(theory("other", "the average carries nothing"), 3)

      diagnostic = Linker.diagnose([orphan], [candidate])

      assert diagnostic["thresholds"] == %{"min_shared" => 3, "min_ratio" => 0.5}
      assert [%{"shared" => best} | _] = diagnostic["closest"]
      assert best >= 1 and best < 3
      assert diagnostic["orphans_measured"] == 1
      assert diagnostic["at_or_above"] == 0

      assert Map.has_key?(diagnostic["best_shared"], 0) or
               Map.has_key?(diagnostic["best_shared"], 1)
    end

    test "the hubs are counted, so a looser rule can be judged before it is adopted" do
      orphans = [theory("o1", @orphan), theory("o2", @orphan)]
      hub = with_evidence(theory("hub", @parent), 2)

      diagnostic = Linker.diagnose(orphans, [hub])

      assert diagnostic["at_or_above"] == 2
      assert [%{"candidate_id" => "hub", "orphans" => 2}] = diagnostic["hubs"]
    end

    test "an orphan with no candidate at all is counted at zero shared words" do
      diagnostic = Linker.diagnose([theory("lonely", "no family here")], [])

      assert diagnostic["orphans_measured"] == 1
      assert diagnostic["best_shared"] == %{0 => 1}
      assert [%{"candidate_id" => nil, "shared" => 0}] = diagnostic["closest"]
    end

    test "a run that links nothing carries the diagnostic, so the numbers are one read away" do
      Process.put(:theories, [
        theory("lonely", "capacity is the binding constraint on the book"),
        with_evidence(theory("other", "a culinary tip about pastry"), 3)
      ])

      assert {:skip, {:no_match, opts}} = Linker.run(blackboard: FakeBoard)
      assert %{"thresholds" => %{"min_shared" => 3}} = opts[:diagnostic]
    end
  end

  describe "the run" do
    setup do
      Process.put(:test_pid, self())
      :ok
    end

    test "a dry run plans the link and writes nothing" do
      Process.put(:theories, [
        theory("orphan", @orphan),
        with_evidence(theory("parent", @parent), 3)
      ])

      assert {:ok, %{links: [link], orphans: 1, candidates: 1, posted: false}} =
               Linker.run(blackboard: FakeBoard, max: 1)

      assert link.orphan_id == "orphan"
      assert link.candidate_id == "parent"
      assert link.posted == false
      refute_received {:posted, _, _}
    end

    test "apply writes one context row — never support, never refute" do
      Process.put(:theories, [
        theory("orphan", @orphan),
        with_evidence(theory("parent", @parent), 3)
      ])

      assert {:ok, %{links: [link], posted: true}} =
               Linker.run(blackboard: FakeBoard, apply: true, max: 1, now: @now)

      assert link.posted
      assert_received {:posted, "orphan", body}
      assert body["stance"] == "context"
      assert body["metadata"]["kind"] == "link"
      assert body["metadata"]["rule"] == "shared_vocabulary"
      assert body["metadata"]["candidate_id"] == "parent"
      assert body["observed_by"] == "Sovereign Linker"
      assert body["summary"] =~ "not a verdict"
      assert body["observed_at"] =~ "2026-12-07"
    end

    test "the id is derived from the pair, so the same link is written once" do
      id = Linker.id("orphan", "parent")
      assert id == Linker.id("orphan", "parent")
      assert id != Linker.id("parent", "orphan")
      assert String.starts_with?(id, "link-")
    end

    test "a board with no orphans is a skip that says so" do
      Process.put(:theories, [with_evidence(theory("fed", "a claim"), 2)])

      assert {:skip, {:no_match, opts}} = Linker.run(blackboard: FakeBoard)
      assert opts[:orphans] == 0
      assert opts[:candidates] == 1
    end

    test "orphans with no family on the board are counted, not linked" do
      Process.put(:theories, [
        theory("lonely", "capacity is the binding constraint on the book"),
        with_evidence(theory("other", "a culinary tip about pastry"), 3)
      ])

      assert {:skip, {:no_match, opts}} = Linker.run(blackboard: FakeBoard, apply: true)
      assert opts[:orphans] == 1
      assert opts[:candidates] == 1

      refute_received {:posted, _, _}
    end

    test "a store refusal is reported, not swallowed" do
      defmodule RefusingBoard do
        def list_theories(_opts), do: {:ok, Process.get(:theories, [])}
        def post_evidence(_id, _body, _opts), do: {:error, :closed}
      end

      Process.put(:theories, [
        theory("orphan", @orphan),
        with_evidence(theory("parent", @parent), 3)
      ])

      assert {:ok, %{links: [link]}} =
               Linker.run(blackboard: RefusingBoard, apply: true, max: 1)

      refute link.posted
      assert link.error == :closed
    end

    test "a board read failure is returned as an error" do
      defmodule FailingBoard do
        def list_theories(_opts), do: {:error, {:connection, :down}}
      end

      assert Linker.run(blackboard: FailingBoard) == {:error, {:connection, :down}}
    end
  end
end
