defmodule BotArmyIntelligence.Health do
  @moduledoc """
  `bot.intelligence.health` — the fleet's standard liveness door.

  The deploy gate knocks on `bot.<name>.health` and treats a silent subject as a failed
  deploy: `make verify-bot-nats BOT=intelligence` had nothing to ask, so v0.1.8 applied
  cleanly and was still reported as `state: failed, verified_running: false`. A gate whose
  red is not evidence teaches an operator to skip the gate, so the answering side grew the
  door.

  The responder is the runtime's: NATS, named-process liveness, the release version, and
  `database` because this bot genuinely needs Postgres for the three ledgers. The consumer
  is watched too — a bot with no consumer is a subject nobody answers.
  """

  use GenServer

  alias BotArmyLibraryRuntime.Health.Responder

  @version Mix.Project.config()[:version]

  @doc "The name the responder answers to, and the one `verify-bot-nats` derives."
  def bot_name, do: "intelligence"

  @doc "The responder's options. Public so a test can hold the name and watched set."
  def opts do
    [
      bot_name: bot_name(),
      version: @version,
      process_names: [BotArmyIntelligence.NATS.Consumer],
      repo: BotArmyIntelligence.Repo
    ]
  end

  def start_link(_opts), do: Responder.start_link(opts())

  @impl true
  def init(state), do: {:ok, state}
end
