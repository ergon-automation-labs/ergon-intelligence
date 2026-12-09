defmodule BotArmyIntelligence.SovereignInterestStore do
  @moduledoc """
  Interest votes for work items: a low-friction priority signal for the Sovereign feed.

  A vote is one row, `votes.<item_id>.<vote_id>`, carrying a delta of `-1` or `+1`. An
  item's score is the sum of its rows. Votes are append-only and never edited or deleted,
  so two votes at the same moment both count: a read-then-write counter in a KV store
  without compare-and-set would silently lose one.

  Errors are returned, never swallowed. A failed write is `{:error, _}`, not a score that
  was never stored; a KV outage is `{:error, _}`, not a score of zero; a corrupt row is
  named, not skipped.

  Default bucket: `SOVEREIGN_INTEREST`. Tests inject `:kv` (a KV-shaped module) and
  `:conn` so no NATS server is needed.
  """

  alias BotArmyLibraryRuntime.{NATS.Connection, Timestamp}
  alias Gnat.Jetstream.API.KV

  @bucket "SOVEREIGN_INTEREST"
  @timeout_ms 5_000
  @item_pattern ~r/^[A-Za-z0-9_-]+$/
  @max_item_bytes 128

  @doc "Record one vote for an item. `delta` is -1 or +1. Returns the item's score after the vote."
  @spec put_vote(String.t(), integer(), keyword()) :: {:ok, integer()} | {:error, term()}
  def put_vote(item_id, delta, opts \\ []) do
    with {:ok, item_id} <- item_id(item_id),
         :ok <- delta(delta),
         {:ok, conn} <- connection(opts),
         vote_id = UUID.uuid4(),
         body = encode(item_id, delta),
         :ok <- put(conn, key(item_id, vote_id), body, opts),
         {:ok, score} <- score(item_id, opts) do
      {:ok, score}
    end
  end

  @doc "Whether an id can carry a vote: a short id of letters, digits, `_` and `-`."
  @spec votable?(term()) :: boolean()
  def votable?(id), do: match?({:ok, _}, item_id(id))

  @doc "The score of one item: the sum of its votes. An item with no votes scores 0."
  @spec score(String.t(), keyword()) :: {:ok, integer()} | {:error, term()}
  def score(item_id, opts \\ []) do
    with {:ok, item_id} <- item_id(item_id),
         {:ok, scores} <- scores([item_id], opts) do
      {:ok, Map.fetch!(scores, item_id)}
    end
  end

  @doc """
  The scores of several items from one read of the bucket. Returns `%{item_id => score}`
  with every requested id present (0 when it has no votes).
  """
  @spec scores([String.t()], keyword()) :: {:ok, %{String.t() => integer()}} | {:error, term()}
  def scores(item_ids, opts \\ []) when is_list(item_ids) do
    with {:ok, item_ids} <- item_ids(item_ids),
         {:ok, conn} <- connection(opts),
         {:ok, rows} <- read(conn, opts),
         {:ok, totals} <- totals(rows, MapSet.new(item_ids)) do
      {:ok, Map.new(item_ids, &{&1, Map.get(totals, &1, 0)})}
    end
  end

  # -- votes ----------------------------------------------------------------

  # Only vote rows count. Anything else in the bucket is not a vote and is ignored.
  defp totals(rows, wanted) do
    rows
    |> Enum.filter(fn {key, _body} -> String.starts_with?(key, "votes.") end)
    |> Enum.reduce_while({:ok, %{}}, fn {key, body}, {:ok, acc} ->
      case decode(body) do
        {:ok, item, delta} ->
          if MapSet.member?(wanted, item),
            do: {:cont, {:ok, Map.update(acc, item, delta, &(&1 + delta))}},
            else: {:cont, {:ok, acc}}

        :error ->
          {:halt, {:error, {:corrupt_vote, key}}}
      end
    end)
  end

  defp decode(body) do
    case Jason.decode(body) do
      {:ok, %{"item_id" => item, "delta" => delta}}
      when is_binary(item) and delta in [-1, 1] ->
        {:ok, item, delta}

      _ ->
        :error
    end
  end

  defp encode(item_id, delta) do
    Jason.encode!(%{
      "item_id" => item_id,
      "delta" => delta,
      "at" => Timestamp.utc_iso8601(DateTime.utc_now())
    })
  end

  defp key(item_id, vote_id), do: "votes.#{item_id}.#{vote_id}"

  # -- validation -----------------------------------------------------------

  defp item_id(value) when is_binary(value) do
    value = String.trim(value)

    if value != "" and byte_size(value) <= @max_item_bytes and Regex.match?(@item_pattern, value),
      do: {:ok, value},
      else: {:error, {:invalid, :item_id}}
  end

  defp item_id(_value), do: {:error, {:invalid, :item_id}}

  defp item_ids(values) do
    Enum.reduce_while(values, {:ok, []}, fn value, {:ok, acc} ->
      case item_id(value) do
        {:ok, id} -> {:cont, {:ok, [id | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, ids} -> {:ok, Enum.reverse(ids)}
      error -> error
    end
  end

  defp delta(delta) when delta in [-1, 1], do: :ok
  defp delta(_delta), do: {:error, {:invalid, :delta}}

  # -- store ----------------------------------------------------------------

  defp connection(opts) do
    case Keyword.get(opts, :conn) do
      nil ->
        try do
          case GenServer.call(Connection, :get_connection, @timeout_ms) do
            {:ok, conn} -> {:ok, conn}
            {:error, reason} -> {:error, {:connection, reason}}
            other -> {:error, {:connection, other}}
          end
        catch
          :exit, reason -> {:error, {:connection, reason}}
        end

      conn ->
        {:ok, conn}
    end
  end

  defp put(conn, key, body, opts) do
    store = Keyword.get(opts, :kv, KV)

    case store.put_value(conn, @bucket, key, body, timeout: @timeout_ms) do
      :ok ->
        :ok

      {:error, reason} ->
        if missing_stream?(reason) do
          _ = store.create_bucket(conn, @bucket, history: 1, storage: :file)

          case store.put_value(conn, @bucket, key, body, timeout: @timeout_ms) do
            :ok -> :ok
            {:error, retry_reason} -> {:error, {:store, retry_reason}}
          end
        else
          {:error, {:store, reason}}
        end
    end
  end

  defp read(conn, opts) do
    store = Keyword.get(opts, :kv, KV)

    case store.contents(conn, @bucket, batch: 250) do
      {:ok, contents} when is_map(contents) ->
        {:ok, Enum.to_list(contents)}

      {:error, reason} ->
        # No bucket yet means nobody has voted: that is an empty board, not a failure.
        if missing_stream?(reason), do: {:ok, []}, else: {:error, {:store, reason}}
    end
  end

  defp missing_stream?(%{"code" => 404}), do: true
  defp missing_stream?(%{"err_code" => 10059}), do: true
  defp missing_stream?(_reason), do: false
end
