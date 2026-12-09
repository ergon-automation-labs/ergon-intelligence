defmodule BotArmyIntelligence.NudgeStore do
  @moduledoc """
  Durable storage for the latest Sovereign Nudges.
  """

  alias BotArmyLibraryRuntime.NATS.Connection
  alias Gnat.Jetstream.API.KV

  @bucket "SOVEREIGN_NUDGES"
  @timeout_ms 5_000

  def put_nudge(nudge) do
    with {:ok, conn} <- connection() do
      body = Jason.encode!(nudge)

      case KV.put_value(conn, @bucket, "latest", body, timeout: @timeout_ms) do
        :ok ->
          :ok

        {:error, first_reason} ->
          # Attempt to create bucket if it doesn't exist
          _ = KV.create_bucket(conn, @bucket, history: 5, storage: :file)

          case KV.put_value(conn, @bucket, "latest", body, timeout: @timeout_ms) do
            :ok -> :ok
            {:error, reason} -> {:error, {:store, reason || first_reason}}
          end
      end
    end
  end

  def get_latest_nudge do
    with {:ok, conn} <- connection() do
      case KV.get_value(conn, @bucket, "latest") do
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

  @doc """
  Remove the latest nudge.

  `del_value/3` was never part of Gnat's KV API — the call raised
  `UndefinedFunctionError` the one time it ran, and dialyzer said so only after the
  module moved into a bot whose gate is clean. `delete_key/4` is the tombstone the
  API does offer.
  """
  def clear_nudge do
    with {:ok, conn} <- connection() do
      case KV.delete_key(conn, @bucket, "latest", timeout: @timeout_ms) do
        :ok -> :ok
        {:error, reason} -> {:error, {:store, reason}}
      end
    end
  end

  defp connection do
    try do
      case GenServer.call(Connection, :get_connection, @timeout_ms) do
        {:ok, conn} -> {:ok, conn}
        {:error, reason} -> {:error, {:connection, reason}}
        other -> {:error, {:connection, other}}
      end
    catch
      :exit, reason -> {:error, {:connection, reason}}
    end
  end

  defp missing_stream?(%{"code" => 404}), do: true
  defp missing_stream?(%{"err_code" => 10059}), do: true
  defp missing_stream?(_reason), do: false
end
