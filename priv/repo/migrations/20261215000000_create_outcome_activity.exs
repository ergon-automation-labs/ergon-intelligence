defmodule BotArmyIntelligence.Repo.Migrations.CreateOutcomeActivity do
  @moduledoc """
  The fleet's work rollup: one row per (bot, category, metric, day).

  `Outcomes.emit/5` has published `outcomes.<bot>.<category>` since 2026-05 and nothing
  ever wrote those events down — the subjects are fire-and-forget and the only subscriber
  (GTD's `OutcomesConsumer`) listens to three prefixes no running bot publishes to. So a
  bot that stopped doing work published nothing and looked exactly like a bot with nothing
  to do. This table is the first place the fleet's own record of work survives the moment
  it happened.

  It is a rollup, not a log: `synapse` emits `rule_skipped_cooldown` on every skipped
  decision and `value: 0` marks a failure outcome (`chore_create_failed`), so per-event
  rows would grow without bound and still need counting. The question the census asks is
  "did this bot do anything in the last N days, and did any of it succeed?", which is one
  counter and one failure counter per day.
  """

  use Ecto.Migration

  def change do
    create table(:outcome_activity) do
      add(:bot_name, :string, null: false)
      add(:category, :string, null: false)
      add(:metric_name, :string, null: false)
      add(:day, :date, null: false)
      add(:events, :integer, null: false, default: 0)
      add(:failures, :integer, null: false, default: 0)
      add(:first_at, :utc_datetime, null: false)
      add(:last_at, :utc_datetime, null: false)
      timestamps(type: :utc_datetime)
    end

    create(unique_index(:outcome_activity, [:bot_name, :category, :metric_name, :day]))
    create(index(:outcome_activity, [:last_at]))
    create(index(:outcome_activity, [:bot_name, :last_at]))
  end
end
