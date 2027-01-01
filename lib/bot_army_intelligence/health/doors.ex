defmodule BotArmyIntelligence.Health.Doors do
  @moduledoc """
  The health check that asks a caller's question instead of a supervisor's.

  `processes: :ok` was true of a bot that answered nothing. On 2027-01-01 this consumer was
  alive with a short mailbox and every door on the bot was silent for ninety minutes: the
  process was parked inside a dependency's bare `receive`, so it could not take a call,
  could not see `{:nats, :connected}` to re-subscribe, and could not even be inspected with
  `:sys.get_state/2`. The runtime's liveness check asks `Process.alive?/1` — the one
  question that was still true — and `make verify-bot-nats` knocked on
  `bot.intelligence.health`, which is answered by the neighbour process that was fine.

  So this asks what a caller asks: can the process that answers doors answer one? A plain
  `GenServer.call` with a deadline is the cheapest thing a free mailbox can do and the one
  thing a parked one cannot. `{:degraded, …}` rather than `:unhealthy` because the process
  is up and the bot is not serving — the pair of facts an operator needs is "running" and
  "not answering", and a single word for both would hide one of them.
  """

  alias BotArmyIntelligence.NATS.Consumer

  @ping_timeout 5_000

  # A deadline is a measurement, and a test needs a short one. Nothing in the fleet sets
  # this; the default is the shipped answer.
  defp ping_timeout do
    Application.get_env(:bot_army_intelligence, :door_ping_timeout_ms, @ping_timeout)
  end

  @doc "`:ok` when the consumer answered its own mailbox, `{:degraded, reason}` when it did not."
  @spec check() :: :ok | {:degraded, String.t()}
  def check do
    timeout = ping_timeout()

    try do
      case GenServer.call(Consumer, :ping, timeout) do
        {:ok, %{doors: _doors}} ->
          :ok

        other ->
          {:degraded, "the consumer answered #{inspect(other)} to its own ping"}
      end
    catch
      :exit, reason ->
        {:degraded,
         "the consumer did not answer its mailbox within #{timeout} ms " <>
           "(#{inspect(reason)}), so every door on this bot is silent"}
    end
  end
end
