defmodule BotArmyIntelligence.Repo.Migrations.RightTurnsEntryToText do
  use Ecto.Migration

  # Right-turn entries routinely exceed 255 chars (full prose sentences from
  # right-turns.md); varchar(255) rejected them with 22001. Prose over schema —
  # the column holds sentences, not codes.
  def change do
    alter table(:right_turns_curated) do
      modify(:entry, :text)
    end
  end
end