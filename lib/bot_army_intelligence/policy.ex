defmodule BotArmyIntelligence.Policy do
  @moduledoc """
  The one boundary where identity, scope, budget, revocation, and Agency meet.

  `Agency` answers *may this action run*; `Relay` answers *may this subject be
  called*; `Governor` answers *is this trace still alive*. None of them answers
  *who is asking, and may that identity still act?* This module adds that answer
  without replacing any of them:

      Policy.authorize(principal_token, request, opts)

  The checks run in this order, and all of them must pass:

    1. **Signature.** The principal token is HMAC-verified. The secret never
       crosses the wire. A caller cannot choose `:now`.
    2. **Revocation.** A revocation is checked at the gate on every call, not
       at boot. Revoking a principal or freezing one trace refuses the next
       request; work already in flight finishes.
    3. **Scope.** The principal's scopes must cover the action. `"*"` is a
       deliberate grant, not a default.
    4. **Budget.** A principal has a windowed action budget and a write budget,
       plus smaller per-trace caps. A denied action consumes nothing.
    5. **Agency.** Execution still needs an owner, scope, and future expiry.
       Synthesis still cannot execute.

  Revocations are durable in NATS KV (`INTELLIGENCE_POLICY`) and cached in ETS.
  The cache is marked `ready` only after the last durable read succeeds; if the
  store is unreachable, governed actions are refused rather than allowed on a
  stale view. Budget counters are per-node and reset on restart: a restart
  forgives usage, never authorization.

  There is deliberately no NATS subject that issues a principal. `Principal.issue/2`
  is a trusted-code API; minting identities is not an unauthenticated capability.
  """

  use GenServer

  require Logger

  alias BotArmyIntelligence.{Agency, Principal}
  alias BotArmyLibraryRuntime.NATS.Connection
  alias BotArmyLibraryRuntime.Timestamp
  alias Gnat.Jetstream.API.KV

  @schema_version "1.0"
  @status_kind "intelligence.policy_status"
  @revocation_kind "intelligence.policy_revocation"
  @release_kind "intelligence.policy_release"
  @default_bucket "INTELLIGENCE_POLICY"
  @default_ttl_ms 3_600_000
  @min_ttl_ms 60_000
  @max_ttl_ms 604_800_000
  @max_subject_bytes 128
  @max_trace_bytes 128
  @max_by_bytes 128
  @max_reason_bytes 1_024
  @max_events 100
  @max_status_rows 50
  @retry_ms 5_000
  # Creating the KV stream on a fresh deployment can take the KV client's
  # default timeout. Give the caller room to hear the local result instead of
  # timing out at exactly the moment persistence finishes.
  @timeout_ms 10_000
  @persist_timeout_ms 8_000

  @doc "Start the policy gate."
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc """
  Authorize a request for a principal.

  A `nil` token is the legacy path: `Agency.authorize/2` alone, unless
  `:require_principal` is true or the action is one of `:required_actions`.
  The action list is how a single high-risk class becomes accountable without
  forcing every read through a principal.
  """
  @spec authorize(String.t() | nil, map(), keyword()) ::
          {:ok, map()} | {:error, term()} | {:refused, term()}
  def authorize(token, request, opts \\ [])

  def authorize(nil, request, opts) do
    with {:ok, action} <- action(request) do
      if require_principal?(opts) or required_action?(action, opts) do
        {:refused, :principal_required}
      else
        Agency.authorize(request, now: now(opts))
      end
    end
  end

  def authorize(token, request, opts) when is_binary(token) and is_map(request) do
    case call(opts, {:authorize, token, request, opts}) do
      {:ok, verdict} -> {:ok, verdict}
      {:refused, reason} -> {:refused, reason}
      {:error, reason} -> {:error, reason}
      other -> {:error, {:policy_failed, other}}
    end
  end

  def authorize(_, _, _), do: {:refused, :invalid_principal}

  @doc "Revoke a principal, or freeze one trace when `:trace_id` is supplied."
  @spec revoke(String.t(), keyword()) :: {:ok, map()} | {:error, term()} | {:refused, term()}
  def revoke(subject, opts \\ []), do: call(opts, {:revoke, subject, opts})

  @doc "Lift a revocation or trace freeze."
  @spec lift(String.t(), keyword()) :: {:ok, map()} | {:error, term()} | {:refused, term()}
  def lift(subject, opts \\ []), do: call(opts, {:lift, subject, opts})

  @doc "One payload-free status report for operators and the War Room."
  @spec status(keyword()) :: {:ok, map()} | {:error, term()}
  def status(opts \\ []), do: call(opts, {:status, opts})

  @doc "The configured default for whether a principal is required."
  def require_principal?(opts \\ []) do
    Keyword.get(
      opts,
      :require_principal,
      Application.get_env(:bot_army_intelligence, :intelligence_policy_require_principal, false)
    )
  end

  @doc "Actions that require a principal even when the global switch is off."
  @spec required_actions(keyword()) :: [String.t()]
  def required_actions(opts \\ []) do
    Keyword.get(
      opts,
      :required_actions,
      Application.get_env(:bot_army_intelligence, :intelligence_policy_required_actions, [])
    )
  end

  @impl true
  def init(opts) do
    state = %{
      rev: :ets.new(__MODULE__, [:set, :protected]),
      rel: :ets.new(__MODULE__, [:set, :protected]),
      use: :ets.new(__MODULE__, [:set, :protected]),
      audit: :ets.new(__MODULE__, [:ordered_set, :protected]),
      seq: 0,
      ready: false,
      load_error: nil,
      opts: opts
    }

    case Keyword.fetch(opts, :revocations) do
      {:ok, rows} ->
        Enum.each(rows, &insert_revocation(state.rev, &1))
        {:ok, %{state | ready: true}}

      :error ->
        {:ok, load_on_boot(state)}
    end
  end

  @impl true
  def handle_call({:authorize, token, request, opts}, _from, state) do
    {reply, state} = authorize_principal(token, request, opts, state)
    {:reply, reply, state}
  end

  def handle_call({:revoke, subject, opts}, _from, state) do
    {reply, state} = revoke_subject(subject, opts, state)
    {:reply, reply, state}
  end

  def handle_call({:lift, subject, opts}, _from, state) do
    {reply, state} = lift_subject(subject, opts, state)
    {:reply, reply, state}
  end

  def handle_call({:status, opts}, _from, state) do
    {:reply, {:ok, build_status(opts, state)}, state}
  end

  @impl true
  def handle_info(:load, state) do
    {:noreply, load_on_boot(state)}
  end

  defp load_on_boot(state) do
    loader = Keyword.get(state.opts, :loader, &read_revocations/1)

    case safe_load(loader, state.opts) do
      {:ok, rows} ->
        Enum.each(rows, &insert_revocation(state.rev, &1))
        %{state | ready: true, load_error: nil}

      {:error, reason} ->
        schedule_retry()
        %{state | ready: false, load_error: reason}
    end
  end

  defp safe_load(loader, opts) when is_function(loader, 1) do
    case loader.(opts) do
      {:ok, rows} when is_list(rows) -> {:ok, rows}
      {:error, reason} -> {:error, reason}
      other -> {:error, {:invalid_loader_result, other}}
    end
  rescue
    exception -> {:error, {:loader_failed, Exception.message(exception)}}
  catch
    kind, reason -> {:error, {:loader_failed, {kind, reason}}}
  end

  defp schedule_retry do
    Process.send_after(self(), :load, @retry_ms)
  end

  defp authorize_principal(token, request, opts, state) do
    now = now(opts)
    trace = trace_id(request)

    with {:ok, claims} <- Principal.verify(token, secret: secret(state, opts), now: now),
         :ok <- ready(state),
         {:ok, action} <- action(request),
         :ok <- scope_ok?(claims, action),
         {:ok, mode} <- classify(action),
         :ok <- not_revoked(state, claims["sub"], trace, now),
         {:ok, plan} <- budget_plan(state, claims, trace, mode, now),
         {:ok, verdict} <- Agency.authorize(request, now: now) do
      usage = consume(state, plan)
      event = event(now, "allowed", claims["sub"], action, trace, nil)
      verdict = decorate(verdict, claims, trace, usage)
      {{:ok, verdict}, audit(state, event)}
    else
      {:refused, reason} ->
        event =
          event(now, "refused", principal_sub(token, state, opts), action(request), trace, reason)

        {{:refused, reason}, audit(state, event)}
    end
  end

  defp ready(%{ready: true}), do: :ok
  defp ready(%{load_error: reason}), do: {:refused, {:policy_not_ready, reason}}

  defp action(request) do
    case fetch(request, :action) do
      value when is_binary(value) ->
        value = String.trim(value)
        if value == "", do: {:refused, :action_required}, else: {:ok, value}

      _ ->
        {:refused, :action_required}
    end
  end

  defp scope_ok?(claims, action) do
    if Principal.scope?(claims, action),
      do: :ok,
      else: {:refused, {:principal_scope_missing, action}}
  end

  defp required_action?(action, opts), do: action in required_actions(opts)

  defp classify(action) do
    case Agency.classify(action) do
      {:ok, mode} -> {:ok, mode}
      {:error, _reason} -> {:refused, {:unknown_action, action}}
    end
  end

  defp not_revoked(state, subject, trace, now) do
    case find_revocation(state, {subject, nil}, now) do
      nil ->
        case trace && find_revocation(state, {subject, trace}, now) do
          nil -> :ok
          row -> {:refused, {:trace_frozen, trace, revocation_summary(row)}}
        end

      row ->
        {:refused, {:principal_revoked, subject, revocation_summary(row)}}
    end
  end

  defp find_revocation(state, key, now) do
    case :ets.lookup(state.rev, key) do
      [{^key, row}] ->
        if expired?(row, now) do
          :ets.delete(state.rev, key)
          nil
        else
          row
        end

      _ ->
        nil
    end
  end

  defp expired?(row, now) do
    case parse_time(row["expires_at"]) do
      {:ok, expires} -> DateTime.compare(expires, now) != :gt
      _ -> true
    end
  end

  defp revocation_summary(row) do
    Map.take(row, ["by", "reason", "at", "expires_at"])
  end

  defp budget_plan(state, claims, trace, mode, now) do
    budget = claims["budget"]
    window = budget["window_ms"]
    now_ms = unix_ms(now)

    {p_start, p_actions, p_writes} =
      usage_row(state.use, {:principal, claims["sub"]}, now_ms, window)

    with :ok <- under(p_actions, budget["actions"], "actions", claims["sub"]),
         :ok <- under_writes(p_writes, budget["writes"], mode, claims["sub"]),
         {:ok, trace_plan} <- trace_plan(state, claims, trace, mode, now_ms, window) do
      {:ok,
       %{
         principal: {{:principal, claims["sub"]}, p_start, p_actions, p_writes},
         trace: trace_plan,
         trace_id: trace,
         budget: budget,
         mode: mode
       }}
    end
  end

  defp trace_plan(_state, _claims, nil, _mode, _now_ms, _window), do: {:ok, nil}

  defp trace_plan(state, claims, trace, mode, now_ms, window) do
    key = {:trace, claims["sub"], trace}
    {start, actions, writes} = usage_row(state.use, key, now_ms, window)

    with :ok <- under(actions, claims["budget"]["actions_per_trace"], "trace_actions", trace),
         :ok <- under_writes(writes, claims["budget"]["writes_per_trace"], mode, trace) do
      {:ok, {key, start, actions, writes}}
    end
  end

  defp under(used, limit, kind, subject) do
    if used + 1 > limit, do: {:refused, {:budget_exhausted, kind, limit, subject}}, else: :ok
  end

  defp under_writes(_used, _limit, :synthesis, _subject), do: :ok
  defp under_writes(used, limit, :execution, subject), do: under(used, limit, "writes", subject)

  defp usage_row(table, key, now_ms, window) do
    case :ets.lookup(table, key) do
      [{^key, start, actions, writes, _budget}] ->
        if now_ms - start >= window, do: {now_ms, 0, 0}, else: {start, actions, writes}

      _ ->
        {now_ms, 0, 0}
    end
  end

  defp consume(state, plan) do
    {pkey, p_start, p_actions, p_writes} = plan.principal
    p_budget = plan.budget
    p_writes = p_writes + write_cost(plan.mode)
    :ets.insert(state.use, {pkey, p_start, p_actions + 1, p_writes, p_budget})

    trace_usage =
      case plan.trace do
        nil ->
          nil

        {tkey, t_start, t_actions, t_writes} ->
          t_writes = t_writes + write_cost(plan.mode)
          :ets.insert(state.use, {tkey, t_start, t_actions + 1, t_writes, p_budget})

          %{
            "trace_id" => plan.trace_id,
            "actions_used" => t_actions + 1,
            "actions_remaining" => max(p_budget["actions_per_trace"] - t_actions - 1, 0),
            "writes_used" => t_writes,
            "writes_remaining" => max(p_budget["writes_per_trace"] - t_writes, 0)
          }
      end

    %{
      "actions_used" => p_actions + 1,
      "actions_remaining" => max(p_budget["actions"] - p_actions - 1, 0),
      "writes_used" => p_writes,
      "writes_remaining" => max(p_budget["writes"] - p_writes, 0),
      "window_ms" => p_budget["window_ms"],
      "trace" => trace_usage
    }
  end

  defp write_cost(:execution), do: 1
  defp write_cost(:synthesis), do: 0

  defp decorate(verdict, claims, trace, usage) do
    policy = %{
      "schema_version" => @schema_version,
      "result" => result(verdict.mode),
      "principal" => claims["sub"],
      "trace_id" => trace,
      "budget" => usage
    }

    verdict
    |> Map.put(:principal, Principal.summary(claims))
    |> Map.put(:policy, policy)
  end

  defp result(:execution), do: "allowed_execution"
  defp result(:synthesis), do: "allowed_synthesis"

  defp event(now, result, subject, action, trace, reason) do
    %{
      "at" => Timestamp.utc_iso8601(now),
      "result" => result,
      "sub" => subject,
      "action" => field(action),
      "trace_id" => trace,
      "reason" => if(reason, do: inspect(reason), else: nil)
    }
  end

  defp audit(state, event) do
    seq = state.seq + 1
    :ets.insert(state.audit, {seq, event})
    Logger.info("policy_event " <> Jason.encode!(event))
    %{state | seq: seq} |> prune_audit()
  end

  defp prune_audit(state) do
    if :ets.info(state.audit, :size) > @max_events * 2 do
      rows = state.audit |> :ets.tab2list() |> Enum.sort()
      Enum.each(Enum.drop(rows, @max_events), fn {seq, _row} -> :ets.delete(state.audit, seq) end)
    end

    state
  end

  defp revoke_subject(subject, opts, state) do
    now = now(opts)

    with {:ok, subject} <- valid_text(subject, @max_subject_bytes, :subject),
         {:ok, trace} <- optional_trace(opts),
         {:ok, by} <- required_text(opts, :by, @max_by_bytes),
         {:ok, reason} <- required_text(opts, :reason, @max_reason_bytes),
         {:ok, expires} <- revocation_expiry(opts, now) do
      row = %{
        "schema_version" => @schema_version,
        "kind" => @revocation_kind,
        "subject" => subject,
        "trace_id" => trace,
        "by" => by,
        "reason" => reason,
        "at" => Timestamp.utc_iso8601(now),
        "expires_at" => Timestamp.utc_iso8601(expires)
      }

      :ets.insert(state.rev, {{subject, trace}, row})
      persisted = persist(row, opts, state)
      state = audit(state, revocation_event(now, "revoked", row, persisted))
      {{:ok, Map.put(row, "persisted", persisted)}, state}
    else
      {:refused, reason} -> {{:refused, reason}, state}
    end
  end

  defp lift_subject(subject, opts, state) do
    now = now(opts)

    with {:ok, subject} <- valid_text(subject, @max_subject_bytes, :subject),
         {:ok, trace} <- optional_trace(opts),
         {:ok, by} <- required_text(opts, :by, @max_by_bytes),
         {:ok, reason} <- required_text(opts, :reason, @max_reason_bytes) do
      row = %{
        "schema_version" => @schema_version,
        "kind" => @release_kind,
        "subject" => subject,
        "trace_id" => trace,
        "by" => by,
        "reason" => reason,
        "at" => Timestamp.utc_iso8601(now),
        "expires_at" => nil
      }

      :ets.delete(state.rev, {subject, trace})
      persisted = persist(row, opts, state)
      state = audit(state, revocation_event(now, "lifted", row, persisted))

      {{:ok,
        %{"subject" => subject, "trace_id" => trace, "lifted" => true, "persisted" => persisted}},
       state}
    else
      {:refused, reason} -> {{:refused, reason}, state}
    end
  end

  defp revocation_event(now, result, row, persisted) do
    %{
      "at" => Timestamp.utc_iso8601(now),
      "result" => result,
      "sub" => row["subject"],
      "action" => if(row["trace_id"], do: "trace", else: "principal"),
      "trace_id" => row["trace_id"],
      "reason" => row["reason"],
      "persisted" => persisted
    }
  end

  defp revocation_expiry(opts, now) do
    case Keyword.get(opts, :expires_at) do
      nil ->
        ttl = clamp(Keyword.get(opts, :ttl_ms), @default_ttl_ms, @min_ttl_ms, @max_ttl_ms)
        {:ok, DateTime.add(now, ttl, :millisecond)}

      value ->
        with {:ok, expires} <- parse_time(value),
             true <- DateTime.compare(expires, now) == :gt do
          {:ok, expires}
        else
          _ -> {:refused, :invalid_expiry}
        end
    end
  end

  defp persist(row, opts, state) do
    persister = Keyword.get(opts, :persister) || Keyword.get(state.opts, :persister)

    case persister do
      fun when is_function(fun, 1) ->
        try do
          case fun.(row) do
            :ok -> true
            {:ok, _} -> true
            _ -> false
          end
        rescue
          _ -> false
        catch
          _, _ -> false
        end

      nil ->
        default_persist(row, opts)
    end
  end

  defp default_persist(row, opts) do
    key = "events.#{row["kind"]}.#{UUID.uuid4()}"

    with {:ok, conn} <- connection(opts),
         body <- Jason.encode!(row),
         store <- store(opts),
         :ok <- put(store, conn, bucket(opts), key, body) do
      true
    else
      _ -> false
    end
  end

  defp put(store, conn, bucket, key, body) do
    case store.put_value(conn, bucket, key, body, timeout: @persist_timeout_ms) do
      :ok ->
        :ok

      {:error, _first_reason} ->
        _ = store.create_bucket(conn, bucket, history: 5, storage: :file)
        store.put_value(conn, bucket, key, body, timeout: @persist_timeout_ms)
    end
  end

  defp read_revocations(opts) do
    with {:ok, conn} <- connection(opts),
         {:ok, contents} <- contents(conn, opts) do
      {:ok, active_rows(contents, now(opts))}
    end
  end

  defp contents(conn, opts) do
    case store(opts).contents(conn, bucket(opts), batch: 250) do
      {:ok, contents} when is_map(contents) ->
        {:ok, contents}

      {:error, reason} ->
        if missing_stream?(reason), do: {:ok, %{}}, else: {:error, {:store, reason}}
    end
  end

  defp active_rows(contents, now) do
    contents
    |> Enum.map(fn {_key, body} -> decode(body) end)
    |> Enum.reject(&is_nil/1)
    |> Enum.filter(&(&1["kind"] in [@revocation_kind, @release_kind]))
    |> Enum.group_by(&{&1["subject"], &1["trace_id"]})
    |> Enum.flat_map(fn {_key, rows} ->
      case Enum.max_by(rows, &(&1["at"] || ""), fn -> nil end) do
        %{"kind" => @revocation_kind} = row -> if expired?(row, now), do: [], else: [row]
        _ -> []
      end
    end)
  end

  defp insert_revocation(table, row) when is_map(row) do
    if row["kind"] in [nil, @revocation_kind] and is_binary(row["subject"]) do
      :ets.insert(table, {{row["subject"], row["trace_id"]}, row})
    end
  end

  defp insert_revocation(_table, _row), do: :ok

  defp build_status(opts, state) do
    now = now(opts)
    now_ms = unix_ms(now)
    prune_expired(state.rev, now)
    {principals, traces} = usage_status(state.use, now_ms)

    %{
      "schema_version" => @schema_version,
      "kind" => @status_kind,
      "as_of" => Timestamp.utc_iso8601(now),
      "ready" => state.ready,
      "load_error" => error_text(state.load_error),
      "require_principal" => require_principal?(state.opts),
      "required_actions" => required_actions(state.opts),
      "principals" => principals,
      "traces" => traces,
      "revocations" => revocation_status(state.rev, now),
      "recent_events" => recent_events(state.audit),
      "limits" => %{
        "max_events" => @max_events,
        "max_status_rows" => @max_status_rows,
        "retry_ms" => @retry_ms
      }
    }
  end

  defp usage_status(table, now_ms) do
    rows =
      table
      |> :ets.tab2list()
      |> Enum.sort_by(
        fn {key, start, _actions, _writes, _budget} -> {start, inspect(key)} end,
        :desc
      )
      |> Enum.take(@max_status_rows * 2)

    principals =
      rows
      |> Enum.filter(fn {key, _start, _actions, _writes, _budget} ->
        elem(key, 0) == :principal
      end)
      |> Enum.take(@max_status_rows)
      |> Enum.map(fn {{:principal, sub}, start, actions, writes, budget} ->
        %{
          "sub" => sub,
          "window_start" => Timestamp.utc_iso8601(DateTime.from_unix!(start, :millisecond)),
          "actions" => actions,
          "writes" => writes,
          "budget" => budget,
          "expired" => now_ms - start >= budget["window_ms"]
        }
      end)

    traces =
      rows
      |> Enum.filter(fn {key, _start, _actions, _writes, _budget} ->
        elem(key, 0) == :trace
      end)
      |> Enum.take(@max_status_rows)
      |> Enum.map(fn {{:trace, sub, trace}, start, actions, writes, budget} ->
        %{
          "sub" => sub,
          "trace_id" => trace,
          "window_start" => Timestamp.utc_iso8601(DateTime.from_unix!(start, :millisecond)),
          "actions" => actions,
          "writes" => writes,
          "budget" => budget
        }
      end)

    {principals, traces}
  end

  defp revocation_status(table, now) do
    table
    |> :ets.tab2list()
    |> Enum.map(fn {_key, row} -> row end)
    |> Enum.reject(&expired?(&1, now))
    |> Enum.sort_by(&(&1["at"] || ""), :desc)
    |> Enum.take(@max_status_rows)
    |> Enum.map(&Map.put(&1, "active", true))
  end

  defp recent_events(table) do
    table
    |> :ets.tab2list()
    |> Enum.sort_by(fn {seq, _event} -> seq end, :desc)
    |> Enum.take(@max_status_rows)
    |> Enum.map(fn {_seq, event} -> event end)
  end

  # Three shapes reach the audit row: an action, the gate's `{:ok, action}`, and a
  # refusal that never produced one. Written to exactly those, so a fourth shape is a
  # dialyzer error rather than a silently inspected tuple.
  defp field(value) when is_binary(value), do: value
  defp field({:ok, value}), do: value
  defp field({:refused, _reason}), do: nil

  defp error_text(nil), do: nil
  defp error_text(reason), do: inspect(reason)

  defp prune_expired(table, now) do
    table
    |> :ets.tab2list()
    |> Enum.each(fn {key, row} ->
      if expired?(row, now), do: :ets.delete(table, key)
    end)
  end

  defp principal_sub(token, state, opts) do
    case Principal.verify(token, secret: secret(state, opts), now: now(opts)) do
      {:ok, claims} -> claims["sub"]
      _ -> nil
    end
  end

  defp secret(state, opts) do
    Keyword.get(opts, :secret) || Keyword.get(state.opts, :secret) || Principal.secret()
  end

  defp connection(opts) do
    case Keyword.get(opts, :conn) do
      nil ->
        try do
          case GenServer.call(Connection, :get_connection, @timeout_ms) do
            {:ok, conn} -> {:ok, conn}
            {:error, reason} -> {:error, {:connection, reason}}
            other -> {:error, {:connection, other}}
          end
        catch
          :exit, reason -> {:error, {:connection, reason}}
        end

      conn ->
        {:ok, conn}
    end
  end

  defp store(opts), do: Keyword.get(opts, :kv, KV)

  defp bucket(opts) do
    Keyword.get(opts, :bucket) ||
      Application.get_env(:bot_army_intelligence, :intelligence_policy_bucket) ||
      @default_bucket
  end

  defp missing_stream?(%{"code" => 404}), do: true
  defp missing_stream?(%{"err_code" => 10_059}), do: true
  defp missing_stream?(_reason), do: false

  defp decode(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, map} when is_map(map) -> map
      _ -> nil
    end
  end

  defp decode(_), do: nil

  defp valid_text(value, max, kind) when is_binary(value) do
    value = String.trim(value)

    if value != "" and byte_size(value) <= max,
      do: {:ok, value},
      else: {:refused, {:"invalid_#{kind}", max}}
  end

  defp valid_text(_value, max, kind), do: {:refused, {:"invalid_#{kind}", max}}

  defp required_text(opts, key, max) do
    valid_text(Keyword.get(opts, key), max, key)
  end

  defp optional_trace(opts) do
    case Keyword.get(opts, :trace_id) do
      nil -> {:ok, nil}
      value -> valid_text(value, @max_trace_bytes, :trace_id)
    end
  end

  defp trace_id(request) do
    case fetch(request, :trace_id) do
      value when is_binary(value) ->
        value = String.trim(value)
        if value != "" and byte_size(value) <= @max_trace_bytes, do: value, else: nil

      _ ->
        nil
    end
  end

  defp fetch(map, key) when is_map(map),
    do: Map.get(map, key) || Map.get(map, to_string(key))

  defp fetch(_, _), do: nil

  defp parse_time(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} -> {:ok, datetime}
      _ -> {:refused, :invalid_time}
    end
  end

  defp parse_time(_), do: {:refused, :invalid_time}

  defp now(opts) do
    case Keyword.get(opts, :now) do
      %DateTime{} = now -> now
      _ -> DateTime.utc_now()
    end
  end

  defp unix_ms(%DateTime{} = datetime), do: DateTime.to_unix(datetime, :millisecond)

  defp clamp(value, _default, minimum, maximum) when is_integer(value),
    do: value |> max(minimum) |> min(maximum)

  defp clamp(_value, default, _minimum, _maximum), do: default

  defp call(opts, message) do
    server = Keyword.get(opts, :policy) || __MODULE__
    timeout = Keyword.get(opts, :timeout_ms, @timeout_ms)

    try do
      GenServer.call(server, message, timeout)
    catch
      :exit, reason -> {:error, {:policy_unavailable, reason}}
    end
  end
end
