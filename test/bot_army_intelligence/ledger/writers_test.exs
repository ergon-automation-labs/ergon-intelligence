defmodule BotArmyIntelligence.Ledger.WritersTest do
  use ExUnit.Case
  @moduletag :core

  import ExUnit.CaptureLog

  alias BotArmyIntelligence.Ledger.{
    FrictionPointWriter,
    RightTurnWriter,
    Writers,
    WrongTurnWriter
  }

  @repo BotArmyIntelligence.Repo
  @app :bot_army_intelligence

  setup do
    original = Application.get_env(@app, @repo)
    on_exit(fn -> restore(original) end)
    :ok
  end

  defp restore(nil), do: Application.delete_env(@app, @repo)
  defp restore(config), do: Application.put_env(@app, @repo, config)

  defp point_at(database), do: Application.put_env(@app, @repo, database: database)

  test "the writers stay off when no Repo is configured (the test env)" do
    Application.delete_env(@app, @repo)

    refute Writers.enabled?()
    assert Writers.children() == []
  end

  test "the writers stay off while the Repo points at the bridge's database" do
    # This is the state the bot is in until the backlog is copied: the bridge
    # still writes `ergon_claude_bridge`, and two writers into one table would
    # insert every row twice.
    point_at("ergon_claude_bridge")

    refute Writers.enabled?()
    assert Writers.children() == []
  end

  test "the writers start when the Repo points at the ledger's own database" do
    point_at(Writers.database())

    assert Writers.enabled?()

    assert Writers.children() == [
             {FrictionPointWriter, []},
             {WrongTurnWriter, []},
             {RightTurnWriter, []}
           ]
  end

  test "a database whose name merely starts the same is not the ledger's database" do
    # Vacuity guard: `enabled?/0` must compare names, not prefixes, or a
    # `_staging` clone would turn the production writers on.
    for database <- ["ergon_intelligence_staging", "ergon_intelligence_dev", "ERGON_INTELLIGENCE"] do
      point_at(database)
      refute Writers.enabled?(), "#{database} must not count as the ledger's database"
    end
  end

  test "the disabled branch says which database it found, so 'no rows' has an answer" do
    point_at("ergon_claude_bridge")

    log = capture_log(fn -> assert Writers.children() == [] end)

    assert log =~ "not started"
    assert log =~ "ergon_claude_bridge"
    assert log =~ Writers.database()
  end

  test "the enabled branch names the database it writes" do
    point_at(Writers.database())

    log = capture_log(fn -> Writers.children() end)

    assert log =~ "writing ergon_intelligence"
  end

  test "the ledger's database is the one the migrations create" do
    # The name appears in three places: this constant, the pillar's
    # `database_name`, and whatever the operator types. The migrations cannot
    # name a database, but the release task runs against the Repo's config — so
    # the constant and the migrations must ship together.
    #
    # The count is a tripwire, not a fact about the ledger: a migration that lands
    # without this line failing is a migration nobody decided on. The sixth is
    # `create_outcome_activity` (2026-12-15), the fleet's work rollup — it lives
    # here because the release task runs against this Repo, not because it is a
    # ledger table — and its `add_refusals` follow-up the same afternoon, which
    # split a caller's refused request out of the bot's failure count.
    migrations = Path.wildcard("priv/repo/migrations/*.exs")
    assert length(migrations) == 7
    assert Enum.any?(migrations, &String.contains?(&1, "create_outcome_activity"))
    assert Enum.any?(migrations, &String.contains?(&1, "add_refusals_to_outcome_activity"))
    assert Writers.database() == "ergon_intelligence"
  end
end
