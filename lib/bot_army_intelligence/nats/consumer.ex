defmodule BotArmyIntelligence.NATS.Consumer do
  @moduledoc """
  NATS message consumer for intelligence.

  Subscribes to NATS subjects and routes messages to handlers.
  Uses standardized Reply format for request/reply patterns.

  All request/reply handlers should return responses using Reply helpers:
  - BotArmyLibraryRuntime.NATS.Reply.ok(data) for success
  - BotArmyLibraryRuntime.NATS.Reply.error(message, code) for errors
  """

  use GenServer
  require Logger

  alias BotArmyIntelligence.{
    AgentStream,
    Board,
    Envelope,
    Ledger,
    Memory,
    SessionSubscription
  }

  alias BotArmyIntelligence.Domain.LedgerHarvest

  alias BotArmyIntelligence.NATS.Doors
  alias BotArmyIntelligence.RequestParams
  alias BotArmyLibraryCore.NATS.Decoder
  alias BotArmyLibraryRuntime.NATS.Connection
  alias BotArmyLibraryRuntime.NATS.Reply
  alias BotArmyLibraryRuntime.NATS.Requirements

  @reconnect_delay_ms 5000
  @version Mix.Project.config()[:version]
  # Re-register every 20s: renews the Registry entry (40s stale sweep) and
  # re-broadcasts presence so peers that booted before us still see us
  # (single boot-time broadcasts get missed by registries that subscribe
  # after them — the simultaneous-boot race; phase-04 auditor fleet).
  @registry_heartbeat_ms 20_000

  # Register subjects with their metadata for runtime discovery. The ledger
  # subjects are the bot's own; the bridge keeps the public
  # bridge.{wrong_turns,right_turns,friction_points}.list names and forwards.
  @subjects [
    %{
      subject: "bridge.nexus.intelligence.ledger.wrong_turns.list",
      type: :request_reply,
      kind: :wrong_turns,
      description: "Recent wrong turns, newest first"
    },
    %{
      subject: "bridge.nexus.intelligence.ledger.right_turns.list",
      type: :request_reply,
      kind: :right_turns,
      description: "Recent right turns, newest first"
    },
    %{
      subject: "bridge.nexus.intelligence.ledger.friction_points.list",
      type: :request_reply,
      kind: :friction_points,
      description: "Recent friction points, newest first"
    },
    %{
      subject: "bridge.nexus.intelligence.ledger.counts",
      type: :request_reply,
      kind: :counts,
      description: "Counts across the three ledgers"
    },
    %{
      subject: "bridge.nexus.intelligence.ledger.harvest",
      type: :request_reply,
      kind: :harvest,
      description: "The 30-day ledger report: counts, repeating lessons, recent evidence"
    },
    %{
      subject: "bridge.nexus.intelligence.ledger.dates",
      type: :request_reply,
      kind: :dates,
      description: "The dates each ledger was written on since a start date, for a weekly series"
    },
    %{
      subject: "bridge.nexus.intelligence.memory.recall",
      type: :request_reply,
      kind: :memory,
      description: "Rank recent ledger lessons for a query, read-only"
    },
    %{
      subject: "bridge.nexus.intelligence.envelope.validate",
      type: :request_reply,
      kind: :envelope,
      description: "Validate a finding or request envelope, or say what is wrong with it"
    },
    %{
      subject: "bridge.nexus.neural.stream.publish",
      type: :request_reply,
      kind: :stream_publish,
      description: "Stamp and publish one agent progress event onto its session stream"
    },
    %{
      subject: "bridge.nexus.neural.stream.recent",
      type: :request_reply,
      kind: :stream_recent,
      description: "Recent progress events for one session, newest first"
    },
    %{
      subject: "bridge.nexus.neural.subscribe",
      type: :request_reply,
      kind: :subscribe,
      description: "Relay a watched session's progress events to a subscriber"
    },
    %{
      subject: "bridge.nexus.neural.unsubscribe",
      type: :request_reply,
      kind: :unsubscribe,
      description: "Stop relaying one watched session to a subscriber"
    },
    %{
      subject: "bridge.nexus.neural.subscriptions",
      type: :request_reply,
      kind: :subscriptions,
      description: "The sessions one subscriber is watching"
    },
    %{
      subject: "operator.read.record",
      type: :publish,
      description: "Read receipt for intelligence doors"
    }
  ]

  # The board doors. They kept their public names — `bridge.nexus.intelligence.*` is the
  # intelligence namespace, so the bridge was only answering them because the code lived
  # there. Callers do not move; the answering process does.
  @board_subjects Enum.map(Board.doors(), fn door ->
                    %{
                      subject: door.subject,
                      type: :request_reply,
                      kind: :board,
                      description: Board.description(door.name)
                    }
                  end)

  # The intelligence doors: same public names, same replies, answered here now that the
  # modules behind them live here. `board.falsify` answers from a Task, so it keeps its own
  # kind — but it is in `@all_subjects` all the same, because it is a door this bot serves.
  @intelligence_subjects Enum.map(Doors.doors(), fn door ->
                           %{
                             subject: door.subject,
                             type: :request_reply,
                             kind:
                               if(door.name == :board_falsify, do: :falsify, else: :intelligence),
                             description: door.description,
                             deadline_ms: Doors.deadline_ms(door.name)
                           }
                         end)

  @all_subjects @subjects ++ @board_subjects ++ @intelligence_subjects

  # The one door here that cannot answer without a field: the weekly series asks its caller
  # for the day the window begins. The row is where both the refusal and the advertised
  # `required:` come from, so they cannot drift.
  @requires %{
    "bridge.nexus.intelligence.ledger.dates" => ["start"]
  }

  # What a caller may expect to be told it forgot, published with the subject list.
  @advertised_subjects Enum.map(
                         @all_subjects,
                         &Map.put(&1, :required, Requirements.required(@requires, &1.subject))
                       )

  # A door added to @all_subjects without a row is advertised as needing nothing, which is a
  # claim this file cannot check — so the two lists are compared here, at compile time, where
  # the omission fails the build instead of the caller.
  rows_without_subject = Map.keys(@requires) -- Enum.map(@all_subjects, & &1.subject)

  if rows_without_subject != [] do
    raise "@requires names subjects this bot does not answer: #{inspect(rows_without_subject)}"
  end

  # How long a door may read before it answers that it could not. The census judges a
  # door at 12 s, so an answer at 8 s is a slow door the fleet can still see and act on;
  # saying nothing is the failure this number exists to prevent. A door that is not a
  # read declares its own number (`Doors.deadline_ms/1`): the dream runs one model turn
  # and one image render, and this deadline used to kill it mid-flight and tell the
  # caller the dream had timed out while it was still rendering.
  @door_deadline_ms 8_000

  # Subject -> how long that door may take. Rows without a `:deadline_ms` are reads.
  @door_deadlines Map.new(@all_subjects, fn row ->
                    {row.subject, Map.get(row, :deadline_ms) || @door_deadline_ms}
                  end)

  # Subject -> kind, for the rows that are *doors*. A row with `type: :publish` has no
  # kind: this bot subscribes to `operator.read.record` in order to write receipts to
  # it, not to answer it. Built from rows that carry a kind — a `nil` in this map meant
  # a read receipt fell into `handle_ledger(msg, nil, state)`, which has no clause for
  # `nil`, so every receipt restarted the consumer and every door went silent with it
  # until the resubscribe completed (2026-12-19, every ~30 s).
  @subject_kinds for %{subject: subject, kind: kind} <- @all_subjects,
                     into: %{},
                     do: {subject, kind}

  # Fire-and-forget: the fleet already has one read ledger (`operator.read.record`,
  # handled by the bridge's OperatorReadResponder). A bot that owns a subject the
  # bridge used to answer publishes the receipt rather than keeping a second store.
  @read_receipt_subject "operator.read.record"

  @doc """
  Every subject this bot answers, with its metadata.

  Public because `bot.intelligence.subjects` is answered from this same list: the door a
  monitor knocks on and the fleet registry must not be able to disagree about what this
  bot serves.
  """
  def subjects, do: @all_subjects

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(opts) do
    Logger.info("Starting NATS consumer")

    state = %{
      subscriptions: [],
      conn: nil,
      opts: opts
    }

    {:ok, state, {:continue, :connect}}
  end

  @doc """
  The subjects this consumer answers, handed to the connection so it re-subscribes them.

  `Gnat.sub/4` is not durable: a reconnect gives the connection a new socket and an empty
  subscription table, and the only thing that would re-subscribe this process is a
  `{:nats, :connected}` status message it has to be free to receive. On 2027-01-01 it was
  not free: one blackboard read was parked in `Gnat.Jetstream.Pager.receive_messages/2` (a
  bare `receive` with no `after`), so the consumer never saw the status message, never
  re-subscribed, and answered none of its doors for ninety minutes while the beam, the
  registry and the health light were green.

  `Connection.subscribe/1` records the subjects in the `:nats_resubscribe` registry the
  Connection re-subscribes from on every connect, so the doors no longer depend on this
  process being free at the moment the bus comes back. It also survives the Connection
  process not existing yet: the registration stands and the next connect picks it up.
  """
  @spec declare_subjects([String.t() | map()]) :: [String.t()]
  def declare_subjects(subjects \\ subjects()) do
    # `subjects/0` is the door rows (subject, kind, description); a caller may also hand the
    # bare strings. Both arrive here, and what leaves is always the subject names.
    subjects = Enum.map(subjects, &subject_name/1)
    Connection.subscribe(subjects)
    subjects
  end

  defp subject_name(%{subject: subject}), do: to_string(subject)
  defp subject_name(subject), do: to_string(subject)

  @impl true
  def handle_continue(:connect, state) do
    case GenServer.call(Connection, :get_connection, 5000) do
      {:ok, conn} ->
        Connection.subscribe_to_status()
        Logger.info("Connected to NATS, declaring door subjects")

        subjects = declare_subjects()
        Logger.info("Declared #{length(subjects)} door subjects, durable across reconnects")

        # Register subjects for runtime discovery
        BotArmyLibraryRuntime.Registry.register("intelligence", @advertised_subjects, @version)

        Process.send_after(self(), :registry_heartbeat, @registry_heartbeat_ms)

        {:noreply, %{state | subscriptions: subjects, conn: conn}}

      {:error, _reason} ->
        Logger.warning("NATS connection not ready, will retry")
        Process.send_after(self(), :connect_retry, @reconnect_delay_ms)
        {:noreply, state}
    end
  end

  @impl true
  def handle_info(:connect_retry, state) do
    {:noreply, state, {:continue, :connect}}
  end

  @impl true
  def handle_info(:registry_heartbeat, state) do
    # Re-register: renews the local entry past the Registry's 40s stale sweep
    # and re-broadcasts presence to peers. Without this, a fleet that boots
    # simultaneously converges on NOTHING: every registry subscribes after
    # its peers' single broadcast, then the sweep wipes even local entries.
    if state.conn do
      # The SAME list as the connect-time registration. There are two registration
      # sites and the heartbeat runs every few seconds, so a list that differs here is
      # the one that wins: this line used `@all_subjects`, and every `required:` the
      # contract advertised was overwritten within seconds of boot.
      BotArmyLibraryRuntime.Registry.register("intelligence", @advertised_subjects, @version)
      Process.send_after(self(), :registry_heartbeat, @registry_heartbeat_ms)
    end

    {:noreply, state}
  end

  @impl true
  def handle_info({:msg, msg}, state) do
    BotArmyLibraryRuntime.Tracing.with_consumer_span(msg.topic, Map.get(msg, :headers), fn ->
      Logger.debug("Received NATS message on subject: #{msg.topic}")

      # Handle request/reply patterns. A known subject is dispatched even with no
      # `reply_to`: `analyst.trigger` is a legitimate fire-and-forget, and the bridge
      # answered it. `answer/3` no-ops when there is nowhere to reply.
      if msg.reply_to || Map.has_key?(@subject_kinds, msg.topic) do
        dispatch_request(msg, state)
      else
        # Handle pub/sub messages
        case Decoder.decode(msg.body) do
          {:ok, decoded_message} ->
            route_message(decoded_message, msg.topic)

          {:error, reason} ->
            Logger.warning("Failed to decode message from #{msg.topic}: #{inspect(reason)}")
        end
      end
    end)

    {:noreply, state}
  end

  @impl true
  def handle_info({:nats, :disconnected}, state) do
    Logger.warning("Disconnected from NATS, will reconnect")
    Process.send_after(self(), :connect_retry, @reconnect_delay_ms)
    {:noreply, %{state | subscriptions: [], conn: nil}}
  end

  @impl true
  def handle_info({:nats, :connected}, state) do
    Logger.info("Reconnected to NATS, re-subscribing")
    {:noreply, state, {:continue, :connect}}
  end

  @impl true
  def handle_info(:reconnect, state) do
    {:noreply, state, {:continue, :connect}}
  end

  # The watchdog for a door that has not answered yet. Killing the task first means a
  # late reply cannot arrive after the error; if the two do race, the duplicate is
  # harmless (a request/reply caller takes the first answer and drops the rest).
  def handle_info({:door_deadline, pid, msg, state}, _state) do
    if Process.alive?(pid) do
      deadline_ms = deadline_for(msg.topic)
      Logger.warning("[NATS.Consumer] #{msg.topic} did not answer within #{deadline_ms} ms")
      _ = Task.Supervisor.terminate_child(BotArmyIntelligence.TaskSupervisor, pid)

      answer(
        msg,
        Reply.error(
          "intelligence door exceeded its #{div(deadline_ms, 1000)} s deadline",
          :timeout
        ),
        state
      )
    end

    {:noreply, state}
  end

  # A missing supervisor is as much a reason to answer as a busy one. The consumer must
  # never be the process that dies because the thing it wanted to borrow was not there.
  defp start_door(msg, state, build) do
    Task.Supervisor.start_child(BotArmyIntelligence.TaskSupervisor, fn ->
      {body, effects} = door_body(msg.topic, build)
      answer(msg, body, state)
      Enum.each(effects, fn {:publish, subject, payload} -> publish(state, subject, payload) end)
    end)
  rescue
    error -> {:error, Exception.message(error)}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  # Can the thing that answers doors answer? A door is only a door if this mailbox is
  # free enough to take a `:sys`-free call, and on 2027-01-01 it was not: the process was
  # parked inside a dependency's bare `receive`, so `processes: :ok` was true of a bot that
  # answered nothing. `Health.Doors.check/0` asks this question on every health probe.
  @impl true
  def handle_call(:ping, _from, state) do
    {:reply, {:ok, %{doors: length(@all_subjects), subjects: length(state.subscriptions)}}, state}
  end

  # Message routing
  defp route_message(_message, topic) do
    # Route decoded messages to appropriate handlers
    Logger.debug("Routing message from #{topic}")
  end

  # Request/reply handlers
  defp dispatch_request(msg, state) do
    case Map.fetch(@subject_kinds, msg.topic) do
      {:ok, :counts} -> handle_counts(msg, state)
      {:ok, :harvest} -> handle_harvest(msg, state)
      {:ok, :dates} -> handle_dates(msg, state)
      {:ok, :memory} -> handle_memory(msg, state)
      {:ok, :envelope} -> handle_envelope(msg, state)
      {:ok, :stream_publish} -> handle_stream_publish(msg, state)
      {:ok, :stream_recent} -> handle_stream_recent(msg, state)
      {:ok, :subscribe} -> handle_subscribe(msg, state)
      {:ok, :unsubscribe} -> handle_unsubscribe(msg, state)
      {:ok, :subscriptions} -> handle_subscriptions(msg, state)
      {:ok, :board} -> handle_board(msg, state)
      {:ok, :intelligence} -> handle_intelligence(msg, state)
      {:ok, :falsify} -> handle_falsify(msg, state)
      {:ok, kind} -> handle_ledger(msg, kind, state)
      :error -> Logger.debug("Unknown request/reply subject: #{msg.topic}")
    end
  end

  # One door, one reply body: `Board` builds it, this function publishes it and the
  # fire-and-forget publishes the answer implies (a read receipt, a surprise wake).
  #
  # The build runs in a supervised task rather than inline: a door read is a database
  # read, and this consumer has one mailbox for all 23 of them. Inline, one slow read
  # became every caller's wait (2026-12-16: two blackboard lists retried after 3.5 s
  # because a Postgres connect held the mailbox), and a database that did not answer at
  # all made all of them silent. `run_door/3` bounds both.
  defp handle_board(msg, state) do
    if Board.read?(msg.topic) do
      publish_read_receipt(state, msg.topic)
    end

    run_door(msg, state, fn ->
      Board.answer(Board.name_for(msg.topic), decode_params(msg.body), conn: state.conn)
    end)
  end

  # The 23 synchronous intelligence doors. `Doors.answer/3` returns the body and the
  # publishes it implies, the same shape `Board.answer/3` uses; `run_door/3` is the only
  # place that knows how to put either on the wire.
  defp handle_intelligence(msg, state) do
    if Doors.read?(msg.topic) do
      publish_read_receipt(state, msg.topic)
    end

    run_door(msg, state, fn ->
      Doors.answer(Doors.name_for(msg.topic), decode_params(msg.body), conn: state.conn)
    end)
  end

  # The board rows are reads; a door that names its own deadline is declared in
  # `Doors`. An unknown subject is a read by default: a deadline that is too short
  # gets an answer to the caller, and one that is too long is the status quo.
  defp deadline_for(topic), do: Map.get(@door_deadlines, topic) || @door_deadline_ms

  # A door answers, or it says it could not. Every caller gets one of those two inside the
  # census's judgement window, whichever way the database behaves.
  #
  # `start_child` (not `async_nolink`) because the consumer must not wait: the whole point
  # is that the mailbox is free for the next door while this one reads.
  defp run_door(msg, state, build) do
    case start_door(msg, state, build) do
      {:ok, pid} ->
        Process.send_after(self(), {:door_deadline, pid, msg, state}, deadline_for(msg.topic))
        :ok

      {:error, reason} ->
        # A full supervisor is a refusal, not a queue: the caller retries.
        Logger.warning("[NATS.Consumer] #{msg.topic} rejected: #{inspect(reason)}")

        answer(
          msg,
          Reply.error("intelligence doors are busy, retry shortly", :unavailable),
          state
        )
    end
  end

  defp door_body(topic, build) do
    build.()
  rescue
    error ->
      Logger.error("[NATS.Consumer] #{topic} raised: #{Exception.message(error)}")
      {Reply.error("door failed: #{Exception.message(error)}", :door_crashed), []}
  catch
    kind, reason ->
      Logger.error("[NATS.Consumer] #{topic} #{kind}: #{inspect(reason)}")
      {Reply.error("door crashed: #{inspect({kind, reason})}", :door_crashed), []}
  end

  # The one door that runs a model. `Falsify.Supervisor` gives it two lanes: judging a
  # theory takes tens of seconds, and the consumer must keep answering other subjects
  # while it does. A full supervisor is a refusal, not a queue — the caller retries.
  defp handle_falsify(msg, state) do
    publish_read_receipt(state, msg.topic)
    params = decode_params(msg.body)

    case Task.Supervisor.start_child(BotArmyIntelligence.FalsifySupervisor, fn ->
           answer(msg, Doors.falsify_reply(Doors.falsify(params)), state)
         end) do
      {:ok, _pid} ->
        :ok

      {:error, reason} ->
        Logger.warning("[NATS.Consumer] blackboard.falsify rejected: #{inspect(reason)}")
        answer(msg, Reply.error("falsifier busy, retry shortly", :unavailable), state)
    end
  end

  defp handle_counts(msg, state) do
    run_door(msg, state, fn ->
      body =
        case Ledger.counts() do
          {:ok, counts} ->
            Reply.ok(%{"counts" => counts})

          {:error, reason} ->
            Reply.error(describe_read_failure(:counts, reason), :ledger_read_failed)
        end

      {body, []}
    end)
  end

  # The harvest is an aggregate, not rows: it scans up to 5,000 rows per ledger and
  # returns counts, repeating lessons and ten recent entries. That scan cannot cross
  # a subject (a row-shaped answer is over the payload limit), so it is computed here,
  # where the rows are, and the bridge asks for the report.
  defp handle_harvest(msg, state) do
    params = decode_params(msg.body)
    publish_read_receipt(state, msg.topic)

    opts = if is_nil(params["days"]), do: [], else: [days: params["days"]]

    run_door(msg, state, fn ->
      body =
        case LedgerHarvest.payload(opts) do
          {:ok, report} ->
            Reply.ok(report)

          {:error, reason} ->
            Reply.error(
              "The ledgers could not be harvested: #{inspect(reason)}",
              :ledger_read_failed
            )
        end

      {body, []}
    end)
  end

  # The weekly series' raw material: which days each ledger was written on. The
  # caller owns the week window (and the marks it draws on top), so it says where the
  # window starts and buckets the dates itself.
  @doc "The subject list this bot registers, each door carrying the fields it needs."
  def advertised_subjects, do: @advertised_subjects

  @doc false
  # Public so a test can read the refusal without a broker: `answer/3` publishes.
  def refuse_missing(subject, params) do
    required = Requirements.required(@requires, subject)
    Requirements.refuse(subject, required, Requirements.missing(params, required))
  end

  defp handle_dates(msg, state) do
    params = decode_params(msg.body)
    publish_read_receipt(state, msg.topic)

    run_door(msg, state, fn ->
      body =
        case params["start"] do
          start when is_binary(start) ->
            case Ledger.dates(start) do
              {:ok, dates} ->
                Reply.ok(%{"dates" => dates})

              {:error, reason} ->
                Reply.error(describe_read_failure(:dates, reason), :ledger_read_failed)
            end

          _ ->
            refuse_missing("bridge.nexus.intelligence.ledger.dates", params)
        end

      {body, []}
    end)
  end

  # One ledger, one reply envelope. The bridge relays this body verbatim, so
  # the key name and the error text are the contract callers see.
  defp handle_ledger(msg, kind, state) do
    params = decode_params(msg.body)

    run_door(msg, state, fn ->
      body =
        case Ledger.list(kind, params) do
          {:ok, rows} ->
            Reply.ok(%{Ledger.key(kind) => rows})

          {:error, reason} ->
            Reply.error(describe_read_failure(kind, reason), :ledger_read_failed)
        end

      {body, []}
    end)
  end

  # Every reader under `Ledger` fails as `{:read_failed, table, reason}` — one shape,
  # named once. A catch-all clause here would be dead code that dialyzer proves dead,
  # and a second sentence a caller could never see.
  defp describe_read_failure(kind, {:read_failed, table, reason}) do
    "The #{kind} ledger could not be read from #{table}: #{inspect(reason)}"
  end

  # The reply is the report the bridge used to build in-process, plus the rendered
  # prompt lines: chat asked for those and used to render them itself, and the
  # renderer belongs next to the report it renders (one shape, one owner).
  defp handle_memory(msg, state) do
    params = decode_params(msg.body)
    publish_read_receipt(state, "bridge.nexus.intelligence.memory.recall")

    run_door(msg, state, fn ->
      body =
        case Memory.recall(params, limit: Map.get(params, "limit")) do
          {:ok, report} ->
            Reply.ok(Map.put(report, "prompt_lines", Memory.prompt_lines(report)))

          {:error, reason} ->
            Reply.error(
              "Collective memory could not be read: #{inspect(reason)}",
              :upstream_error
            )
        end

      {body, []}
    end)
  end

  # The wire shape for findings and requests, validated where it is defined. The door's
  # answer and its refusal are the bridge's word for word: a caller matching
  # `Invalid envelope:` keeps matching it.
  defp handle_envelope(msg, state) do
    params = decode_params(msg.body)
    publish_read_receipt(state, "bridge.nexus.intelligence.envelope.validate")

    body =
      case Envelope.validate(Map.get(params, "envelope")) do
        {:ok, envelope} ->
          Reply.ok(%{"envelope" => envelope})

        {:error, reason} ->
          Reply.error("Invalid envelope: #{inspect(reason)}", :validation_error)
      end

    answer(msg, body, state)
  end

  # The progress stream is this bot's now — the producer, the bounded window, and the
  # relay. Every answer below is the sentence the bridge used to send, so a caller that
  # matched `Stream event refused:` or a refusal code keeps matching it.
  defp handle_stream_publish(msg, state) do
    params = decode_params(msg.body)

    attrs =
      case Map.get(params, "event") do
        value when is_map(value) -> value
        _ -> params
      end

    body =
      with {:ok, event} <- AgentStream.build(attrs),
           {:ok, subject} <- AgentStream.subject(event["session_id"]),
           :ok <- AgentStream.publish(event) do
        Reply.ok(%{"published" => true, "subject" => subject, "event" => event})
      else
        {:error, reason} ->
          Reply.error("Stream event refused: #{inspect(reason)}", :validation_error)
      end

    answer(msg, body, state)
  end

  defp handle_stream_recent(msg, state) do
    params = decode_params(msg.body)
    publish_read_receipt(state, "bridge.nexus.neural.stream.recent")

    run_door(msg, state, fn ->
      body =
        case SessionSubscription.recent(
               Map.get(params, "session_id"),
               since: Map.get(params, "since"),
               limit: Map.get(params, "limit")
             ) do
          {:ok, events} ->
            Reply.ok(%{"events" => events, "count" => length(events)})

          {:error, reason} ->
            Reply.error("Stream read failed: #{inspect(reason)}", :upstream_error)
        end

      {body, []}
    end)
  end

  defp handle_subscribe(msg, state) do
    params = decode_params(msg.body)

    run_door(msg, state, fn ->
      body =
        case SessionSubscription.subscribe(
               Map.get(params, "subscriber"),
               Map.get(params, "target")
             ) do
          {:ok, view} ->
            Reply.ok(view)

          {:error, reason} ->
            Reply.error("Subscription refused: #{inspect(reason)}", :validation_error)
        end

      {body, []}
    end)
  end

  defp handle_unsubscribe(msg, state) do
    params = decode_params(msg.body)

    run_door(msg, state, fn ->
      body =
        case SessionSubscription.unsubscribe(
               Map.get(params, "subscriber"),
               Map.get(params, "target")
             ) do
          {:ok, view} ->
            Reply.ok(view)

          {:error, reason} ->
            Reply.error("Unsubscribe refused: #{inspect(reason)}", :validation_error)
        end

      {body, []}
    end)
  end

  defp handle_subscriptions(msg, state) do
    params = decode_params(msg.body)
    publish_read_receipt(state, "bridge.nexus.neural.subscriptions")

    run_door(msg, state, fn ->
      body =
        case SessionSubscription.subscriptions(Map.get(params, "subscriber")) do
          {:ok, view} ->
            Reply.ok(view)

          {:error, reason} ->
            Reply.error("Subscription read failed: #{inspect(reason)}", :upstream_error)
        end

      {body, []}
    end)
  end

  # Decoding and envelope normalization live together: a caller that wraps params in
  # `{"event": ..., "payload": {...}}` reaches a door with the payload at top level, which
  # is what every door reads. The bridge does this in `RequestParams`; this is the same
  # module, moved, not a second dialect.
  defp decode_params(body) do
    case RequestParams.decode(body) do
      {:ok, params} ->
        params

      {:error, reason} ->
        # A body that will not decode used to become `%{}` in silence, and every
        # handler that reads a param then takes its "param missing" branch — which
        # looks exactly like a caller that forgot the field. Say it out loud, with
        # enough of the body to tell the two apart.
        Logger.warning(
          "[NATS.Consumer] unreadable request body (#{reason}): " <>
            inspect(body, limit: 8, printable_limit: 200)
        )

        %{}
    end
  end

  defp publish_read_receipt(%{conn: conn}, subject) when not is_nil(conn) do
    payload = Jason.encode!(%{"subject" => subject, "source" => "intelligence_bot"})
    Connection.publish(conn, @read_receipt_subject, payload)
  end

  defp publish_read_receipt(_state, _subject), do: :ok

  defp publish(%{conn: conn}, subject, payload) when not is_nil(conn) do
    Connection.publish(conn, subject, Jason.encode!(payload))
  end

  defp publish(_state, _subject, _payload), do: :ok

  # One door for answers. `Connection.publish/4` refuses a frame over the connection's
  # budget instead of letting `Gnat.pub` fail the socket — and a refusal has to become a
  # reply, because a caller waiting on a reply it never gets reads as a dead subject.
  defp answer(%{reply_to: nil}, _body, _state), do: :ok

  defp answer(msg, body, state) do
    case send_reply(state, msg.reply_to, body) do
      :ok ->
        :ok

      {:error, {:payload_too_large, size, budget}} ->
        send_reply(state, msg.reply_to, oversize_reply(size, budget))

      {:error, reason} ->
        Logger.warning("[NATS.Consumer] could not answer #{msg.reply_to}: #{inspect(reason)}")
        :ok
    end
  end

  # The reply carries the trace context of the request, as the bridge's replies do: a
  # caller's trace must not end at the responder.
  defp send_reply(%{conn: conn}, reply_to, body) when not is_nil(conn) do
    Connection.publish(conn, reply_to, body,
      headers: BotArmyLibraryRuntime.Tracing.inject_trace_context([])
    )
  end

  defp send_reply(_state, _reply_to, _body), do: {:error, :not_connected}

  # The bridge's sentence, word for word: callers already match it, and a move must not
  # give the same refusal a second wording. It names the knobs that shrink a board read.
  defp oversize_reply(size, budget) do
    Reply.error(
      "The reply was #{size} bytes and this connection carries at most #{budget}. " <>
        "Ask for less: evidence_limit or since on theory.get, limit on a list.",
      :payload_too_large
    )
  end
end
