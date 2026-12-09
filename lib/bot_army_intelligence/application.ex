defmodule BotArmyIntelligence.Application do
  @moduledoc """
  Intelligence Bot application supervisor.

  Follows bot army pattern with environment-aware startup:
  - Repo, PulsePublisher and the NATS consumer are skipped when `start_children` is false
    (`config/test.exs` sets it; tests inject fakes and need no broker)
  - PulsePublisher sends `system.health` liveness every 30s and rich `bot.<service>.pulse` every 30 minutes

  The gate is read at runtime rather than compiled in (`@env Mix.env()`), because a
  literal `@env == :test` is a constant to dialyzer: it folds the comparison and reports
  the test branch as dead code in every build that is not the test build.

  Observability: see `PulsePublisher` — fleet UIs keyed on Synapse hydration should use `system.health` freshness (90s), not pulse interval alone.
  """

  use Application

  @impl true
  def start(_type, _args) do
    # Note: BotArmyLibraryRuntime.Telemetry and BotArmyLibraryRuntime.NATS.Connection are started
    # by bot_army_runtime automatically — do not add them here.

    children =
      []
      |> maybe_add_repo()
      |> maybe_add_pulse_publisher()
      |> maybe_add_workers()
      |> maybe_add_health()

    opts = [strategy: :one_for_one, name: BotArmyIntelligence.Supervisor]
    Supervisor.start_link(children, opts)
  end

  defp maybe_add_repo(children) do
    if start_children?() do
      [{BotArmyIntelligence.Repo, []} | children]
    else
      children
    end
  end

  defp maybe_add_pulse_publisher(children) do
    if start_children?() do
      [{BotArmyIntelligence.PulsePublisher, []} | children]
    else
      children
    end
  end

  # The stream's subscriber comes up before the consumer that answers doors about it:
  # `neural.stream.recent` and `neural.subscriptions` read this process's window, and a
  # door that answers `{:unavailable, ...}` during boot is a door monitors learn to skip.
  defp maybe_add_workers(children) do
    if start_children?() do
      [
        {BotArmyIntelligence.NATS.Consumer, []},
        {BotArmyIntelligence.SessionSubscription, []}
        | children
      ]
    else
      children
    end
  end

  # The deploy gate asks `bot.intelligence.health`; without this door a clean deploy is
  # reported as a failure to run.
  defp maybe_add_health(children) do
    if start_children?() do
      [{BotArmyIntelligence.Health, []} | children]
    else
      children
    end
  end

  defp start_children?, do: Application.get_env(:bot_army_intelligence, :start_children, true)
end
