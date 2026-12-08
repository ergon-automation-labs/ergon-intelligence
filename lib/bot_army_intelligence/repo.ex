defmodule BotArmyIntelligence.Repo do
  @moduledoc """
  The fleet Postgres connection, for the operator ledgers this bot collects.

  Wrong turns, right turns and friction points are rows in Postgres, not claims
  on the board: they record what happened, they are not waiting to be weighed.
  They live here because the same reading (collective memory) needs them, and
  because this bot already owns the board that those readings are posted to.

  The bridge still answers `bridge.wrong_turns.list`, `bridge.right_turns.list`
  and `bridge.friction_points.list` and forwards them here, so every existing
  caller keeps the same subject.
  """

  use Ecto.Repo,
    otp_app: :bot_army_intelligence,
    adapter: Ecto.Adapters.Postgres
end
