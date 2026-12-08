import Config

if config_env() != :test do
  # Runtime configuration — evaluated on boot, so the env that launchd/Salt sets
  # is what the bot actually uses.
  nats_host = System.get_env("NATS_HOST", "localhost")
  nats_port = String.to_integer(System.get_env("NATS_PORT", "4223"))

  config :bot_army_library_runtime, :nats, servers: [{nats_host, nats_port}]

  # The ledgers this bot collects (wrong turns, right turns, friction points)
  # are rows in the fleet Postgres, not entries on the board. The bridge keeps
  # answering `bridge.{wrong_turns,right_turns,friction_points}.list` and
  # forwards here, so existing callers see no change.
  db_config =
    BotArmyLibraryRuntime.Ecto.RuntimeDbConfig.resolve("BOT_ARMY_INTELLIGENCE",
      database: "ergon_intelligence",
      port: 30006
    )

  config :bot_army_intelligence,
         BotArmyIntelligence.Repo,
         Keyword.merge(
           Keyword.put(
             db_config,
             :pool_size,
             BotArmyLibraryRuntime.Ecto.RuntimeDbConfig.pool_size("BOT_ARMY_INTELLIGENCE", 10)
           ),
           ssl: false
         )
end
