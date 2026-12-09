defmodule BotArmyIntelligence.Release do
  @moduledoc """
  Release tasks for the intelligence bot.

  Run from Salt before the bot starts, against the bot's own database:

      /opt/ergon/releases/intelligence_bot/bin/intelligence_bot eval \
        'BotArmyIntelligence.Release.migrate()'

  Why this bot owns its schema: the three operator ledgers (wrong turns, right
  turns, friction points) used to be tables in `ergon_claude_bridge`, written by
  the bridge because the bridge was the always-on process. It no longer is —
  `BotArmyIntelligence.Ledger` reads them, `BotArmyIntelligence.Ledger.Writers`
  will write them, and the bridge reaches them through
  `bridge.nexus.intelligence.*`. A bot that reads a database it does not create
  is a bot whose schema can drift under it (measured: the `candidate_id` and
  `trigger` columns were written by the friction logger for months before a
  migration existed, so every insert failed with 42703 and the rows were
  dropped). So the migrations live here, with the writers.

  The database name is `ergon_intelligence`. The bridge keeps
  `ergon_claude_bridge` for its own tables (`jobs`, `ledger_marks`,
  `heartbeats`) until each of those moves on its own terms.
  """

  alias BotArmyLibraryRuntime.Ecto.MigrationRunner

  @app :bot_army_intelligence

  def migrate do
    MigrationRunner.run(repo_module: BotArmyIntelligence.Repo, app_module: @app)
  end

  def rollback(repo, version) do
    {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :down, to: version))
  end
end
