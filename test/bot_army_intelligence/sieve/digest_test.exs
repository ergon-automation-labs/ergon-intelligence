defmodule BotArmyIntelligence.Sieve.DigestTest.TwoLevelBoard do
  @moduledoc """
  A store that answers with whatever promotion rows it was handed, so the digest's
  splitting, ordering and trimming are testable without a bucket.
  """

  use Agent

  def start(rows) do
    Agent.start(fn -> %{rows: rows, asked: nil} end, name: __MODULE__)
  end

  def stop do
    case Process.whereis(__MODULE__) do
      nil -> :ok
      _pid -> Agent.stop(__MODULE__)
    end
  catch
    :exit, _reason -> :ok
  end

  def list_promotions(opts) do
    Agent.get_and_update(__MODULE__, fn state ->
      # The digest is expected to ask the store for a floor and a window, not to filter
      # a full read in memory: that is the difference between 4 rows and 943 KB.
      {{:ok, state.rows}, %{state | asked: opts}}
    end)
  end

  def asked, do: Agent.get(__MODULE__, & &1.asked)
end

defmodule BotArmyIntelligence.Sieve.DigestTest do
  use ExUnit.Case, async: false

  @moduletag :core

  alias BotArmyIntelligence.Sieve.Digest
  alias BotArmyIntelligence.Sieve.DigestTest.TwoLevelBoard

  @now ~U[2026-12-10 18:00:00Z]

  defp row(tier, hits, opts \\ []) do
    %{
      "id" => "sieve-#{Keyword.get(opts, :id, "t")}-#{tier}",
      "kind" => "promotion",
      "theory_id" => Keyword.get(opts, :id, "t"),
      "tier" => tier,
      "hits" => hits,
      "by" => "sieve",
      "statement" => Keyword.get(opts, :statement, "a claim worth counting"),
      "created_at" => Keyword.get(opts, :at, "2026-12-10T17:00:00Z")
    }
  end

  setup do
    on_exit(&TwoLevelBoard.stop/0)
    :ok
  end

  test "high comes first, and each level keeps its own count" do
    {:ok, _} =
      TwoLevelBoard.start([
        row("medium", 4, id: "m1"),
        row("high", 5, id: "h1"),
        row("medium", 3, id: "m2")
      ])

    assert {:ok, digest} = Digest.build(board: TwoLevelBoard, now: @now)

    assert digest["counts"] == %{"high" => 1, "medium" => 2, "total" => 3}
    assert Enum.map(digest["high"], & &1["theory_id"]) == ["h1"]
    assert Enum.map(digest["medium"], & &1["theory_id"]) == ["m1", "m2"]
    assert digest["truncated"] == false
  end

  test "the window is named, and the store is asked for it rather than filtered afterwards" do
    {:ok, _} = TwoLevelBoard.start([row("medium", 3)])

    assert {:ok, digest} = Digest.build(board: TwoLevelBoard, now: @now)

    assert digest["window_hours"] == 24.0
    assert digest["since"] == "2026-12-09T18:00:00Z"

    asked = TwoLevelBoard.asked()
    assert asked[:min_tier] == "medium"
    assert asked[:since] == "2026-12-09T18:00:00Z"
  end

  test "an explicit since wins, and the reported window follows it" do
    {:ok, _} = TwoLevelBoard.start([])

    assert {:ok, digest} =
             Digest.build(board: TwoLevelBoard, now: @now, since: "2026-12-08T18:00:00Z")

    assert digest["window_hours"] == 48.0
    assert digest["since"] == "2026-12-08T18:00:00Z"
  end

  test "nothing promoted is an answer with the thresholds that would fill it" do
    {:ok, _} = TwoLevelBoard.start([])

    assert {:ok, digest} = Digest.build(board: TwoLevelBoard, now: @now)

    assert digest["counts"] == %{"high" => 0, "medium" => 0, "total" => 0}
    assert digest["high"] == []
    assert digest["medium"] == []
    assert digest["needs"] == %{"medium_hits" => 3, "high_hits" => 5, "window_days" => 7}
  end

  test "a long statement is trimmed to a line, and the theory id survives the trim" do
    long = String.duplicate("the fleet keeps saying the same thing. ", 20)
    {:ok, _} = TwoLevelBoard.start([row("medium", 3, id: "long", statement: long)])

    assert {:ok, digest} = Digest.build(board: TwoLevelBoard, now: @now)
    assert [line] = digest["medium"]

    assert String.length(line["summary"]) == 181
    assert String.ends_with?(line["summary"], "…")
    assert line["theory_id"] == "long"
    assert line["promotion_id"] == "sieve-long-medium"
  end

  test "a hand promotion without a tier reads as medium, not as nothing" do
    hand = %{
      "id" => "p1",
      "theory_id" => "t1",
      "by" => "abby",
      "statement" => "a human judged this worth writing down",
      "created_at" => "2026-12-10T17:00:00Z"
    }

    {:ok, _} = TwoLevelBoard.start([hand])

    assert {:ok, digest} = Digest.build(board: TwoLevelBoard, now: @now)
    assert [line] = digest["medium"]
    assert line["tier"] == "medium"
  end

  test "the limit truncates and says so" do
    {:ok, _} = TwoLevelBoard.start(Enum.map(1..5, &row("medium", 3, id: "m#{&1}")))

    assert {:ok, digest} = Digest.build(board: TwoLevelBoard, now: @now, limit: 2)

    assert digest["counts"]["total"] == 5
    assert length(digest["medium"]) == 2
    assert digest["truncated"] == true
  end

  test "a nil window from a JSON body falls back to the default instead of raising" do
    # `Keyword.get(opts, :window_hours, 24)` returns nil when the key is present and nil,
    # which is exactly what a door hands over for an absent request field.
    {:ok, _} = TwoLevelBoard.start([])

    assert {:ok, digest} =
             Digest.build(board: TwoLevelBoard, now: @now, window_hours: nil, limit: nil)

    assert digest["window_hours"] == 24.0
  end

  test "a bad since is refused, not silently replaced by the default" do
    {:ok, _} = TwoLevelBoard.start([])

    assert {:error, {:invalid, :since}} =
             Digest.build(board: TwoLevelBoard, now: @now, since: "yesterday")
  end

  test "the store failing is an error, not an empty digest" do
    defmodule DownBoard do
      def list_promotions(_opts), do: {:error, :no_connection}
    end

    assert {:error, :no_connection} = Digest.build(board: DownBoard, now: @now)
  end
end
