defmodule BotArmyIntelligence.Repo.Migrations.AddRefusalsToOutcomeActivity do
  @moduledoc """
  A refusal is not a failure: split `refusals` out of `failures`.

  The fleet spells both the same way on the wire — `value: 0` — so the first version of
  this table counted a caller's empty body as the bot's bad day. Measured on the table's
  first afternoon (2026-12-15), `fitness/workout/workout_log_invalid` stood at 22 events
  and 22 failures while every one of them was a request that named no `workout_type`:
  the bot never tried to log a workout, so nothing of the bot's failed. The same shape is
  in `chore/task/chore_create_invalid` and in `terrain`'s session refusals.

  Only the metric's name separates the two. `*_invalid` / `*_refused` / `*_rejected` /
  `*_denied` say the request was bad; `*_failed` / `*_error` / `*_timeout` say the bot
  tried and could not. The backfill moves the rows that are already wrong, so the live
  history says what happened rather than what the first schema guessed — a failure
  counter that is 22 too high is not a rounding error, it is the axis calling a working
  bot broken.
  """

  use Ecto.Migration

  @refusal_suffixes ["_invalid", "_refused", "_rejected", "_denied"]

  @refusal_clause Enum.map_join(@refusal_suffixes, " OR ", &"metric_name LIKE '%#{&1}'")

  def up do
    alter table(:outcome_activity) do
      add(:refusals, :integer, null: false, default: 0)
    end

    execute("""
    UPDATE outcome_activity
    SET refusals = failures, failures = 0
    WHERE (#{@refusal_clause})
    """)
  end

  def down do
    execute("""
    UPDATE outcome_activity
    SET failures = failures + refusals
    WHERE refusals > 0
    """)

    alter table(:outcome_activity) do
      remove(:refusals)
    end
  end
end
