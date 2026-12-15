defmodule BotArmyIntelligence.Application do
  @moduledoc """
  Intelligence Bot application supervisor.

  Two kinds of child live here and they are not the same thing:

    * the **doors** — `NATS.Consumer` answers `bridge.nexus.intelligence.*` and
      `bridge.nexus.neural.*`, `Health` answers the deploy gate, `SessionSubscription`
      holds the window five neural doors read.
    * the **loops** — `Analyst.Loop`, `Falsifier.Loop` (two lanes), `Linker.Loop`,
      `Sovereign.Loop` and `Sovereign.Watchdog` think on a timer and call models.
      They used to run inside the bridge, which made a model call and a task update
      the same process's problem.

  `children/0` is public and the test env starts nothing (`start_children` is false
  in `config/test.exs`), for the same reason the bridge published its list after
  `bridge.chat` stayed down: a test that only inspects a running tree in `:test` can
  never notice a child that was never added.

  The gate is read at runtime rather than compiled in (`@env Mix.env()`), because a
  literal `@env == :test` is a constant to dialyzer: it folds the comparison and
  reports the test branch as dead code in every build that is not the test build.

  Observability: see `PulsePublisher` — fleet UIs keyed on Synapse hydration should
  use `system.health` freshness (90s), not pulse interval alone.
  """

  use Application

  alias BotArmyIntelligence.{
    ActivityRecorder,
    Analyst,
    Falsifier,
    Gate,
    Governor,
    Linker,
    Policy,
    Sieve,
    Sovereign,
    StreamReader,
    Surprise
  }

  @impl true
  def start(_type, _args) do
    # Note: BotArmyLibraryRuntime.Telemetry and BotArmyLibraryRuntime.NATS.Connection are started
    # by bot_army_runtime automatically — do not add them here.

    children = if start_children?(), do: children(), else: []

    with {:ok, sup} <- Supervisor.start_link(children, supervisor_opts()) do
      # One cheap gate question, off the boot path: it proves the configured Clef
      # `where` is one the llm bot holds. Advisory — a failure is logged, never fatal.
      if start_children?(), do: Gate.verify_async()
      {:ok, sup}
    end
  end

  @doc """
  The supervision tree as deployed.

  Order is the boot order, and three of the positions are load-bearing:

    * `Task.Supervisor`s before the loops that spawn into them — a `Falsifier.Loop`
      tick without `Falsify.Supervisor` fails at the first candidate, not at boot.
    * `Governor` and `Policy` before the doors and loops that ask them.
    * `SessionSubscription` before `NATS.Consumer`, so the five neural doors never
      answer `{:unavailable, ...}` on their first request.
    * The ledger writers last, and only when the Repo owns the ledger's database.
  """
  def children do
    base = [
      {BotArmyIntelligence.Repo, []},
      {BotArmyIntelligence.PulsePublisher, []},
      {Task.Supervisor, name: BotArmyIntelligence.TaskSupervisor, max_children: 32},
      {Task.Supervisor, name: BotArmyIntelligence.FalsifySupervisor, max_children: 2},
      {Governor, []},
      {Policy, []},
      {Analyst.Loop, []},
      # A stream is a bucket, not a claim: the Analyst can only ask "does this evidence change
      # what the theory says" of something that asserts, and no bucket does. The reader states a
      # claim from a group of rows, so the rest of the pipeline has something to work on.
      {StreamReader.Loop, []},
      # The missing wake: evidence that surprises a theory asks the Analyst for
      # one insight now instead of waiting six hours for the timer.
      {Surprise, []},
      {Falsifier.Loop, [lane: :claims]},
      {Falsifier.Loop,
       [
         name: BotArmyIntelligence.Falsifier.FeedLoop,
         lane: :feed,
         provider: "local_ollama",
         timeout_ms: :timer.minutes(5),
         offset: :timer.hours(4) + :timer.minutes(30)
       ]},
      # The other half of the resolver: a theory with no evidence and no parent can never be
      # selected by the Falsifier, so something has to give it a window. It writes `context` rows,
      # which cannot move standing; `apply: false` turns it back into a planner.
      {Linker.Loop, [apply: true, max: 3]},
      {Sovereign.Loop, []},
      {Sovereign.Watchdog, []},
      # The gate's clock: recurrence (3 corroborations in a week) promotes a claim to the
      # digest tier, five interrupts. Without this the rule existed and nothing counted.
      {Sieve.Loop, []},
      # Before the doors, and before anything that emits: the recorder is the fleet's only
      # memory of `outcomes.*`, and an event published while it is still connecting is gone.
      {ActivityRecorder, []},
      {BotArmyIntelligence.SessionSubscription, []},
      {BotArmyIntelligence.NATS.Consumer, []},
      {BotArmyIntelligence.Health, []}
    ]

    # Last, and conditional: the ledger writers start only when this bot's Repo
    # points at the ledger's own database. See `Ledger.Writers` for why that is a
    # runtime answer rather than a flag.
    base ++ BotArmyIntelligence.Ledger.Writers.children()
  end

  @doc """
  The supervisor options as deployed.

  The default restart intensity (3 restarts in 5s) is the wrong shape for a tree
  whose loops call models over the network: one provider outage that bounces four
  loops inside the same second spends the whole budget and takes the *application*
  down. A loop restarting is the supervisor working, not a runaway; 50 in 10s is
  above any real burst and still catches a genuinely hot child.
  """
  def supervisor_opts do
    [
      strategy: :one_for_one,
      name: BotArmyIntelligence.Supervisor,
      max_restarts: 50,
      max_seconds: 10
    ]
  end

  defp start_children?, do: Application.get_env(:bot_army_intelligence, :start_children, true)
end
