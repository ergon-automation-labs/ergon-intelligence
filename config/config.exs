import Config

# Compile-time defaults are the dev broker on purpose: a default must never be
# production. Salt pins NATS_PORT=4222 for the deployed instance and
# runtime.exs re-reads it on boot.
config :bot_army_library_runtime, :nats, servers: [{"localhost", 4223}]

config :bot_army_intelligence, ecto_repos: [BotArmyIntelligence.Repo]

# Per-environment overrides. test.exs is what keeps the suite hermetic: it turns
# off the Repo, the PulsePublisher and the NATS consumer. The import lives here,
# not in each file, because a missing import is silent — the test build ran with
# the dev defaults until 2026-12-08 and opened a Postgres pool with no :database.
import_config "#{config_env()}.exs"
