defmodule BotArmyIntelligence.LinkDoorTest do
  use ExUnit.Case, async: true

  @moduletag :core

  alias BotArmyIntelligence.LinkDoor

  defp link(posted?) do
    fn opts ->
      send(self(), {:opts, opts})

      {:ok,
       %{
         links: [
           %{
             orphan_id: "orphan",
             candidate_id: "parent",
             shared: ~w(cheap names tail),
             ratio: 0.75,
             posted: posted?
           }
         ],
         orphans: 4,
         candidates: 30,
         posted: posted?
       }}
    end
  end

  test "a dry run is the default: no apply in the payload, no write" do
    assert {:ok, body} = LinkDoor.run(%{}, link(false))

    assert body["apply"] == false
    assert body["note"] =~ "nothing was written"
    assert [%{"orphan_id" => "orphan", "posted" => false}] = body["links"]
    assert_received {:opts, opts}
    assert opts[:apply] == false
    assert opts[:max] == 3
  end

  test "apply true is required to write, and only an exact true" do
    assert {:ok, %{"apply" => true}} = LinkDoor.run(%{"apply" => true}, link(true))
    assert_received {:opts, opts}
    assert opts[:apply] == true

    # The string "true" is not the boolean, so a payload that was templated cannot write by accident.
    assert {:ok, %{"apply" => false}} = LinkDoor.run(%{"apply" => "true"}, link(false))
    assert_received {:opts, opts}
    assert opts[:apply] == false
  end

  test "max is bounded so one request cannot write the whole board" do
    assert {:ok, _} = LinkDoor.run(%{"max" => 500}, link(false))
    assert_received {:opts, opts}
    assert opts[:max] == 10

    assert {:ok, _} = LinkDoor.run(%{"max" => "many"}, link(false))
    assert_received {:opts, opts}
    assert opts[:max] == 3
  end

  test "nothing to link is a successful answer with the counts, not an error" do
    skip = fn _opts -> {:skip, {:no_match, orphans: 55, candidates: 59}} end

    assert {:ok, body} = LinkDoor.run(%{}, skip)
    assert body["links"] == []
    assert body["orphans"] == 55
    assert body["note"] =~ "family is not on this board"
  end

  test "the note says how short the miss fell and where a looser rule would send the links" do
    skip = fn _opts ->
      {:skip,
       {:no_match,
        orphans: 48,
        candidates: 68,
        diagnostic: %{
          "thresholds" => %{"min_shared" => 3, "min_ratio" => 0.5},
          "closest" => [%{"shared" => 10, "ratio" => 0.36}],
          "at_or_above" => 31,
          "hubs" => [%{"candidate_id" => "seams-not-decisions", "orphans" => 5}]
        }}}
    end

    assert {:ok, body} = LinkDoor.run(%{}, skip)
    assert body["note"] =~ "closest miss shared 10 word(s)"
    assert body["note"] =~ "5 of the 31"
    assert body["why_not"]["thresholds"]["min_ratio"] == 0.5
  end

  test "a board failure is an error, so a read that failed is never a link that was planned" do
    failing = fn _opts -> {:error, {:connection, :down}} end
    assert LinkDoor.run(%{}, failing) == {:error, {:connection, :down}}
  end
end
