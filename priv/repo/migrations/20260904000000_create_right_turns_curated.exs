defmodule BotArmyIntelligence.Repo.Migrations.CreateRightTurnsCurated do
  use Ecto.Migration

  def change do
    create table(:right_turns_curated) do
      add(:ts, :string, null: false)
      add(:date, :string)
      add(:who, :string)
      add(:entry, :string)
      add(:model, :string)
      add(:task_id, :string)
      add(:source, :string)
      timestamps(updated_at: false)
    end

    create(index(:right_turns_curated, [:ts]))
    create(index(:right_turns_curated, [:model]))
    create(index(:right_turns_curated, [:who]))
  end
end