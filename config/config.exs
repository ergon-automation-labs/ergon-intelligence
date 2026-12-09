import Config

# Compile-time defaults are the dev broker on purpose: a default must never be
# production. Salt pins NATS_PORT=4222 for the deployed instance and
# runtime.exs re-reads it on boot.
config :bot_army_library_runtime, :nats, servers: [{"localhost", 4223}]

config :bot_army_intelligence, ecto_repos: [BotArmyIntelligence.Repo]

# Inter-bot relay capability, moved here with `Relay`. Every subject still passes
# Agency classification; execution actions need an approval. Keep this list to
# subjects this bot is allowed to ask on behalf of an agent.
config :bot_army_intelligence,
  intelligence_relay_allowlist: [
    "gtd.task.*",
    "gtd.project.*",
    "gtd.goal.*",
    "bridge.task.*",
    "bridge.project.*"
  ],
  # Principal-bearing calls are governed by `Policy`. Legacy callers that send no
  # principal keep the Agency-only path until this is true.
  intelligence_policy_require_principal: false,
  # One high-risk class needs a principal even while the global switch is off.
  # Reads keep the legacy path; a write to GTD does not.
  intelligence_policy_required_actions: ["gtd.task.update"],
  # Durable revocation/freeze events live here; budgets stay in local ETS.
  intelligence_policy_bucket: "INTELLIGENCE_POLICY"

# Per-environment overrides. test.exs is what keeps the suite hermetic: it turns
# off the Repo, the PulsePublisher and the NATS consumer. The import lives here,
# not in each file, because a missing import is silent — the test build ran with
# the dev defaults until 2026-12-08 and opened a Postgres pool with no :database.
import_config "#{config_env()}.exs"
