defmodule BotArmyIntelligence.Repo.Migrations.CreateWrongTurnsTables do
  use Ecto.Migration

  def change do
    create table(:wrong_turns_raw) do
      add(:timestamp, :string, null: false)
      add(:model, :string)
      add(:mistake, :string, null: false)
      add(:tool, :string)
      add(:file, :string)
      add(:command, :string)
      add(:exit_code, :string)
      # created_at is added by default
      timestamps(updated_at: false)
    end

    create(index(:wrong_turns_raw, [:timestamp]))
    create(index(:wrong_turns_raw, [:model]))

    create table(:wrong_turns_curated) do
      add(:ts, :string, null: false)
      add(:date, :string)
      add(:error_class, :string)
      add(:reason, :string)
      add(:who, :string)
      add(:model, :string)
      add(:task_id, :string)
      add(:status, :string)
      add(:lesson, :string)
      timestamps(updated_at: false)
    end

    create(index(:wrong_turns_curated, [:ts]))
    create(index(:wrong_turns_curated, [:model]))
  end
end
