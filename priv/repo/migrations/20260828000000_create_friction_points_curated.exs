defmodule BotArmyIntelligence.Repo.Migrations.CreateFrictionPointsCurated do
  use Ecto.Migration

  def change do
    create table(:friction_points_curated) do
      add(:ts, :string, null: false)
      add(:date, :string)
      add(:friction_class, :string)
      add(:reason, :string)
      add(:who, :string)
      add(:model, :string)
      add(:task_id, :string)
      add(:status, :string)
      add(:lesson, :string)
      timestamps(updated_at: false)
    end

    create(index(:friction_points_curated, [:ts]))
    create(index(:friction_points_curated, [:model]))
  end
end
