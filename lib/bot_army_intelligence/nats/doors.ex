defmodule BotArmyIntelligence.NATS.Doors do
  @moduledoc """
  The intelligence doors that used to be answered inside `bot_army_claude_bridge`.

  The public names are unchanged (`bridge.nexus.intelligence.*`) and so are the reply
  shapes and the error sentences, because callers and monitors parse them. What changed
  is which process answers — and, for the six doors the bridge used to call in-process
  (`war_room`, `decree`, the three sovereign responders, `intelligence_responder`), that
  the bridge is now a client like everyone else.

  `answer/3` returns `{reply_body, effects}` instead of publishing, the same shape
  `Board.answer/3` already returns. A door that cannot be called without a NATS
  connection is a door that can only be tested through one; the consumer publishes.

  `board_falsify` is the exception: its model call runs in a `Task` so the consumer
  keeps answering other subjects, so the consumer owns the spawn and calls
  `falsify/1` + `falsify_reply/1` here.
  """

  alias BotArmyIntelligence.{
    Activity,
    ActivityRecorder,
    Agency,
    CognitiveRedundancy,
    Decision,
    DecisionAudit,
    DecisionLedger,
    FalsifyDoor,
    Governor,
    LinkDoor,
    NudgeStore,
    Policy,
    Relay,
    ShadowRouter,
    SovereignInterestStore,
    SovereignStore,
    Synapse,
    ThinkingRegistry
  }

  alias BotArmyLibraryRuntime.NATS.Reply

  @prefix "bridge.nexus.intelligence."

  @doors [
    %{
      name: :dream_trigger,
      subject: @prefix <> "dream.trigger",
      description:
        "Trigger the Imagination-Driven Dream system to synthesize a novel architectural shift",
      read: true
    },
    %{
      name: :activity_summary,
      subject: @prefix <> "activity.summary",
      description:
        "What the fleet did: per-bot outcome counts, failures and last-seen over a window",
      read: true
    },
    %{
      name: :shadow_plan,
      subject: @prefix <> "shadow.plan",
      description: "Describe a `.canary` subject route and its live-proof promotion gate",
      read: true
    },
    %{
      name: :shadow_promote,
      subject: @prefix <> "shadow.promote",
      description: "Gate canary promotion on a successful live-proof result",
      read: false
    },
    %{
      name: :thinking_record,
      subject: @prefix <> "thinking.record",
      description: "Append one agent reasoning-chain entry to the Thinking Registry audit log",
      read: false
    },
    %{
      name: :thinking_list,
      subject: @prefix <> "thinking.list",
      description: "Read a bounded window of the Thinking Registry audit log",
      read: true
    },
    %{
      name: :board_link,
      subject: @prefix <> "blackboard.link",
      description:
        "Plan vocabulary links between theories; posts context rows only when apply is true",
      read: false
    },
    %{
      name: :board_falsify,
      subject: @prefix <> "blackboard.falsify",
      description:
        "Dry-run the Falsifier on one theory: verdict, cited row, model; posts nothing",
      read: true
    },
    %{
      name: :relay_request,
      subject: @prefix <> "relay.request",
      description: "Make an allow-listed, Agency-gated inter-bot request",
      read: false
    },
    %{
      name: :governor_open,
      subject: @prefix <> "governor.open",
      description: "Open a signed TTL ticket for a multi-hop agent trace",
      read: false
    },
    %{
      name: :governor_check,
      subject: @prefix <> "governor.check",
      description: "Verify a governor ticket for a subject without advancing it",
      read: true
    },
    %{
      name: :governor_status,
      subject: @prefix <> "governor.status",
      description: "List open governor traces without payloads",
      read: true
    },
    %{
      name: :policy_status,
      subject: @prefix <> "policy.status",
      description: "Read governed-action usage, active revocations, and recent policy events",
      read: true
    },
    %{
      name: :policy_revoke,
      subject: @prefix <> "policy.revoke",
      description: "Revoke a principal or freeze one trace for new governed actions",
      read: false
    },
    %{
      name: :policy_lift,
      subject: @prefix <> "policy.lift",
      description: "Lift a local principal revocation or trace freeze",
      read: false
    },
    %{
      name: :analyst_trigger,
      subject: @prefix <> "analyst.trigger",
      description: "Trigger an immediate analysis pass of the blackboard",
      read: true
    },
    %{
      name: :stream_claim,
      subject: @prefix <> "stream.claim",
      description:
        "Trigger a stream read: state one claim from a group of a stream's newest evidence",
      read: true
    },
    %{
      name: :decision_record,
      subject: @prefix <> "decision.record",
      description: "Record a strategic decision and the outcome it expects",
      read: false
    },
    %{
      name: :decision_outcome,
      subject: @prefix <> "decision.outcome",
      description: "Append a held, reversed, or inconclusive observation to a decision",
      read: false
    },
    %{
      name: :decision_get,
      subject: @prefix <> "decision.get",
      description: "Read one decision with its outcomes and computed status",
      read: true
    },
    %{
      name: :decision_list,
      subject: @prefix <> "decision.list",
      description: "List decisions newest first with their computed status",
      read: true
    },
    %{
      name: :decision_pending,
      subject: @prefix <> "decision.pending",
      description: "List open decisions still due for review",
      read: true
    },
    %{
      name: :decision_audit,
      subject: @prefix <> "decision.audit",
      description: "Measure decision closure, first-move follow-through, and rejection reasons",
      read: true
    },
    %{
      name: :council_plan,
      subject: @prefix <> "council.plan",
      description: "Build a multi-seat council plan without calling a model",
      read: true
    },
    %{
      name: :council_run,
      subject: @prefix <> "council.run",
      description: "Ask every council seat, then synthesize agreements and blind spots",
      read: true
    },
    %{
      name: :synapse_plan,
      subject: @prefix <> "synapse.plan",
      description: "Match a signal to a declarative action and render its payload",
      read: true
    },
    %{
      name: :synapse_fire,
      subject: @prefix <> "synapse.fire",
      description:
        "Execute a matched synapse through Relay (allow-list + Agency gate still apply)",
      read: false
    },
    %{
      name: :agency_check,
      subject: @prefix <> "agency.check",
      description: "Classify an action and require approval before execution",
      read: true
    },
    # The six doors the bridge used to call in-process. They are doors rather than
    # direct reads because two implementations of one store is the failure this move
    # was made to stop paying for: the bridge read `Decision` and `SovereignStore` as a
    # library while the bot wrote them as processes.
    %{
      name: :decision_review,
      subject: @prefix <> "decision.review",
      description: "The one decision due for review now, as a card for the War Room",
      read: true
    },
    %{
      name: :decision_query,
      subject: @prefix <> "decision.query",
      description: "Ask the decision model one structured question and get its JSON verdict",
      read: false
    },
    %{
      name: :agency_verify,
      subject: @prefix <> "agency.verify",
      description: "Classify one action as synthesis or execution through the Agency model",
      read: false
    },
    %{
      name: :decree_state,
      subject: @prefix <> "decree.state",
      description: "The active decree, its top insights, and the latest nudge in one read",
      read: true
    },
    %{
      name: :interest_votable,
      subject: @prefix <> "interest.votable",
      description: "Which of these items can take votes, and their current scores",
      read: true
    },
    %{
      name: :interest_vote,
      subject: @prefix <> "interest.vote",
      description: "Record one up or down vote on an item",
      read: false
    }
  ]

  @doc "The doors, with their public subject, registry description, and read-or-write shape."
  def doors, do: @doors

  @doc "Door names, in registry order."
  def names, do: Enum.map(@doors, & &1.name)

  @doc """
  The subjects this module answers.

  Built from the same list the fleet registry gets: a door a monitor knocks on and a
  door the registry advertises must not be able to disagree about what is served.
  """
  def subjects do
    Enum.map(@doors, & &1.subject)
  end

  @doc "The door a public subject names, or `nil` when it is not one of these."
  def name_for(subject) do
    Enum.find_value(@doors, fn door -> if door.subject == subject, do: door.name end)
  end

  # How long a door may take before `NATS.Consumer` answers `:timeout` for it. Absent
  # means the read budget (8 s), which is right for a ledger query and wrong for the door that
  # runs a model: eight seconds killed the dream while it was still working and told the caller
  # it had timed out (2026-12-19). Eight minutes is the 300 s model turn, the millisecond
  # picture request that replaced the inline render, and the slack a busy fleet needs. The
  # picture used to be rendered inside this door and the deadline was sized for that; the
  # picture is queued now, so the only wait left is the model's, and each inner budget names
  # itself so a timeout that arrives is not ambiguous about which step spent it.
  @deadlines %{dream_trigger: 480_000}

  @doc "How long this door may run before the consumer answers for it."
  def deadline_ms(name), do: Map.get(@deadlines, name)

  @doc "Whether answering this subject should publish a read receipt."
  def read?(subject) do
    Enum.any?(@doors, fn door -> door.subject == subject and door.read end)
  end

  @doc "The registry description for a door name."
  def description(name) do
    case Enum.find(@doors, fn door -> door.name == name end) do
      nil -> nil
      door -> door.description
    end
  end

  @doc """
  Answer one door. Returns `{reply_body, effects}`.

  `effects` is a list of `{:publish, subject, payload}` — the same vocabulary
  `Board.answer/3` uses, so the consumer publishes both kinds the same way.
  """
  def answer(:dream_trigger, _params, _opts) do
    case BotArmyIntelligence.Dreamer.dream() do
      {:ok, outcome} ->
        {Reply.ok(Map.put(outcome, "status", "dreamed")), []}

      {:error, reason} ->
        {Reply.error("The Dreamer failed: #{inspect(reason)}", :internal), []}
    end
  end

  def answer(:activity_summary, params, _opts) do
    case Activity.summary(hours: params["hours"]) do
      {:ok, report} ->
        # The listener's own health rides beside the rollup: "no events" and "nobody was
        # listening" produce identical rows, and only the recorder can tell them apart.
        {Reply.ok(Map.put(report, "recorder", ActivityRecorder.status())), []}

      {:error, reason} ->
        {Reply.error(
           "The activity rollup could not be read: #{inspect(reason)}",
           :activity_read_failed
         ), []}
    end
  end

  def answer(:shadow_plan, params, _opts) do
    case ShadowRouter.plan(params["subject"], manifest: params["manifest"]) do
      {:ok, plan} ->
        {Reply.ok(plan), []}

      {:error, reason} ->
        {Reply.error(
           "The canary plan could not be built: #{inspect(reason)}",
           :validation_error
         ), []}
    end
  end

  def answer(:shadow_promote, params, _opts) do
    case ShadowRouter.promote(
           params["subject"],
           params["proof"],
           manifest: params["manifest"]
         ) do
      {:ok, promotion} ->
        {Reply.ok(promotion), []}

      {:error, reason} ->
        {Reply.error("The canary was not promoted: #{inspect(reason)}", :validation_error), []}
    end
  end

  def answer(:thinking_record, params, _opts) do
    # `path` is not a caller's to choose: the registry file is the host's business and a
    # remote caller naming a path would be writing wherever it liked.
    case ThinkingRegistry.record(Map.delete(params, "path")) do
      {:ok, entry} ->
        {Reply.ok(%{"entry" => entry}), []}

      {:error, reason} ->
        {Reply.error("The thought was not recorded: #{inspect(reason)}", :validation_error), []}
    end
  end

  def answer(:thinking_list, params, _opts) do
    {Reply.ok(%{"entries" => ThinkingRegistry.list(Map.delete(params, "path"))}), []}
  end

  # A link is one board read and at most a handful of writes: no model, no Task. The
  # reply says what was planned and whether anything was written, because those are
  # different answers.
  def answer(:board_link, params, _opts) do
    case Application.get_env(:bot_army_intelligence, :link_fn) do
      nil -> LinkDoor.run(params)
      link_fn -> LinkDoor.run(params, link_fn)
    end
    |> reply_blackboard("link")
  end

  def answer(:board_falsify, _params, _opts) do
    {Reply.error("blackboard.falsify answers from a Task; it has no synchronous body", :internal),
     []}
  end

  def answer(:relay_request, params, _opts) do
    with {:ok, ticket} <- relay_ticket(params["ticket"]) do
      Relay.request(
        params["subject"],
        params["payload"] || %{},
        approval: params["approval"],
        timeout_ms: params["timeout_ms"],
        principal: params["principal"],
        trace_id: params["trace_id"],
        ticket: ticket
      )
      |> case do
        {:ok, answer} ->
          {Reply.ok(answer), []}

        {:refused, reason} ->
          {Reply.error("Relay refused this request: #{inspect(reason)}", :validation_error), []}

        {:error, reason} ->
          {Reply.error("Relay failed: #{inspect(reason)}", :upstream_error), []}
      end
    else
      {:refused, {:governor_unavailable, reason}} ->
        {Reply.error("Governor unavailable: #{inspect(reason)}", :upstream_error), []}

      {:refused, reason} ->
        {Reply.error("Relay refused this request: #{inspect(reason)}", :validation_error), []}
    end
  end

  def answer(:governor_open, params, _opts) do
    Governor.open(
      ttl_ms: params["ttl_ms"],
      trace_id: params["trace_id"],
      origin: params["origin"] || "intelligence.governor.open"
    )
    |> reply_governor()
  end

  def answer(:governor_check, params, _opts) do
    Governor.check(params["ticket"], params["subject"])
    |> reply_governor()
  end

  def answer(:governor_status, _params, _opts) do
    Governor.status()
    |> reply_governor()
  end

  def answer(:policy_status, _params, _opts) do
    Policy.status()
    |> reply_policy()
  end

  def answer(:policy_revoke, params, _opts) do
    Policy.revoke(
      params["subject"],
      trace_id: params["trace_id"],
      by: params["by"],
      reason: params["reason"],
      ttl_ms: params["ttl_ms"],
      expires_at: params["expires_at"]
    )
    |> reply_policy()
  end

  def answer(:policy_lift, params, _opts) do
    Policy.lift(
      params["subject"],
      trace_id: params["trace_id"],
      by: params["by"],
      reason: params["reason"]
    )
    |> reply_policy()
  end

  def answer(:analyst_trigger, _params, _opts) do
    GenServer.cast(BotArmyIntelligence.Analyst.Loop, :trigger_now)
    {Reply.ok(%{"status" => "triggered", "message" => "Analyst loop triggered."}), []}
  end

  def answer(:stream_claim, _params, _opts) do
    GenServer.cast(BotArmyIntelligence.StreamReader.Loop, :trigger_now)

    {Reply.ok(%{"status" => "triggered", "message" => "Stream read triggered."}), []}
  end

  def answer(:decision_record, params, _opts) do
    DecisionLedger.record(params)
    |> reply_decision("decision")
  end

  def answer(:decision_outcome, params, _opts) do
    opts =
      [
        id: params["id"],
        note: params["note"],
        followed: params["followed"],
        rejection_reason: params["rejection_reason"],
        evidence: params["evidence"],
        observed_at: params["observed_at"],
        recorded_by: params["recorded_by"],
        metadata: params["metadata"]
      ]
      |> Enum.reject(fn {_key, value} -> is_nil(value) end)

    DecisionLedger.observe(params["decision_id"], params["stance"], opts)
    |> reply_decision("outcome")
  end

  def answer(:decision_get, params, _opts) do
    DecisionLedger.get(params["id"] || params["decision_id"])
    |> reply_decision("decision")
  end

  def answer(:decision_list, params, _opts) do
    DecisionLedger.list(limit: params["limit"])
    |> reply_decision("decisions")
  end

  def answer(:decision_pending, _params, _opts) do
    DecisionLedger.pending()
    |> reply_decision("decisions")
  end

  def answer(:decision_audit, _params, _opts) do
    DecisionAudit.report()
    |> reply_decision("audit")
  end

  def answer(:council_plan, params, _opts) do
    case CognitiveRedundancy.plan(params) do
      {:ok, plan} ->
        {Reply.ok(plan), []}

      {:error, reason} ->
        {Reply.error("Council could not plan: #{inspect(reason)}", :invalid_request), []}
    end
  end

  def answer(:council_run, params, _opts) do
    case CognitiveRedundancy.run(params) do
      {:ok, report} ->
        {Reply.ok(report), []}

      {:error, {:council_failed, responses}} ->
        {Reply.error(
           "Every council seat failed: #{inspect(Enum.map(responses, & &1["reason"]))}",
           :upstream_error
         ), []}

      {:error, reason} ->
        {Reply.error("Council did not run: #{inspect(reason)}", :invalid_request), []}
    end
  end

  def answer(:synapse_plan, params, _opts) do
    case Synapse.plan(params["synapse"], params["signal"]) do
      {:ok, plan} ->
        {Reply.ok(plan), []}

      {:error, reason} ->
        {Reply.error("Synapse could not plan: #{inspect(reason)}", :validation_error), []}
    end
  end

  def answer(:synapse_fire, params, _opts) do
    with {:ok, ticket} <- relay_ticket(params["ticket"]) do
      Synapse.fire(
        params["synapse"],
        params["signal"],
        approval: params["approval"],
        timeout_ms: params["timeout_ms"],
        principal: params["principal"],
        trace_id: params["trace_id"],
        ticket: ticket
      )
      |> case do
        {:ok, answer} ->
          {Reply.ok(answer), []}

        {:refused, reason} ->
          {Reply.error("Synapse refused: #{inspect(reason)}", :validation_error), []}

        {:error, reason} ->
          {Reply.error("Synapse failed: #{inspect(reason)}", :upstream_error), []}
      end
    else
      {:refused, {:governor_unavailable, reason}} ->
        {Reply.error("Governor unavailable: #{inspect(reason)}", :upstream_error), []}

      {:refused, reason} ->
        {Reply.error("Synapse refused: #{inspect(reason)}", :validation_error), []}
    end
  end

  # No principal is still a policy decision: an action in `required_actions` must be
  # refused, not silently handed to Agency.
  def answer(:agency_check, params, _opts) do
    principal =
      case params["principal"] do
        token when is_binary(token) and token != "" -> token
        _ -> nil
      end

    case Policy.authorize(principal, Map.drop(params, ["principal"])) do
      {:ok, verdict} ->
        {Reply.ok(%{"verdict" => verdict}), []}

      {:refused, reason} ->
        {Reply.error("Agency refused this action: #{inspect(reason)}", :validation_error), []}

      {:error, reason} ->
        {Reply.error(
           "Agency could not classify this action: #{inspect(reason)}",
           :validation_error
         ), []}
    end
  end

  def answer(:decision_review, params, _opts) do
    opts = if is_binary(params["now"]), do: [now: params["now"]], else: []
    {Reply.ok(%{"review" => DecisionLedger.review_card(opts)}), []}
  end

  def answer(:decision_query, params, _opts) do
    case Decision.query(params["prompt"]) do
      {:ok, response} ->
        {Reply.ok(%{"response" => response}), []}

      {:error, reason} ->
        {Reply.error("Decision query failed: #{inspect(reason)}", :upstream_error), []}
    end
  end

  # `Agency.verify_intent/2` reads atom keys, and an atom is not what JSON carries: the
  # door converts once, here, rather than teaching the classifier to read strings.
  #
  # The verdict is passed through as-is. It already has a fixed shape
  # (`BotArmyIntelligence.Agency.Verdict`), so this door adds nothing to it -- and a door
  # that reshaped a verdict would be a second opinion nobody asked for. An `unclear`
  # verdict is a successful answer here: the caller was told, in a word it can act on,
  # that the gate could not decide. Turning that into a success or an error would lose
  # the difference between "no" and "cannot say", which is the whole reason for the
  # third word. `:verdict_fn` is injectable so the contract is testable without a model.
  def answer(:agency_verify, params, _opts) do
    request = %{
      action: params["action"],
      payload: params["payload"] || %{},
      context: params["context"] || %{},
      session_id: params["session_id"] || "non-task-probe"
    }

    verify = Application.get_env(:bot_army_intelligence, :verdict_fn, &Agency.verify_intent/1)

    case verify.(request) do
      {:ok, result} when is_map(result) ->
        {Reply.ok(result), []}

      {:error, reason} ->
        {Reply.error("Agency refused to verify: #{inspect(reason)}", :upstream_error), []}
    end
  end

  # Three KV reads, one door, one snapshot. A part that failed is named in `errors`
  # instead of being answered as `nil`: "no decree yet" and "the bucket is unreachable"
  # are different facts, and a surface that prints the first when the second happened
  # is lying quietly.
  def answer(:decree_state, _params, _opts) do
    reads = [
      {"decree", fn -> SovereignStore.get_decree() end},
      {"top_insights", fn -> SovereignStore.get_top_insights() end},
      {"latest_nudge", fn -> NudgeStore.get_latest_nudge() end}
    ]

    {values, errors} =
      Enum.reduce(reads, {%{}, %{}}, fn {key, read}, {values, errors} ->
        case read.() do
          {:ok, value} -> {Map.put(values, key, value), errors}
          {:error, reason} -> {values, Map.put(errors, key, inspect(reason))}
        end
      end)

    body = if errors == %{}, do: values, else: Map.put(values, "errors", errors)
    {Reply.ok(body), []}
  end

  def answer(:interest_votable, params, _opts) do
    ids = params["ids"] || []
    votable = Enum.filter(ids, &SovereignInterestStore.votable?/1)

    case SovereignInterestStore.scores(votable) do
      {:ok, scores} ->
        {Reply.ok(%{"votable" => votable, "scores" => scores}), []}

      {:error, reason} ->
        {Reply.error("Interest scores could not be read: #{inspect(reason)}", :upstream_error),
         []}
    end
  end

  def answer(:interest_vote, params, _opts) do
    case SovereignInterestStore.put_vote(params["item_id"], params["delta"]) do
      {:ok, score} ->
        {Reply.ok(%{"item_id" => params["item_id"], "new_score" => score}), []}

      {:error, {:invalid, :item_id}} ->
        {Reply.error("item_id must be a short id of letters, digits, _ or -", :validation_error),
         []}

      {:error, {:invalid, :delta}} ->
        {Reply.error("delta must be -1 or 1", :validation_error), []}

      {:error, reason} ->
        {Reply.error("vote not recorded: #{inspect(reason)}", :upstream_error), []}
    end
  end

  @doc """
  Run the Falsifier for one theory.

  The model call takes tens of seconds, so the consumer runs this inside a `Task`;
  the door itself is pure enough to test.
  """
  def falsify(params) do
    case Application.get_env(:bot_army_intelligence, :falsify_fn) do
      nil -> FalsifyDoor.run(params)
      falsify_fn -> FalsifyDoor.run(params, falsify_fn)
    end
  end

  @doc "The reply body for a `falsify/1` result."
  def falsify_reply({:ok, data}), do: Reply.ok(data)

  def falsify_reply({:error, :no_evidence}) do
    Reply.error("Theory has no evidence to judge", :validation_error)
  end

  def falsify_reply({:error, reason})
      when reason == :invalid_theory_id or reason == :theory_not_found or
             (is_tuple(reason) and elem(reason, 0) in [:store, :connection]),
      do: blackboard_error(reason, "falsify")

  def falsify_reply({:error, reason}) do
    Reply.error("Falsifier could not judge: #{inspect(reason)}", :upstream_error)
  end

  # A relay with no ticket gets one: the governor is what makes a multi-hop trace
  # auditable, and a caller that forgets should not get an unaudited hop.
  defp relay_ticket(nil) do
    case Governor.open(origin: "intelligence.relay") do
      {:ok, view} -> {:ok, view["ticket"]}
      {:refused, reason} -> {:refused, reason}
    end
  end

  defp relay_ticket(ticket) when is_binary(ticket) and byte_size(ticket) > 0, do: {:ok, ticket}
  defp relay_ticket(_), do: {:refused, :invalid_ticket}

  defp reply_governor({:ok, value}), do: {Reply.ok(value), []}

  defp reply_governor({:refused, {:governor_unavailable, reason}}) do
    {Reply.error("Governor unavailable: #{inspect(reason)}", :upstream_error), []}
  end

  defp reply_governor({:refused, reason}) do
    {Reply.error("Governor refused: #{inspect(reason)}", :validation_error), []}
  end

  defp reply_policy({:ok, value}), do: {Reply.ok(value), []}

  defp reply_policy({:refused, reason}) do
    {Reply.error("Policy refused: #{inspect(reason)}", :validation_error), []}
  end

  defp reply_policy({:error, reason}) do
    {Reply.error("Policy unavailable: #{inspect(reason)}", :upstream_error), []}
  end

  defp reply_decision({:ok, value}, key), do: {Reply.ok(%{key => value}), []}

  defp reply_decision({:error, :not_found}, _key),
    do: {Reply.error("Decision not found", :not_found), []}

  defp reply_decision({:error, {:store, reason}}, _key) do
    {Reply.error("Decision ledger store failed: #{inspect(reason)}", :upstream_error), []}
  end

  defp reply_decision({:error, {:connection, reason}}, _key) do
    {Reply.error("Decision ledger connection failed: #{inspect(reason)}", :upstream_error), []}
  end

  defp reply_decision({:error, reason}, _key) do
    {Reply.error(
       "Decision ledger refused this entry: #{inspect(reason)}",
       :validation_error
     ), []}
  end

  defp reply_blackboard({:ok, value}, key), do: {Reply.ok(%{key => value}), []}

  defp reply_blackboard({:error, reason}, key), do: {blackboard_error(reason, key), []}

  defp blackboard_error(:theory_not_found, _key), do: Reply.error("Theory not found", :not_found)

  defp blackboard_error({:store, reason}, _key) do
    Reply.error("Blackboard store failed: #{inspect(reason)}", :upstream_error)
  end

  defp blackboard_error({:connection, reason}, _key) do
    Reply.error("Blackboard connection failed: #{inspect(reason)}", :upstream_error)
  end

  defp blackboard_error(reason, _key) do
    Reply.error("Blackboard refused this entry: #{inspect(reason)}", :validation_error)
  end
end
