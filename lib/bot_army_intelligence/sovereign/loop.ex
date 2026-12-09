defmodule BotArmyIntelligence.Sovereign.Loop do
  @moduledoc """
  The Sovereign Loop periodically triggers the Sovereign evaluation.
  """

  use GenServer

  require Logger

  alias BotArmyIntelligence.Sovereign

  @interval :timer.hours(12)

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  def trigger_now do
    GenServer.cast(__MODULE__, :evaluate)
  end

  @impl true
  def init(_opts) do
    schedule_evaluation()
    {:ok, %{}, {:continue, :evaluate}}
  end

  @impl true
  def handle_continue(:evaluate, state) do
    {:noreply, evaluate(state)}
  end

  @impl true
  def handle_cast(:evaluate, state) do
    {:noreply, evaluate(state)}
  end

  @impl true
  def handle_info(:evaluate, state) do
    schedule_evaluation()
    {:noreply, evaluate(state)}
  end

  defp evaluate(state) do
    case Sovereign.evaluate() do
      {:keep, _decree} ->
        :ok

      {:update, _decree} ->
        :ok

      {:error, reason} ->
        Logger.error("[Sovereign.Loop] Evaluation failed: #{inspect(reason)}")
    end

    state
  end

  defp schedule_evaluation do
    Process.send_after(self(), :evaluate, @interval)
  end
end
