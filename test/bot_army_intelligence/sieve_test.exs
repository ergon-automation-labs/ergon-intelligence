defmodule BotArmyIntelligence.SieveTest.Board do
  @moduledoc """
  A board that answers classification without a broker, and records what it was asked to
  promote. `promote/2` can be told to refuse, so the gate's refusal path is assertable.

  Registered by name rather than returned by pid because the gate takes a *module*: the
  store is one module behind the doors, and a test should swap no more than that.
  """

  use Agent

  def start(theories, opts \\ []) do
    Agent.start_link(
      fn -> %{theories: theories, promotions: [], refuse: Keyword.get(opts, :refuse)} end,
      name: __MODULE__
    )
  end

  def stop do
    case Process.whereis(__MODULE__) do
      nil -> :ok
      _pid -> Agent.stop(__MODULE__)
    end
  catch
    :exit, _reason -> :ok
  end

  def list_theories(_opts), do: Agent.get(__MODULE__, &{:ok, &1.theories})

  def promote(theory_id, attrs, _opts \\ []) do
    Agent.get_and_update(__MODULE__, fn state ->
      case state.refuse do
        nil ->
          promotion = Map.put(attrs, "theory_id", theory_id)
          {{:ok, promotion}, %{state | promotions: [promotion | state.promotions]}}

        reason ->
          {{:error, reason}, state}
      end
    end)
  end

  def promotions, do: Agent.get(__MODULE__, & &1.promotions)
end

defmodule BotArmyIntelligence.SieveTest do
  use ExUnit.Case, async: false

  @moduletag :core

  alias BotArmyIntelligence.Sieve
  alias BotArmyIntelligence.SieveTest.Board

  @now ~U[2026-12-10 18:00:00Z]

  defp hours_ago(hours) do
    @now |> DateTime.add(-hours * 3_600, :second) |> DateTime.to_iso8601()
  end

  defp support(hours), do: %{"stance" => "support", "created_at" => hours_ago(hours)}
  defp refutation(hours), do: %{"stance" => "refute", "created_at" => hours_ago(hours)}

  defp claim(id, evidence, opts \\ []) do
    %{
      "id" => id,
      "kind" => "theory",
      "statement" => "a claim worth counting",
      "closed" => Keyword.get(opts, :closed, false),
      "metadata" => %{"falsified_if" => "the rows stop saying so"},
      "evidence" => evidence,
      "promotions" => Keyword.get(opts, :promotions, [])
    }
  end

  describe "the ladder" do
    test "recurrence, not severity, picks the level" do
      assert Sieve.tier(0) == "low"
      assert Sieve.tier(2) == "low"
      assert Sieve.tier(3) == "medium"
      assert Sieve.tier(4) == "medium"
      assert Sieve.tier(5) == "high"
      assert Sieve.tier(40) == "high"
    end

    test "a level is a rise only when it is higher, and low buys nothing at all" do
      assert Sieve.rise?("medium", nil)
      assert Sieve.rise?("medium", "low")
      assert Sieve.rise?("high", "medium")

      refute Sieve.rise?("medium", "medium")
      refute Sieve.rise?("medium", "high")
      refute Sieve.rise?("low", nil)
      refute Sieve.rise?("low", "low")
    end
  end

  describe "counting hits" do
    test "only support rows inside the window count" do
      rows = [
        support(1),
        support(24),
        support(24 * 6),
        support(24 * 9),
        refutation(1),
        %{"stance" => "context", "created_at" => hours_ago(1)},
        %{"stance" => "support"},
        %{"stance" => "support", "created_at" => "yesterday"}
      ]

      assert Sieve.hits(rows, now: @now) == 3
    end

    test "a bucket cannot be classified into a claim" do
      refute Sieve.claim?(%{"id" => "rss_ai_stream", "evidence" => [support(1)]})

      assert Sieve.claim?(%{
               "id" => "claim-rss_ai_stream-abc",
               "metadata" => %{"falsified_if" => "the series ends"}
             })

      assert Sieve.claim?(%{"id" => "t", "falsified_if" => "measured false"})
    end

    test "the classification names the window it used" do
      sieve = Sieve.classify([support(1), support(2), support(3)], now: @now)

      assert sieve == %{"tier" => "medium", "hits" => 3, "window_days" => 7}
    end
  end

  describe "a pass" do
    setup do
      on_exit(&Board.stop/0)
      :ok
    end

    test "promotes the claim whose corroborations crossed the line, and nothing else" do
      theories = [
        # A bucket: rows there are volume, not corroboration.
        %{
          "id" => "rss_ai_stream",
          "kind" => "theory",
          "evidence" => Enum.map(1..8, &support/1),
          "promotions" => []
        },
        claim("claim-a", [support(1), support(2), support(3)]),
        claim("claim-b", [support(1), support(2)])
      ]

      {:ok, _} = Board.start(theories)
      {:ok, promotions} = Sieve.pass(board: Board, now: @now)

      assert [promotion] = promotions
      assert promotion["theory_id"] == "claim-a"
      assert promotion["tier"] == "medium"
      assert promotion["hits"] == 3
      assert promotion["by"] == "sieve"
      assert promotion["id"] == "sieve-claim-a-medium"
      assert promotion["reason"] =~ "3 corroborating rows inside 7 days"
      assert promotion["scope"] == ["fleet"]
    end

    test "a claim already at its level is not promoted twice" do
      theory =
        claim("claim-a", Enum.map(1..4, &support/1),
          promotions: [%{"id" => "sieve-claim-a-medium", "tier" => "medium"}]
        )

      {:ok, _} = Board.start([theory])
      assert {:ok, []} = Sieve.pass(board: Board, now: @now)
      assert Board.promotions() == []
    end

    test "a higher level still promotes once the count reaches it" do
      theory =
        claim("claim-a", Enum.map(1..5, &support/1),
          promotions: [%{"id" => "sieve-claim-a-medium", "tier" => "medium"}]
        )

      {:ok, _} = Board.start([theory])
      {:ok, [promotion]} = Sieve.pass(board: Board, now: @now)

      assert promotion["tier"] == "high"
      assert promotion["id"] == "sieve-claim-a-high"
    end

    test "a closed claim is left alone" do
      {:ok, _} = Board.start([claim("claim-a", Enum.map(1..4, &support/1), closed: true)])
      assert {:ok, []} = Sieve.pass(board: Board, now: @now)
    end

    test "a board that refuses the promotion is not an error for the pass" do
      theory = claim("claim-a", Enum.map(1..4, &support/1))
      {:ok, _} = Board.start([theory], refuse: {:not_supported, "contested"})

      assert {:ok, []} = Sieve.pass(board: Board, now: @now)
    end
  end

  describe "the loop" do
    setup do
      on_exit(&Board.stop/0)
      :ok
    end

    test "survives a pass that raises, and keeps its tick" do
      {:ok, pid} =
        Sieve.Loop.start_link(pass: fn -> raise "board on fire" end, offset: :timer.hours(1))

      Sieve.Loop.trigger_now()
      assert %{interval: _} = :sys.get_state(pid)
      assert Process.alive?(pid)
    end

    test "every pass is followed by an interrupt sweep" do
      {:ok, _} = Board.start([claim("claim-a", [support(1), support(2), support(3)])])
      test_pid = self()

      {:ok, pid} =
        Sieve.Loop.start_link(
          pass: fn -> Sieve.pass(board: Board, now: @now) end,
          interrupt: fn ->
            send(test_pid, :swept)
            %{high: 0, sent: [], already_sent: [], failed: []}
          end,
          offset: :timer.hours(1)
        )

      Sieve.Loop.trigger_now()
      assert_receive :swept, 1_000
      assert %{interval: _} = :sys.get_state(pid)
    end

    test "a sweep that raises does not take the loop down" do
      {:ok, _} = Board.start([])

      {:ok, pid} =
        Sieve.Loop.start_link(
          pass: fn -> Sieve.pass(board: Board, now: @now) end,
          interrupt: fn -> raise "channel on fire" end,
          offset: :timer.hours(1)
        )

      Sieve.Loop.trigger_now()
      _ = :sys.get_state(pid)
      assert Process.alive?(pid)
    end

    test "a manual pass promotes through the store" do
      {:ok, _} = Board.start([claim("claim-a", [support(1), support(2), support(3)])])

      {:ok, pid} =
        Sieve.Loop.start_link(
          pass: fn -> Sieve.pass(board: Board, now: @now) end,
          offset: :timer.hours(1)
        )

      Sieve.Loop.trigger_now()
      _ = :sys.get_state(pid)

      assert [%{"theory_id" => "claim-a", "tier" => "medium"}] = Board.promotions()
    end
  end
end
