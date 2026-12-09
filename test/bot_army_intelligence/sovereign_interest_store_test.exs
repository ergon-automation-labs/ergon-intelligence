defmodule BotArmyIntelligence.SovereignInterestStoreTest.FakeKV do
  @moduledoc false

  def create_bucket(_conn, _bucket, _opts), do: {:ok, %{}}

  def put_value(conn, _bucket, key, body, _opts) do
    Agent.update(conn, &Map.put(&1, key, body))
    :ok
  end

  def contents(conn, _bucket, _opts), do: {:ok, Agent.get(conn, & &1)}
end

defmodule BotArmyIntelligence.SovereignInterestStoreTest.FailingWriteKV do
  @moduledoc false

  def create_bucket(_conn, _bucket, _opts), do: {:ok, %{}}
  def put_value(_conn, _bucket, _key, _body, _opts), do: {:error, :down}
  def contents(_conn, _bucket, _opts), do: {:ok, %{}}
end

defmodule BotArmyIntelligence.SovereignInterestStoreTest.FailingReadKV do
  @moduledoc false

  def create_bucket(_conn, _bucket, _opts), do: {:ok, %{}}
  def put_value(_conn, _bucket, _key, _body, _opts), do: :ok
  def contents(_conn, _bucket, _opts), do: {:error, :down}
end

defmodule BotArmyIntelligence.SovereignInterestStoreTest.MissingBucketKV do
  @moduledoc false

  def create_bucket(_conn, _bucket, _opts), do: {:ok, %{}}
  def put_value(_conn, _bucket, _key, _body, _opts), do: :ok
  def contents(_conn, _bucket, _opts), do: {:error, %{"code" => 404}}
end

defmodule BotArmyIntelligence.SovereignInterestStoreTest do
  use ExUnit.Case, async: true

  @moduletag :core

  alias BotArmyIntelligence.SovereignInterestStore, as: Store
  alias __MODULE__.{FailingReadKV, FailingWriteKV, FakeKV, MissingBucketKV}

  setup do
    {:ok, kv} = Agent.start_link(fn -> %{} end)
    %{kv: kv, opts: fn extra -> Keyword.merge([conn: kv, kv: FakeKV], extra) end}
  end

  test "a vote moves an item's score by its delta and the score is the sum of votes", %{
    opts: opts
  } do
    assert {:ok, 1} = Store.put_vote("task-a", 1, opts.([]))
    assert {:ok, 2} = Store.put_vote("task-a", 1, opts.([]))
    assert {:ok, 1} = Store.put_vote("task-a", -1, opts.([]))
    assert {:ok, 1} = Store.score("task-a", opts.([]))
  end

  test "items are scored independently", %{opts: opts} do
    {:ok, _} = Store.put_vote("task-a", 1, opts.([]))
    {:ok, _} = Store.put_vote("task-b", -1, opts.([]))

    assert {:ok, %{"task-a" => 1, "task-b" => -1, "task-c" => 0}} =
             Store.scores(["task-a", "task-b", "task-c"], opts.([]))
  end

  test "an item with no votes scores zero, and so does a bucket that does not exist yet", %{
    kv: kv
  } do
    assert {:ok, 0} = Store.score("never-voted", conn: kv, kv: MissingBucketKV)
  end

  test "delta must be -1 or +1" do
    for bad <- [0, 2, -2, 1.0, "1"] do
      assert {:error, {:invalid, :delta}} =
               Store.put_vote("task-a", bad, conn: self(), kv: FakeKV)
    end
  end

  test "item ids are short ids of letters, digits, _ and -" do
    assert {:error, {:invalid, :item_id}} =
             Store.put_vote("has space", 1, conn: self(), kv: FakeKV)

    assert {:error, {:invalid, :item_id}} = Store.put_vote("a.b", 1, conn: self(), kv: FakeKV)
    assert {:error, {:invalid, :item_id}} = Store.put_vote("", 1, conn: self(), kv: FakeKV)
    assert {:error, {:invalid, :item_id}} = Store.put_vote(nil, 1, conn: self(), kv: FakeKV)
    assert Store.votable?("task-01_ab")
    refute Store.votable?("has space")
  end

  test "a failed write is an error, never a score that was not stored", %{kv: kv} do
    assert {:error, {:store, :down}} = Store.put_vote("task-a", 1, conn: kv, kv: FailingWriteKV)
  end

  test "a failed read is an error, never a score of zero", %{kv: kv} do
    assert {:error, {:store, :down}} = Store.score("task-a", conn: kv, kv: FailingReadKV)
  end

  test "a corrupt vote row is named, not skipped", %{kv: kv, opts: opts} do
    {:ok, _} = Store.put_vote("task-a", 1, opts.([]))
    Agent.update(kv, &Map.put(&1, "votes.task-a.broken", "{not json"))

    assert {:error, {:corrupt_vote, "votes.task-a.broken"}} = Store.score("task-a", opts.([]))
  end

  test "keys that are not votes are ignored", %{kv: kv, opts: opts} do
    Agent.update(kv, &Map.put(&1, "something.else", "x"))
    {:ok, _} = Store.put_vote("task-a", 1, opts.([]))

    assert {:ok, 1} = Store.score("task-a", opts.([]))
  end

  test "concurrent votes all count, because votes are append-only rows", %{opts: opts} do
    1..50
    |> Enum.map(fn _ -> Task.async(fn -> Store.put_vote("task-a", 1, opts.([])) end) end)
    |> Enum.each(fn task -> assert {:ok, _} = Task.await(task) end)

    assert {:ok, 50} = Store.score("task-a", opts.([]))
  end
end
