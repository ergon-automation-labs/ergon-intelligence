import Config

# Compile-time defaults are the dev broker on purpose: a default must never be
# production. Salt pins NATS_PORT=4222 for the deployed instance and
# runtime.exs re-reads it on boot.
config :bot_army_library_runtime, :nats, servers: [{"localhost", 4223}]

config :bot_army_intelligence, ecto_repos: [BotArmyIntelligence.Repo]
