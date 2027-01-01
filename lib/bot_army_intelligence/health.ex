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
  is watched too — a bot with no consumer is a subject nobody answers — and so is the
  stream's subscriber, which holds the window five of those doors read. The subject list is
  the consumer's (`subjects/0`), so the door and the fleet registry cannot disagree.
  """

  use GenServer

  alias BotArmyIntelligence.NATS.Consumer
  alias BotArmyIntelligence.SessionSubscription
  alias BotArmyLibraryRuntime.Health.Responder

  @version Mix.Project.config()[:version]

  @doc "The name the responder answers to, and the one `verify-bot-nats` derives."
  def bot_name, do: "intelligence"

  @doc """
  The responder's options. Public so a test can hold the name and watched set.

  `health_check` is the one check the runtime cannot make for us: it asks the process that
  answers doors whether it can still answer one. `processes` only asks whether a pid is
  alive, and this bot spent ninety minutes on 2027-01-01 being exactly that.
  """
  def opts do
    [
      bot_name: bot_name(),
      version: @version,
      process_names: [Consumer, SessionSubscription],
      repo: BotArmyIntelligence.Repo,
      health_check: BotArmyIntelligence.Health.Doors
    ]
  end

  def start_link(_opts) do
    with {:ok, pid} <- Responder.start_link(opts()) do
      # The subjects door answers from the same list the fleet registry gets. Without this
      # it answered `{"data":[],"ok":true}` — a door that always says "nothing" is one
      # monitors learn to ignore (measured 2026-12-08: the bridge, synapse, dispatcher,
      # llm, trading_strategy and this bot all answered `{"data":[],"ok":true}`).
      Responder.register_subjects(Consumer.subjects())
      {:ok, pid}
    end
  end

  @impl true
  def init(state), do: {:ok, state}
end
