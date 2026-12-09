defmodule BotArmyIntelligence.SplitBrain do
  @moduledoc """
  Deterministic fast path, synthetic slow path, one trace.

  The control plane must answer a question it can answer *now* without waiting
  for a model. This module makes that split explicit:

    * the **fast path** runs inline (inside an OTP task with a deadline) and
      returns immediately;
    * the **slow path** runs in a supervised, unlinked task and reports through
      a thought callback;
    * both phases are appended to `ThinkingRegistry` under the same `trace_id`.

  A slow path is never allowed to become the caller's deadline. `dispatch/2`
  returns as soon as the fast path answers, carrying the slow task's pid so the
  caller can cancel it. The callback is a message (`{:thought_callback,
  trace_id, report}`) or a function supplied as `:notify`.

  Both paths run in `Task.Supervisor` children. The slow child survives a
  caller that has already replied to a request, which is the point: the answer
  to "what is true now?" and the synthesis of "what does it mean?" are allowed
  to finish at different times.

  `slow_timeout_ms` is enforced inside the slow task, not by the caller, so a
  stuck provider cannot pin a worker forever.
  """

  alias BotArmyIntelligence.ExecutionLane
  alias BotArmyIntelligence.ThinkingRegistry
  alias BotArmyLibraryRuntime.Timestamp

  @default_fast_timeout_ms 250
  @default_slow_timeout_ms 900_000
  @default_supervisor BotArmyIntelligence.TaskSupervisor
  @summary_limit 2_000

  @type report :: %{
          trace_id: String.t(),
          phase: :slow,
          status: :completed | :failed,
          result: term(),
          reason: term(),
          duration_ms: non_neg_integer(),
          entry_id: String.t() | nil
        }

  @doc """
  Run the fast path and start the slow path.

  Options:

    * `:fast` (required) — zero-arity function for the deterministic answer
    * `:slow` — zero-arity function for synthesis; omit for fast-only work
    * `:notify` — pid or one-arity function for the slow report (default: caller)
    * `:fast_timeout_ms` — default #{@default_fast_timeout_ms}
    * `:slow_timeout_ms` — default #{@default_slow_timeout_ms}
    * `:slow_lane` — `:cloud`, `:local`, or `:unknown`; when supplied and
      `:slow_timeout_ms` is absent, chooses that lane's default budget
    * `:task_supervisor` — default `#{inspect(@default_supervisor)}`
    * `:registry_path` — override the Thinking Registry file
    * `:now` — injectable clock for tests

  The returned `:fast` report carries `status: :ok | :error` and the slow
  report carries `status: :pending` with the child `pid`.
  """
  @spec dispatch(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def dispatch(request, opts \\ []) when is_map(request) do
    fast = Keyword.get(opts, :fast)
    slow = Keyword.get(opts, :slow)

    cond do
      not is_function(fast, 0) ->
        {:error, :fast_path_required}

      slow != nil and not is_function(slow, 0) ->
        {:error, :invalid_slow_path}

      true ->
        do_dispatch(request, fast, slow, opts)
    end
  end

  defp do_dispatch(request, fast, slow, opts) do
    trace_id = request |> fetch(:trace_id) |> blank_to_nil() || UUID.uuid4()
    supervisor = Keyword.get(opts, :task_supervisor, @default_supervisor)
    registry_path = Keyword.get(opts, :registry_path)
    started_at = now(opts)

    fast_report =
      run_fast(fast, supervisor, Keyword.get(opts, :fast_timeout_ms, @default_fast_timeout_ms))

    fast_duration = elapsed_ms(started_at, now(opts))
    fast_status = if match?({:ok, _}, fast_report), do: "ok", else: "failed"

    fast_entry =
      record(
        %{
          "trace_id" => trace_id,
          "event" => if(fast_status == "ok", do: "thought.completed", else: "thought.failed"),
          "phase" => "fast",
          "status" => fast_status,
          "session_id" => fetch(request, :session_id),
          "task_id" => fetch(request, :task_id),
          "agent" => fetch(request, :agent),
          "subject" => fetch(request, :subject),
          "summary" => summary(request),
          "conclusion" => summarize(fast_report),
          "duration_ms" => fast_duration,
          "started_at" => started_at,
          "finished_at" => now(opts),
          "metadata" => fetch(request, :metadata, %{})
        },
        registry_path
      )

    fast =
      %{
        status: if(fast_status == "ok", do: :ok, else: :error),
        result: unwrap_result(fast_report),
        reason: unwrap_reason(fast_report),
        duration_ms: fast_duration,
        entry_id: entry_id(fast_entry)
      }

    case start_slow(request, slow, trace_id, supervisor, registry_path, opts) do
      {:ok, pid} ->
        {:ok,
         %{
           trace_id: trace_id,
           fast: fast,
           slow: %{status: :pending, pid: pid, lane: slow_lane(opts)}
         }}

      {:error, reason} ->
        {:ok, %{trace_id: trace_id, fast: fast, slow: %{status: :not_started, reason: reason}}}
    end
  end

  @doc """
  Cancel a slow path child. Returns `:ok` if it is already gone or cannot be
  found, so cleanup is safe to call from a `terminate/2`.
  """
  @spec cancel(pid(), keyword()) :: :ok
  def cancel(pid, opts \\ []) when is_pid(pid) do
    supervisor = Keyword.get(opts, :task_supervisor, @default_supervisor)

    _ = Task.Supervisor.terminate_child(supervisor, pid)
    :ok
  rescue
    _ -> :ok
  end

  defp run_fast(fun, supervisor, timeout) do
    task = Task.Supervisor.async_nolink(supervisor, fun)

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, value} -> {:ok, value}
      {:exit, reason} -> {:error, {:fast_path_crashed, reason}}
      nil -> {:error, :fast_path_timeout}
    end
  rescue
    e -> {:error, {:fast_path_failed, Exception.message(e)}}
  end

  defp start_slow(_request, nil, _trace_id, _supervisor, _registry_path, _opts),
    do: {:error, :no_slow_path}

  defp start_slow(request, slow, trace_id, supervisor, registry_path, opts) do
    notify = Keyword.get(opts, :notify, self())
    slow_timeout = slow_timeout(opts)
    lane = slow_lane(opts)
    now_fun = Keyword.get(opts, :now, fn -> DateTime.utc_now() end)

    Task.Supervisor.start_child(supervisor, fn ->
      started_at = now_fun.()
      started_mono = System.monotonic_time(:millisecond)
      result = run_slow(slow, supervisor, slow_timeout)
      duration = System.monotonic_time(:millisecond) - started_mono
      status = if match?({:ok, _}, result), do: "completed", else: "failed"

      entry =
        record(
          %{
            "trace_id" => trace_id,
            "event" => if(status == "completed", do: "thought.completed", else: "thought.failed"),
            "phase" => "slow",
            "status" => status,
            "session_id" => fetch(request, :session_id),
            "task_id" => fetch(request, :task_id),
            "agent" => fetch(request, :agent),
            "subject" => fetch(request, :subject),
            "summary" => summary(request),
            "conclusion" => summarize(result),
            "duration_ms" => duration,
            "started_at" => started_at,
            "finished_at" => now_fun.(),
            "metadata" => fetch(request, :metadata, %{})
          },
          registry_path
        )

      report = %{
        trace_id: trace_id,
        phase: :slow,
        status: if(status == "completed", do: :completed, else: :failed),
        result: unwrap_result(result),
        reason: unwrap_reason(result),
        duration_ms: duration,
        lane: lane,
        entry_id: entry_id(entry)
      }

      notify(notify, report)
      report
    end)
  end

  defp slow_lane(opts) do
    case ExecutionLane.normalize(Keyword.get(opts, :slow_lane)) do
      nil -> nil
      lane -> lane
    end
  end

  defp slow_timeout(opts) do
    case Keyword.get(opts, :slow_timeout_ms) do
      ms when is_integer(ms) and ms > 0 ->
        ms

      _ ->
        case slow_lane(opts) do
          nil -> @default_slow_timeout_ms
          lane -> ExecutionLane.timeout_ms(lane)
        end
    end
  end

  defp run_slow(fun, supervisor, timeout) do
    task = Task.Supervisor.async_nolink(supervisor, fun)

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, value} -> {:ok, value}
      {:exit, reason} -> {:error, {:slow_path_crashed, reason}}
      nil -> {:error, :slow_path_timeout}
    end
  rescue
    e -> {:error, {:slow_path_failed, Exception.message(e)}}
  end

  defp record(attrs, nil), do: ThinkingRegistry.record(attrs)
  defp record(attrs, path), do: ThinkingRegistry.record(attrs, path: path)

  defp notify(pid, report) when is_pid(pid),
    do: send(pid, {:thought_callback, report.trace_id, report})

  defp notify(fun, report) when is_function(fun, 1) do
    fun.(report)
  rescue
    _ -> :ok
  end

  defp notify(_other, _report), do: :ok

  defp unwrap_result({:ok, value}), do: value
  defp unwrap_result(_), do: nil

  defp unwrap_reason({:error, reason}), do: reason
  defp unwrap_reason(_), do: nil

  defp entry_id({:ok, entry}), do: entry["id"]
  defp entry_id(_), do: nil

  defp elapsed_ms(started_at, finished_at) do
    case DateTime.from_iso8601(started_at) do
      {:ok, start, _} ->
        case DateTime.from_iso8601(finished_at) do
          {:ok, finish, _} -> max(DateTime.diff(finish, start, :millisecond), 0)
          _ -> 0
        end

      _ ->
        0
    end
  end

  defp now(opts) do
    case Keyword.get(opts, :now) do
      fun when is_function(fun, 0) -> fun.() |> Timestamp.utc_iso8601()
      %DateTime{} = time -> Timestamp.utc_iso8601(time)
      %NaiveDateTime{} = time -> Timestamp.utc_iso8601(time)
      nil -> Timestamp.utc_iso8601(DateTime.utc_now())
      value when is_binary(value) -> value
    end
  end

  defp summary(request) do
    request
    |> fetch(:summary)
    |> case do
      nil -> request |> fetch(:query) |> text_tail()
      value -> text_tail(value)
    end
  end

  defp summarize({:ok, value}), do: text_tail(value)
  defp summarize({:error, reason}), do: text_tail(reason)

  defp text_tail(nil), do: nil
  defp text_tail(value) when is_binary(value), do: String.slice(value, 0, @summary_limit)

  defp text_tail(value) do
    value
    |> inspect()
    |> String.slice(0, @summary_limit)
  end

  defp blank_to_nil(nil), do: nil

  defp blank_to_nil(value) when is_binary(value),
    do: if(String.trim(value) == "", do: nil, else: value)

  defp blank_to_nil(value), do: to_string(value)

  defp fetch(map, key) do
    Map.get(map, key, Map.get(map, Atom.to_string(key)))
  end

  defp fetch(map, key, default) do
    Map.get(map, key, Map.get(map, Atom.to_string(key), default))
  end
end
