defmodule BotArmyIntelligence.Repo.Migrations.AddCandidateColumnsToFrictionPointsCurated do
  @moduledoc """
  friction_point_logger has written :candidate_id and :trigger since its
  candidate-pool integration, but the table never got the columns — every
  insert failed with 42703 and the row was dropped (friction_points_curated
  stayed frozen at the pre-logger backfill; Prevented stayed 0).
  """

  use Ecto.Migration

  def up do
    alter table(:friction_points_curated) do
      add(:candidate_id, :string)
      add(:trigger, :string)
    end

    create(index(:friction_points_curated, [:candidate_id]))
  end

  def down do
    drop(index(:friction_points_curated, [:candidate_id]))

    alter table(:friction_points_curated) do
      remove(:candidate_id)
      remove(:trigger)
    end
  end
end