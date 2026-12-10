defmodule BotArmyIntelligence.Sieve.InterruptTest.FakeKV do
  @moduledoc false

  def create_bucket(_conn, _bucket, _opts), do: {:ok, %{}}

  def put_value(conn, _bucket, key, body, _opts) do
    Agent.update(conn, &Map.put(&1, key, body))
    :ok
  end

  def get_value(conn, _bucket, key), do: Agent.get(conn, &Map.get(&1, key))

  def contents(conn, _bucket, _opts), do: {:ok, Agent.get(conn, & &1)}
end

defmodule BotArmyIntelligence.Sieve.InterruptTest.FailingKV do
  @moduledoc false

  def create_bucket(_conn, _bucket, _opts), do: {:error, :down}
  def put_value(_conn, _bucket, _key, _body, _opts), do: {:error, :down}
  def get_value(_conn, _bucket, _key), do: {:error, :down}
  def contents(_conn, _bucket, _opts), do: {:error, :down}
end

defmodule BotArmyIntelligence.Sieve.InterruptTest do
  use ExUnit.Case, async: true

  @moduletag :core

  alias BotArmyIntelligence.Blackboard
  alias BotArmyIntelligence.Sieve.Interrupt
  alias BotArmyIntelligence.Sieve.InterruptTest.{FailingKV, FakeKV}

  @now ~U[2026-12-10 12:00:00Z]

  setup do
    {:ok, kv} = Agent.start_link(fn -> %{} end)
    %{kv: kv}
  end

  # A high promotion on the board, written through the real store path so the row has the
  # shape the gate writes.
  defp promote_high(kv, tier, hits, id \\ "sieve-claim-a-high") do
    {:ok, _} =
      Blackboard.post_theory(%{"id" => "claim-a", "statement" => "the bus is quiet"}, opts(kv))

    {:ok, _} =
      Blackboard.support("claim-a", %{"id" => "e1", "summary" => "it held"}, opts(kv))

    {:ok, promotion} =
      Blackboard.promote(
        "claim-a",
        %{
          "id" => id,
          "by" => "sieve",
          "scope" => ["fleet"],
          "reason" => "recurrence",
          "tier" => tier,
          "hits" => hits
        },
        opts(kv)
      )

    promotion
  end

  defp opts(kv, extra \\ []), do: Keyword.merge([conn: kv, kv: FakeKV, now: @now], extra)

  defp collector do
    agent = :ets.new(:pages, [:public, :bag])
    publish = fn subject, body -> :ets.insert(agent, {subject, body}) && {:ok, subject} end
    {agent, publish}
  end

  defp pages(agent) do
    :ets.tab2list(agent)
    |> Enum.map(fn {subject, body} -> {subject, body} end)
    |> Enum.sort_by(fn {_subject, body} -> body["title"] end)
  end

  describe "a high promotion pages once" do
    test "the page carries the row's own tier and hits", %{kv: kv} do
      promote_high(kv, "high", 5)
      {agent, publish} = collector()

      report = Interrupt.sweep(opts(kv, publish: publish))

      assert report.high == 1
      assert [%{id: "sieve-claim-a-high", tier: "high", hits: 5}] = report.sent
      assert [{subject, body}] = pages(agent)
      assert subject == "notification.route.request"
      assert body["urgency"] == "high"
      assert body["title"] == "sieve-claim-a-high"
      assert body["promotion"]["tier"] == "high"
      assert body["promotion"]["hits"] == 5
      assert body["text"] =~ "[sieve high] 5 hits in 7d"
      assert body["text"] =~ "the bus is quiet"
    end

    test "the level travels from the row, never re-derived", %{kv: kv} do
      # A row whose hits are below Sieve's high threshold still says high: the gate
      # decided, and this module is not a second gate.
      promote_high(kv, "high", 2)
      {agent, publish} = collector()

      _ = Interrupt.sweep(opts(kv, publish: publish))

      assert [{_, body}] = pages(agent)
      assert body["promotion"]["hits"] == 2
      assert body["text"] =~ "2 hits in 7d"
    end

    test "the delivery is recorded as a row of its own", %{kv: kv} do
      promote_high(kv, "high", 5)
      {_agent, publish} = collector()

      _ = Interrupt.sweep(opts(kv, publish: publish))

      assert {:ok, record} = Blackboard.get_interrupt("sieve-claim-a-high", opts(kv))
      assert record["status"] == "sent"
      assert record["subject"] == "notification.route.request"
      assert record["tier"] == "high"
      assert record["hits"] == 5
    end

    test "a restart re-pages nothing, because the store says it was sent", %{kv: kv} do
      promote_high(kv, "high", 5)
      {_agent, publish} = collector()

      _ = Interrupt.sweep(opts(kv, publish: publish))

      # A fresh sweep, as a restarted bot would do: no memory, only the store.
      {agent2, publish2} = collector()
      report = Interrupt.sweep(opts(kv, publish: publish2))

      assert report.already_sent == [%{id: "sieve-claim-a-high", tier: "high", hits: 5}]
      assert report.sent == []
      assert pages(agent2) == []
    end

    test "medium and low promotions are not pages", %{kv: kv} do
      promote_high(kv, "medium", 4)
      {agent, publish} = collector()

      report = Interrupt.sweep(opts(kv, publish: publish))

      assert report.high == 0
      assert report.sent == []
      assert pages(agent) == []
    end
  end

  describe "unavailable is not quiet" do
    test "a publish that fails is reported, not swallowed", %{kv: kv} do
      promote_high(kv, "high", 5)

      report = Interrupt.sweep(opts(kv, publish: fn _subject, _body -> {:error, :timeout} end))

      assert [%{id: "sieve-claim-a-high", reason: ":timeout"}] = report.failed
      assert report.sent == []

      assert {:ok, record} = Blackboard.get_interrupt("sieve-claim-a-high", opts(kv))
      assert record["status"] == "failed"
    end

    test "a failed page is retried by the next sweep", %{kv: kv} do
      promote_high(kv, "high", 5)
      _ = Interrupt.sweep(opts(kv, publish: fn _s, _b -> {:error, :timeout} end))

      {agent, publish} = collector()
      report = Interrupt.sweep(opts(kv, publish: publish))

      assert [%{id: "sieve-claim-a-high"}] = report.sent
      assert [_] = pages(agent)

      assert {:ok, %{"status" => "sent"}} =
               Blackboard.get_interrupt("sieve-claim-a-high", opts(kv))
    end

    test "an unreadable board is named unavailable, not zero", %{kv: kv} do
      report = Interrupt.sweep(conn: kv, kv: FailingKV)

      assert report.high == nil
      assert report.unavailable =~ "down"
    end
  end
end
