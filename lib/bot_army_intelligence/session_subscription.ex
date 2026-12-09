defmodule BotArmyIntelligence.SessionSubscription do
  @moduledoc """
  The subscriber for live agent progress.

  Sessions publish `AgentStream` events to `events.agent.stream.<session_id>`.
  A session can ask for another session to be watched; watched events are
  relayed to `events.agent.watch.<subscriber_id>` with `relayed_from` and
  `relayed_at` added. The subscriber listens on its own watch subject, not on
  the watched session's stream, so a relay can never masquerade as the
  subscriber's own progress.

  It also keeps a bounded recent window per session so a resuming
  session can catch up without reading the durable mailbox. This is a live
  convenience, not the source of truth: a restart drops the window and
  the subscriptions. Mailbox messages remain the durable record.

  There is no transcript here. The stream carries summaries and counters only;
  message bodies and model output are out of scope.
  """

  use GenServer
  require Logger

  alias BotArmyIntelligence.AgentStream
  alias BotArmyLibraryRuntime.NATS.Connection
  alias BotArmyLibraryRuntime.Timestamp

  @reconnect_delay_ms 5_000
  @connect_timeout_ms 5_000
  @stream_subject "events.agent.stream.>"

  @max_sessions 64
  @max_events_per_session 50
  @max_total_events 1_000
  @max_targets_per_subscriber 16
  @max_subscriptions 256

  @default_limit 20
  @max_limit 100

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Watch `target` from `subscriber`.

  Self-subscriptions are refused; they carry no information and would make a
  relay loop look legitimate.
  """
  def subscribe(subscriber, target) do
    GenServer.call(__MODULE__, {:subscribe, subscriber, target}, 5_000)
  end

  def unsubscribe(subscriber, target) do
    GenServer.call(__MODULE__, {:unsubscribe, subscriber, target}, 5_000)
  end

  def unsubscribe_all(subscriber) do
    GenServer.call(__MODULE__, {:unsubscribe_all, subscriber}, 5_000)
  end

  def subscriptions(subscriber) do
    GenServer.call(__MODULE__, {:subscriptions, subscriber}, 5_000)
  end

  @doc "Recent events for one session, newest first."
  def recent(session_id, opts \\ []) do
    GenServer.call(__MODULE__, {:recent, session_id, opts}, 5_000)
  catch
    :exit, reason -> {:error, {:unavailable, reason}}
  end

  @doc "The bounded counters this subscriber can report without exposing events."
  def status do
    GenServer.call(__MODULE__, :status, 5_000)
  catch
    :exit, reason -> {:error, {:unavailable, reason}}
  end

  @impl true
  def init(opts) do
    state = %{
      conn: nil,
      sid: nil,
      connect?: Keyword.get(opts, :connect, true),
      publish: Keyword.get(opts, :publish, &BotArmyLibraryRuntime.NATS.Publisher.publish/3),
      subscriptions: %{},
      recent: %{},
      total: 0,
      relayed: 0,
      received: 0,
      dropped: 0
    }

    if state.connect? do
      {:ok, state, {:continue, :connect}}
    else
      {:ok, state}
    end
  end

  @impl true
  def handle_continue(:connect, state) do
    case connect_and_subscribe(state) do
      {:ok, state} -> {:noreply, state}
      {:error, state} -> {:noreply, state}
    end
  end

  @impl true
  def handle_info(:reconnect, state) do
    case connect_and_subscribe(state) do
      {:ok, state} -> {:noreply, state}
      {:error, state} -> {:noreply, schedule_reconnect(state)}
    end
  end

  def handle_info({:msg, msg}, state) do
    state =
      if state.sid == nil or msg.sid == state.sid do
        handle_stream_message(msg, state)
      else
        state
      end

    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def handle_call({:subscribe, subscriber, target}, _from, state) do
    with :ok <- validate_session_id(subscriber, "subscriber"),
         :ok <- validate_session_id(target, "target"),
         :ok <- refuse_self(subscriber, target),
         :ok <- check_targets(state, subscriber),
         :ok <- check_total(state) do
      targets = Map.get(state.subscriptions, subscriber, MapSet.new())
      targets = MapSet.put(targets, target)
      subscriptions = Map.put(state.subscriptions, subscriber, targets)

      {:reply, {:ok, view(subscriber, targets)}, %{state | subscriptions: subscriptions}}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:unsubscribe, subscriber, target}, _from, state) do
    targets =
      state.subscriptions
      |> Map.get(subscriber, MapSet.new())
      |> MapSet.delete(target)

    subscriptions =
      if MapSet.size(targets) == 0 do
        Map.delete(state.subscriptions, subscriber)
      else
        Map.put(state.subscriptions, subscriber, targets)
      end

    {:reply, {:ok, view(subscriber, targets)}, %{state | subscriptions: subscriptions}}
  end

  def handle_call({:unsubscribe_all, subscriber}, _from, state) do
    subscriptions = Map.delete(state.subscriptions, subscriber)
    {:reply, {:ok, view(subscriber, MapSet.new())}, %{state | subscriptions: subscriptions}}
  end

  def handle_call({:subscriptions, subscriber}, _from, state) do
    targets = Map.get(state.subscriptions, subscriber, MapSet.new())
    {:reply, {:ok, view(subscriber, targets)}, state}
  end

  def handle_call({:recent, session_id, opts}, _from, state) do
    with :ok <- validate_session_id(session_id, "session_id") do
      events =
        state.recent
        |> Map.get(session_id, [])
        |> filter_since(Keyword.get(opts, :since))
        |> Enum.take(limit(Keyword.get(opts, :limit)))

      {:reply, {:ok, events}, state}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call(:status, _from, state) do
    status = %{
      "connected" => state.sid != nil,
      "sessions" => map_size(state.recent),
      "events" => state.total,
      "relayed" => state.relayed,
      "received" => state.received,
      "dropped" => state.dropped,
      "subscriptions" =>
        Enum.reduce(state.subscriptions, 0, fn {_, t}, n -> n + MapSet.size(t) end),
      "limits" => %{
        "sessions" => @max_sessions,
        "events_per_session" => @max_events_per_session,
        "total_events" => @max_total_events,
        "targets_per_subscriber" => @max_targets_per_subscriber,
        "subscriptions" => @max_subscriptions
      }
    }

    {:reply, {:ok, status}, state}
  end

  defp connect_and_subscribe(state) do
    try do
      case GenServer.call(Connection, :get_connection, @connect_timeout_ms) do
        {:ok, conn} ->
          case Connection.safe_sub(conn, self(), @stream_subject) do
            {:ok, sid} ->
              Logger.info("[SessionSubscription] subscribed to #{@stream_subject}")
              {:ok, %{state | conn: conn, sid: sid}}

            {:error, reason} ->
              Logger.warning("[SessionSubscription] subscribe failed: #{inspect(reason)}")
              {:error, schedule_reconnect(state)}
          end

        {:error, reason} ->
          Logger.warning("[SessionSubscription] connection failed: #{inspect(reason)}")
          {:error, schedule_reconnect(state)}
      end
    catch
      :exit, reason ->
        Logger.warning("[SessionSubscription] connection call exited: #{inspect(reason)}")
        {:error, schedule_reconnect(state)}
    end
  end

  defp schedule_reconnect(state) do
    Process.send_after(self(), :reconnect, @reconnect_delay_ms)
    %{state | conn: nil, sid: nil}
  end

  defp handle_stream_message(msg, state) do
    case decode_event(msg) do
      {:ok, event} ->
        state
        |> record(event)
        |> relay(event)

      {:error, reason} ->
        Logger.debug("[SessionSubscription] dropped stream event: #{inspect(reason)}")
        %{state | dropped: state.dropped + 1}
    end
  end

  defp decode_event(msg) do
    with {:ok, body} <- Jason.decode(msg.body),
         {:ok, event} <- AgentStream.validate(body),
         :ok <- topic_matches?(msg.topic, event["session_id"]) do
      {:ok, event}
    end
  rescue
    _ -> {:error, :invalid_json}
  end

  defp topic_matches?(topic, session_id) do
    case AgentStream.subject(session_id) do
      {:ok, expected} when expected == topic -> :ok
      {:ok, _expected} -> {:error, {:topic_mismatch, topic, session_id}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp record(state, event) do
    session_id = event["session_id"]
    events = state.recent |> Map.get(session_id, []) |> then(&[event | &1])
    events = Enum.take(events, @max_events_per_session)

    recent = Map.put(state.recent, session_id, events)
    recent = trim_sessions(recent)

    %{state | recent: recent, total: state.total + 1, received: state.received + 1}
  end

  defp trim_sessions(recent) when map_size(recent) <= @max_sessions, do: recent

  defp trim_sessions(recent) do
    recent
    |> Enum.sort_by(fn {_id, events} -> last_at(events) end, :desc)
    |> Enum.take(@max_sessions)
    |> Map.new()
  end

  defp last_at([event | _]), do: event["at"]
  defp last_at([]), do: ""

  defp relay(state, event) do
    target = event["session_id"]

    watchers =
      for {subscriber, targets} <- state.subscriptions,
          MapSet.member?(targets, target),
          do: subscriber

    relayed_at = Timestamp.utc_iso8601(DateTime.utc_now())
    relayed = Map.merge(event, %{"relayed_from" => target, "relayed_at" => relayed_at})

    Enum.reduce(watchers, state, fn subscriber, acc ->
      case AgentStream.watch_subject(subscriber) do
        {:ok, subject} ->
          case acc.publish.(subject, relayed, timeout_ms: 2_000) do
            :ok ->
              %{acc | relayed: acc.relayed + 1}

            {:ok, _} ->
              %{acc | relayed: acc.relayed + 1}

            {:error, reason} ->
              Logger.debug(
                "[SessionSubscription] relay to #{subscriber} failed: #{inspect(reason)}"
              )

              acc
          end

        {:error, _reason} ->
          acc
      end
    end)
  end

  defp filter_since(events, nil), do: events

  defp filter_since(events, since) when is_binary(since) do
    case DateTime.from_iso8601(since) do
      {:ok, boundary, _offset} ->
        Enum.filter(events, fn event ->
          case DateTime.from_iso8601(event["at"]) do
            {:ok, at, _} -> DateTime.compare(at, boundary) != :lt
            _ -> false
          end
        end)

      _ ->
        Enum.filter(events, fn event -> event["at"] >= since end)
    end
  end

  defp filter_since(events, _since), do: events

  defp limit(nil), do: @default_limit
  defp limit(value) when is_integer(value) and value > 0, do: min(value, @max_limit)
  defp limit(_), do: @default_limit

  defp validate_session_id(value, field) do
    cond do
      not is_binary(value) or value == "" -> {:error, {:missing, field}}
      not AgentStream.session_id?(value) -> {:error, {:invalid, field}}
      true -> :ok
    end
  end

  defp refuse_self(subscriber, subscriber), do: {:error, :self_subscription}
  defp refuse_self(_subscriber, _target), do: :ok

  defp check_targets(state, subscriber) do
    targets = Map.get(state.subscriptions, subscriber, MapSet.new())

    if MapSet.size(targets) >= @max_targets_per_subscriber do
      {:error, {:too_many_targets, @max_targets_per_subscriber}}
    else
      :ok
    end
  end

  defp check_total(state) do
    total = Enum.reduce(state.subscriptions, 0, fn {_, t}, n -> n + MapSet.size(t) end)

    if total >= @max_subscriptions do
      {:error, {:too_many_subscriptions, @max_subscriptions}}
    else
      :ok
    end
  end

  defp view(subscriber, targets) do
    %{
      "subscriber" => subscriber,
      "targets" => targets |> MapSet.to_list() |> Enum.sort(),
      "watch_subject" => watch_subject(subscriber),
      "limits" => %{
        "targets_per_subscriber" => @max_targets_per_subscriber,
        "subscriptions" => @max_subscriptions
      }
    }
  end

  defp watch_subject(subscriber) do
    case AgentStream.watch_subject(subscriber) do
      {:ok, subject} -> subject
      {:error, _} -> nil
    end
  end
end
