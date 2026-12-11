defmodule BotArmyIntelligence.BoardTest.FakeBoard do
  @moduledoc "A board that answers shapes and records nothing."

  def post_theory(attrs), do: {:ok, Map.put(attrs, "id", "theory-1")}
  def post_evidence(nil, _attrs), do: {:error, :theory_not_found}
  def post_evidence(_id, attrs), do: {:ok, Map.put(attrs, "theory_id", "theory-1")}
  def get_theory("missing", _opts), do: {:error, :theory_not_found}
  def get_theory(id, _opts), do: {:ok, %{"id" => id, "evidence" => [], "standing" => "open"}}
  def standing(_theory), do: "open"
  def promote(_id, attrs), do: {:ok, attrs}
  def list_promotions(_opts), do: {:ok, []}
  def list_interrupts(_opts), do: {:ok, []}
  def close_theory(_id, attrs), do: {:ok, attrs}

  def list_theories(opts) do
    case Keyword.get(opts, :limit) do
      "huge" -> {:ok, big_page(40)}
      _ -> {:ok, [%{"id" => "theory-1", "evidence_count" => 3, "opts" => inspect(opts)}]}
    end
  end

  def big_page(n) do
    for i <- 1..n do
      %{
        "id" => "t#{i}",
        "created_at" => "2026-12-11T10:00:#{String.pad_leading("#{i}", 2, "0")}Z",
        "statement" => String.duplicate("y", 4_000),
        "standing" => "open",
        "evidence" =>
          for(j <- 1..10, do: %{"id" => "e#{i}-#{j}", "summary" => String.duplicate("z", 4_000)})
      }
    end
  end

  def list_evidence(_opts), do: {:ok, [%{"stance" => "support", "id" => "e1"}]}
  def evidence(_id), do: {:ok, [%{"stance" => "support", "id" => "e1"}]}
  def categories(_opts), do: {:ok, %{"categories" => [%{"category" => "fleet", "theories" => 1}]}}
  def post_rating(_id, attrs), do: {:ok, attrs}
  def model_scorecard, do: {:ok, %{"models" => []}}
  def snapshot(_opts), do: {:ok, %{theories: [], evidence: []}}
end

defmodule BotArmyIntelligence.BoardTest do
  use ExUnit.Case, async: true

  @moduletag :core

  alias BotArmyIntelligence.Board
  alias BotArmyIntelligence.BoardTest.FakeBoard

  @prefix "bridge.nexus.intelligence."

  defp body(name, params) do
    {body, effects} = Board.answer(name, params, board: FakeBoard)
    {Jason.decode!(body), effects}
  end

  test "every door is answered, named, and described" do
    doors = Board.doors()

    assert length(doors) == 15

    for %{subject: subject} <- doors do
      name = Board.name_for(subject)

      refute is_nil(name), "#{subject} is registered but has no door name"

      params = %{"theory_id" => "theory-1", "id" => "theory-1", "question" => "what shipped"}

      # Answered one way or another: every door builds a complete envelope, and none of
      # them crashes on a body that names only what the door needs.
      assert %{"ok" => ok, "schema_version" => "1.0"} = body(name, params) |> elem(0)
      assert is_boolean(ok)

      assert is_binary(Board.description(name))
    end
  end

  test "the doors keep their public names, so no caller moves" do
    subjects = Enum.map(Board.doors(), & &1.subject)

    assert (@prefix <> "blackboard.theories.list") in subjects
    assert (@prefix <> "blackboard.categories.list") in subjects
    assert (@prefix <> "blackboard.ask") in subjects
    assert (@prefix <> "insight.rate") in subjects
    assert (@prefix <> "models.scorecard") in subjects
    assert (@prefix <> "blackboard.sieve.pass") in subjects
    assert (@prefix <> "blackboard.sieve.digest") in subjects
    assert (@prefix <> "blackboard.sieve.interrupts") in subjects

    # The two doors that stay in the bridge until their closure moves with them: `link`
    # shares `Linker` with the hourly loop, `falsify` needs `Decision` and the model config.
    refute (@prefix <> "blackboard.link") in subjects
    refute (@prefix <> "blackboard.falsify") in subjects
  end

  test "the read doors are the ones that owe a receipt" do
    read = Enum.filter(Board.doors(), &Board.read?(&1.subject)) |> Enum.map(& &1.subject)

    assert Enum.sort(read) ==
             Enum.sort([
               @prefix <> "blackboard.theory.get",
               @prefix <> "blackboard.theories.list",
               @prefix <> "blackboard.evidence.list",
               @prefix <> "blackboard.promotions.list",
               @prefix <> "blackboard.sieve.digest",
               @prefix <> "blackboard.sieve.interrupts",
               @prefix <> "blackboard.categories.list",
               @prefix <> "blackboard.ask"
             ])

    refute Board.read?(@prefix <> "blackboard.theory.post")
  end

  test "the reply keys callers read survive the move" do
    assert %{"data" => %{"theory" => %{"id" => "theory-1"}}} =
             body("theory.get", %{"id" => "theory-1"}) |> elem(0)

    assert %{"data" => %{"theories" => [_]}} = body("theories.list", %{"limit" => 1}) |> elem(0)

    assert %{"data" => %{"categories" => %{"categories" => [_]}}} =
             body("categories.list", %{}) |> elem(0)

    assert %{"data" => %{"promotions" => []}} = body("promotions.list", %{}) |> elem(0)

    # The gate runs against whatever store the door was given; this fake asserts nothing,
    # so the honest answer is "nothing crossed a line".
    assert %{"data" => %{"sieve" => []}} =
             body("sieve.pass", %{}) |> elem(0)

    # The digest is a read: an empty window is a complete answer carrying the thresholds
    # that would fill it, so a card can say why it is empty.
    assert %{
             "data" => %{
               "sieve" => %{"counts" => %{"total" => 0}, "needs" => %{"medium_hits" => 3}}
             }
           } =
             body("sieve.digest", %{}) |> elem(0)

    assert %{"data" => %{"models" => %{"models" => []}}} =
             body("models.scorecard", %{}) |> elem(0)

    assert %{"data" => %{"answer" => _}} = body("ask", %{"question" => "what shipped"}) |> elem(0)
  end

  test "a missing theory is not_found with the sentence callers already match on" do
    {reply, []} = body("theory.get", %{"id" => "missing"})

    assert reply["ok"] == false
    assert reply["error"] == "Theory not found"
    assert reply["code"] == "not_found"
  end

  # The fit lives beside the reply it fits: this door is the only place that knows how much
  # of the board a caller asked for, and `Connection.publish/4` refuses an oversize frame
  # outright, so a reply built too large is a refusal rather than a trimmed answer.
  test "theory.get is fitted to the connection's budget before it is sent" do
    source = File.read!(Path.expand("../../lib/bot_army_intelligence/board.ex", __DIR__))

    assert source =~ "|> fit_theory_reply(opts)"
    assert source =~ "Blackboard.fit_evidence(theory, reply_budget(opts))"
  end

  test "theories keep the evidence default callers already get, and obey an opt-out" do
    {%{"data" => %{"theories" => [row]}}, []} = body("theories.list", %{"limit" => 1})

    assert row["opts"] =~ "evidence: true"

    {%{"data" => %{"theories" => [row]}}, []} =
      body("theories.list", %{"limit" => 1, "evidence" => false})

    assert row["opts"] =~ "evidence: false"
  end

  test "evidence.post asks the surprise gate to look, as a publish rather than a wait" do
    # A write door answers about the row, never about the analysis: the wake is an effect,
    # so a caller's reply cannot be delayed by a gate call.
    {reply, effects} = body("evidence.post", %{"theory_id" => "theory-1"})

    assert reply["data"]["evidence"]["theory_id"] == "theory-1"

    assert effects == [
             {:publish, "bridge.nexus.intelligence.surprise.consider",
              %{"theory_id" => "theory-1"}}
           ]
  end

  test "a write that fails queues no wake" do
    {reply, effects} = body("evidence.post", %{})

    assert reply["ok"] == false
    assert effects == []
  end

  test "theories.list hands the reader's evidence_limit to the board" do
    {reply, _effects} = body("theories.list", %{"evidence_limit" => 2})

    assert reply["data"]["theories"] |> hd() |> Map.fetch!("opts") =~ "evidence_limit: 2"
  end

  test "a page that fits is the page the board gave, with no truncation keys" do
    {reply, _effects} = body("theories.list", %{})

    assert [_] = reply["data"]["theories"]
    refute Map.has_key?(reply["data"], "theories_truncated")
  end

  test "an oversize page is trimmed to the connection and says how many existed" do
    # Measured live on 2026-12-11: the default list reply was 6,325,355 bytes against a
    # 943,718-byte connection, so the caller got an oversize refusal instead of the board.
    {reply, _effects} = body("theories.list", %{"limit" => "huge"})

    data = reply["data"]

    assert reply["ok"] == true
    assert data["theories_truncated"] == true
    assert data["theories_total"] == 40
    assert length(data["theories"]) < 40
    refute data["theories"] == []

    assert byte_size(Jason.encode!(data)) < 943_718

    # Newest first: the page keeps a contiguous run from the top of the board.
    ids = Enum.map(data["theories"], & &1["id"])
    assert ids == Enum.map(Enum.take(FakeBoard.big_page(40), length(ids)), & &1["id"])
  end
end
