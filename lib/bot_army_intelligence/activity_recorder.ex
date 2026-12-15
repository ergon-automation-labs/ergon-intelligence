defmodule BotArmyIntelligence.ActivityRecorder do
  @moduledoc """
  The one subscriber to `outcomes.>`.

  The fleet publishes its work as `outcomes.<bot>.<category>` — `chore` says a chore was
  completed, `fitness` says a workout was logged, `synapse` says a rule was skipped. Those
  are fire-and-forget publishes into a stream with no subscriber, so until this process
  existed the fleet's record of work was the absence of evidence: a bot that stopped doing
  anything and a bot with nothing to do both published nothing, and the census could not
  tell them apart.

  This is deliberately a *listener*, not a door: it holds no mailbox of its own on the
  request path, it answers nothing, and its only failure mode is a silent week. So the
  subscription is retried on disconnect (a recorder that loses the bus for six days looks
  exactly like a fleet that did nothing) and a database error is logged rather than
  raised — dropping one event is not a reason to stop recording the next one.

  `Activity.record/2` is where the meaning lives (the rollup, the failure count, the
  window); this module only carries bytes from the bus to it.
  """

  use GenServer
  require Logger

  alias BotArmyIntelligence.Activity
  alias BotArmyLibraryRuntime.NATS.Connection

  @subject "outcomes.>"
  @reconnect_delay_ms 5_000

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Whether this process is subscribed, since when, and how often it had to reconnect.

  The door reports these beside the rollup because they are the difference between "the
  fleet did nothing" and "nobody was listening": a recorder that lost the bus for six days
  and a fleet that sat idle for six days leave the same rows.
  """
  def status(pid \\ __MODULE__) do
    GenServer.call(pid, :status, 2_000)
  catch
    :exit, _ -> %{"subscribed" => false, "error" => "the recorder is not running"}
  end

  @impl true
  def init(_opts) do
    {:ok, %{conn: nil, sub: nil, subscribed_at: nil, reconnects: 0, dropped: 0},
     {:continue, :subscribe}}
  end

  @impl true
  def handle_call(:status, _from, state) do
    reply = %{
      "subscribed" => not is_nil(state.sub),
      "subscribed_at" => state.subscribed_at,
      "reconnects" => state.reconnects,
      # A listener that silently discards what it cannot read is indistinguishable from a
      # quiet fleet. The first version of this process logged `Undecodable …` to a file
      # nobody reads and reported `subscribed: true` for an hour while the rollup stayed
      # empty; this counter is the number the door now publishes so the next one shows up
      # in the census instead of in a log.
      "dropped" => state.dropped
    }

    {:reply, reply, state}
  end

  @impl true
  def handle_continue(:subscribe, state) do
    case GenServer.call(Connection, :get_connection, 5_000) do
      {:ok, conn} ->
        case Connection.safe_sub(conn, self(), @subject) do
          {:ok, sub} ->
            Logger.info(
              "[ActivityRecorder] Subscribed to #{@subject}; the fleet's work now has a record"
            )

            {:noreply, mark_subscribed(state, conn, sub)}

          {:error, reason} ->
            Logger.warning(
              "[ActivityRecorder] Could not subscribe to #{@subject}: #{inspect(reason)}"
            )

            Process.send_after(self(), :resubscribe, @reconnect_delay_ms)
            {:noreply, %{state | conn: conn, sub: nil}}
        end

      {:error, _reason} ->
        Logger.warning("[ActivityRecorder] NATS connection not ready, will retry")
        Process.send_after(self(), :resubscribe, @reconnect_delay_ms)
        {:noreply, state}
    end
  end

  @impl true
  def handle_info(:resubscribe, state) do
    {:noreply, state, {:continue, :subscribe}}
  end

  @impl true
  def handle_info({:msg, msg}, state) do
    case normalize(msg.topic, msg.body) do
      {:ok, event} ->
        case Activity.record(event) do
          {:ok, _day} ->
            {:noreply, state}

          {:error, :unattributable} ->
            Logger.debug("[ActivityRecorder] #{msg.topic} carried no bot/category/metric")
            {:noreply, mark_dropped(state)}

          {:error, reason} ->
            Logger.warning("[ActivityRecorder] Could not record #{msg.topic}: #{inspect(reason)}")
            {:noreply, mark_dropped(state)}
        end

      {:error, reason} ->
        Logger.warning("[ActivityRecorder] Undecodable #{msg.topic}: #{inspect(reason)}")
        {:noreply, mark_dropped(state)}
    end
  end

  @impl true
  def handle_info({:nats, :disconnected}, state) do
    Logger.warning(
      "[ActivityRecorder] Lost the bus; the work stream is unrecorded until it returns"
    )

    Process.send_after(self(), :resubscribe, @reconnect_delay_ms)
    {:noreply, mark_disconnected(state)}
  end

  @impl true
  def handle_info({:nats, :connected}, state) do
    {:noreply, state, {:continue, :subscribe}}
  end

  # Anything else the connection broadcasts is not this process's business.
  def handle_info(_other, state), do: {:noreply, state}

  @doc false
  # `outcomes.*` carries two shapes and this process must read both.
  #
  # `Outcomes.emit/5` — the publisher nine bots use — puts a FLAT map on the wire
  # (`metric_name`, `value`, `bot_name`, `category`, `source`, `recorded_at`) because
  # `Publisher.publish/2` does not add the schema envelope. `BotArmyLibraryCore.NATS.Decoder`
  # demands that envelope (`event_id`, `schema_version`, `source_node`, …) and rejected every
  # outcome event in the fleet: for the first hour of this process's life the log said
  # `Undecodable outcomes.synapse.decision` while the rollup stayed empty, and nothing read
  # the log. Bots that do publish through the envelope arrive wrapped, so both are unwrapped
  # here and the topic supplies whatever the payload omitted.
  def normalize(topic, body) do
    case Jason.decode(body) do
      {:ok, %{} = decoded} ->
        {:ok, decoded |> unwrap() |> with_topic(topic)}

      {:ok, other} ->
        {:error, {:not_a_map, other}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp unwrap(%{"payload" => %{} = payload} = event) do
    Map.merge(payload, Map.take(event, ["bot_name", "category", "source_node"]))
  end

  defp unwrap(event), do: event

  # `outcomes.<bot>.<category>` is the same information the payload carries, and a bot that
  # omits `bot_name` is still attributable.
  defp with_topic(event, topic) do
    case String.split(topic, ".") do
      ["outcomes", bot, category | _] ->
        event
        |> Map.put_new("bot_name", bot)
        |> Map.put_new("category", category)

      _ ->
        event
    end
  end

  @doc false
  # Two transitions worth their own functions: `subscribed_at` is stamped once and survives
  # every reconnect (it dates the record, and a listener that restamped it would claim to
  # have been watching only since the last blip), and a disconnect is only visible at all
  # because it is counted.
  def mark_subscribed(state, conn, sub) do
    now = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
    %{state | conn: conn, sub: sub, subscribed_at: state.subscribed_at || now}
  end

  @doc false
  def mark_disconnected(state) do
    %{state | conn: nil, sub: nil, reconnects: state.reconnects + 1}
  end

  @doc false
  def mark_dropped(state), do: %{state | dropped: state.dropped + 1}
end
