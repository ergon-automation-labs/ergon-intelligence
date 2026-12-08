Application.ensure_all_started(:mox)

ExUnit.configure(exclude: [:integration, :load, :nats_live])

ExUnit.start()

# Define Mox mocks for external dependencies
Mox.defmock(HTTPClientMock, for: BotArmyIntelligence.HTTPClient)

# Ecto sandbox only when the application starts its children (i.e. there is a database
# to talk to). Asking for the sandbox starts the repo pool, and a pool with no `:database`
# answers with a Postgrex error in the middle of an otherwise hermetic run.
if Application.get_env(:bot_army_intelligence, :start_children, true) do
  try do
    Ecto.Adapters.SQL.Sandbox.mode(BotArmyIntelligence.Repo, :manual)
  rescue
    _ -> :ok
  end
end
