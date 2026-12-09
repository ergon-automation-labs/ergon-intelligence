defmodule BotArmyIntelligence.Ledger.Writers do
  @moduledoc """
  The three ledger writers, and the one condition under which they may run.

  Wrong turns, right turns and friction points used to be written by the bridge,
  into `ergon_claude_bridge`. They are this bot's tables now, in
  `ergon_intelligence` — but the readers here still point at the bridge's
  database until the backlog is copied and the pillar is repointed. Starting the
  writers before that would insert every row twice (the bridge is still
  subscribed to the same `system.*` subjects), in whichever database the Repo
  happened to open.

  So the writers do not start on a flag that someone can set on the wrong day.
  They start **when the bot's own database is the ledger's database** — read
  from the Repo configuration, the same value Poolboy hands to Postgrex. There is
  no state in which this bot writes the ledger into a database it does not own,
  and no release note an operator has to remember: repointing
  `DATABASE_NAME`/`services:bots:intelligence:database_name` to
  `ergon_intelligence` is what turns them on, in the same deploy that moves the
  readers.

  During the changeover both processes write — the bridge into
  `ergon_claude_bridge`, this bot into `ergon_intelligence` — which is the
  expand half of an expand/migrate/contract, and needs no maintenance window.
  """

  require Logger

  alias BotArmyIntelligence.Ledger.{FrictionPointWriter, RightTurnWriter, WrongTurnWriter}

  @database "ergon_intelligence"

  @writers [FrictionPointWriter, WrongTurnWriter, RightTurnWriter]

  @doc "The database this bot must be pointed at before it writes the ledgers."
  @spec database() :: String.t()
  def database, do: @database

  @doc """
  The Repo's configured database, or `nil` when no Repo is configured (the test
  env starts no children on purpose).
  """
  @spec configured_database() :: String.t() | nil
  def configured_database do
    :bot_army_intelligence
    |> Application.get_env(BotArmyIntelligence.Repo, [])
    |> Keyword.get(:database)
  end

  @doc """
  True when this bot's Repo points at the database that owns the ledger tables.

  A missing configuration is `false`, not an error: the test env configures no
  Repo and must not start a subscriber.
  """
  @spec enabled?() :: boolean()
  def enabled?, do: configured_database() == @database

  @doc """
  The supervisor children: the three writers when the database has moved, and
  nothing otherwise.

  The disabled branch logs the database it actually found. "No rows in the
  ledger" is a question someone asks at 2 a.m.; the boot log should already
  answer it.
  """
  @spec children() :: [Supervisor.child_spec() | {module(), term()}]
  def children do
    if enabled?() do
      Logger.info("[Ledger.Writers] writing #{@database} (the ledger's own database)")
      Enum.map(@writers, &{&1, []})
    else
      Logger.info(
        "[Ledger.Writers] not started: this bot's Repo points at " <>
          "#{inspect(configured_database())}, not #{@database}. The bridge still writes the " <>
          "ledgers; they start here when the database moves."
      )

      []
    end
  end
end
