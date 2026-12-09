defmodule BotArmyIntelligence.SovereignStore do
  @moduledoc """
  Durable storage for the active Strategic Decree in NATS KV.

  While the Blackboard is a wide board of theories and evidence, the
  SovereignStore holds the single, authoritative "Active Decree"
  that governs the army's current focus.
  """

  alias BotArmyLibraryRuntime.NATS.Connection
  alias Gnat.Jetstream.API.KV

  @bucket "SOVEREIGN_DECREE"
  @key "active"
  @insights_key "top_insights"
  @timeout_ms 5_000

  @doc "Read the active decree."
  @spec get_decree() :: {:ok, map()} | {:error, term()}
  def get_decree(opts \\ []) do
    get_value(@key, opts)
  end

  @doc "Read the top synthesized insights."
  @spec get_top_insights() :: {:ok, list()} | {:error, term()}
  def get_top_insights(opts \\ []) do
    get_value(@insights_key, opts)
  end

  @doc "Write a new active decree."
  @spec set_decree(map()) :: :ok | {:error, term()}
  def set_decree(decree, opts \\ []) do
    put_value(@key, decree, opts)
  end

  @doc "Write the current top insights."
  @spec set_top_insights(list()) :: :ok | {:error, term()}
  def set_top_insights(insights, opts \\ []) do
    put_value(@insights_key, insights, opts)
  end

  defp get_value(key, opts) do
    with {:ok, conn} <- connection(opts) do
      case store(opts).get_value(conn, bucket(opts), key) do
        nil ->
          {:error, :not_found}

        {:error, reason} ->
          if missing_stream?(reason), do: {:error, :not_found}, else: {:error, {:store, reason}}

        body when is_binary(body) ->
          case Jason.decode(body) do
            {:ok, value} -> {:ok, value}
            _ -> {:error, :malformed_value}
          end
      end
    end
  end

  defp put_value(key, value, opts) do
    with {:ok, conn} <- connection(opts) do
      body = Jason.encode!(value)
      store = store(opts)

      case store.put_value(conn, bucket(opts), key, body, timeout: @timeout_ms) do
        :ok ->
          :ok

        {:error, first_reason} ->
          # Attempt to create bucket if it doesn't exist
          _ = store.create_bucket(conn, bucket(opts), history: 5, storage: :file)

          case store.put_value(conn, bucket(opts), key, body, timeout: @timeout_ms) do
            :ok -> :ok
            {:error, reason} -> {:error, {:store, reason || first_reason}}
          end
      end
    end
  end

  defp bucket(opts) do
    Keyword.get(opts, :bucket) ||
      Application.get_env(:bot_army_intelligence, :sovereign_decree_bucket) ||
      @bucket
  end

  defp store(opts), do: Keyword.get(opts, :kv, KV)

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

  defp missing_stream?(%{"code" => 404}), do: true
  defp missing_stream?(%{"err_code" => 10059}), do: true
  defp missing_stream?(_reason), do: false
end
