defmodule BotArmyIntelligence.ThinkingRegistry do
  @moduledoc """
  Append-only audit log of agent reasoning chains.

  The registry is deliberately a **file**, not an ETS table or a process. A
  reasoning chain that vanishes when the bridge restarts is not an audit trail;
  it is a log line with better marketing. Each entry is one JSON object on its
  own line, appended with `O_APPEND`, so concurrent writers cannot rewrite one
  another's history.

  What belongs here is the *shape* of a thought — who asked, which phase ran,
  what it concluded, how long it took, and whether it was allowed to execute.
  Secrets are redacted before they reach disk. Oversized entries are refused
  rather than truncated: a partial reasoning chain is worse than a missing one.

  Reads are bounded (`@max_limit`) and filters are applied to decoded lines.
  Malformed lines are skipped, not fatal: one bad hand-written entry must not
  make the whole registry unreadable.

  Default path: `/var/log/bot_army/thinking_registry.jsonl`. Override with
  `config :bot_army_intelligence, :thinking_registry_path, "..."` or the
  `:path` option (tests use a temporary file).
  """

  alias BotArmyLibraryRuntime.Timestamp

  @default_path "/var/log/bot_army/thinking_registry.jsonl"
  @max_entry_bytes 65_536
  @max_limit 500
  @max_steps 100
  @sensitive ~r/(password|passwd|secret|token|api[_-]?key|authorization|credential)/i

  # An entry is the JSON object written to disk, so its keys are strings. The atom-keyed
  # shape this type used to describe could never match a real entry, which made
  # `{:ok, entry()}` an empty type: dialyzer then read every caller's success clause as
  # dead code (`doors.ex`, `split_brain.ex`) even though `normalize/1` returns `{:ok, _}`.
  @type entry :: %{
          required(String.t()) => String.t() | number() | [term()] | map() | nil
        }

  @doc """
  Append one reasoning-chain entry.

  Accepts atom- or string-keyed attributes. Returns `{:ok, entry}` after the
  line is on disk, or `{:error, reason}` if validation or the write failed.
  """
  @spec record(map(), keyword() | map()) :: {:ok, entry()} | {:error, term()}
  def record(attrs, opts \\ []) when is_map(attrs) do
    with {:ok, entry} <- normalize(attrs),
         :ok <- append(entry, path(opts)) do
      {:ok, entry}
    end
  end

  @doc """
  Read entries, newest last, bounded by `:limit` (default 50, max 500).

  Filters: `:trace_id`, `:session_id`, `:task_id`, `:phase`, `:event`, `:since`,
  and `:until`. `:since`/`:until` may be ISO-8601 strings or `DateTime`s.
  """
  @spec list(keyword() | map()) :: [entry()]
  def list(opts \\ []) do
    limit = opts |> fetch(:limit, 50) |> normalize_limit()
    filters = filters(opts)

    case File.exists?(path(opts)) do
      false ->
        []

      true ->
        path(opts)
        |> File.stream!(:line)
        |> Stream.map(&decode_line/1)
        |> Stream.reject(&is_nil/1)
        |> Stream.filter(&matches?(&1, filters))
        |> Enum.take(-limit)
    end
  end

  @doc "Find one entry by its `id`."
  @spec get(String.t(), keyword() | map()) :: entry() | nil
  def get(id, opts \\ []) when is_binary(id) do
    case File.exists?(path(opts)) do
      false ->
        nil

      true ->
        path(opts)
        |> File.stream!(:line)
        |> Stream.map(&decode_line/1)
        |> Enum.find(fn
          nil -> false
          entry -> entry["id"] == id
        end)
    end
  end

  @doc """
  The registry file in use.

  A path that is not a non-empty string — an unset config, a typo in an env var — falls
  back to the default instead of reaching `File.write/3` as an atom and raising there.
  """
  @spec path(keyword() | map()) :: String.t()
  def path(opts \\ []) do
    case fetch(opts, :path) ||
           Application.get_env(:bot_army_intelligence, :thinking_registry_path) do
      path when is_binary(path) and path != "" -> path
      _ -> @default_path
    end
  end

  defp normalize(attrs) do
    event = attrs |> fetch(:event, "thought.completed") |> to_string()
    phase = attrs |> fetch(:phase, "unknown") |> to_string()

    entry = %{
      "id" => UUID.uuid4(),
      "trace_id" => attrs |> fetch(:trace_id) |> blank_to_nil() || UUID.uuid4(),
      "session_id" => attrs |> fetch(:session_id) |> blank_to_nil(),
      "task_id" => attrs |> fetch(:task_id) |> blank_to_nil(),
      "agent" => attrs |> fetch(:agent) |> blank_to_nil(),
      "subject" => attrs |> fetch(:subject) |> blank_to_nil(),
      "event" => event,
      "phase" => phase,
      "status" => attrs |> fetch(:status) |> blank_to_nil(),
      "summary" => attrs |> fetch(:summary) |> text_or_nil(),
      "conclusion" => attrs |> fetch(:conclusion) |> text_or_nil(),
      "steps" => attrs |> fetch(:steps, []) |> normalize_steps(),
      "confidence" => attrs |> fetch(:confidence) |> normalize_confidence(),
      "duration_ms" => attrs |> fetch(:duration_ms) |> normalize_duration(),
      "started_at" => attrs |> fetch(:started_at) |> normalize_time(),
      "finished_at" => attrs |> fetch(:finished_at) |> normalize_time(),
      "recorded_at" => Timestamp.utc_iso8601(DateTime.utc_now()),
      "metadata" => attrs |> fetch(:metadata, %{}) |> normalize_metadata(),
      "input_digest" => attrs |> fetch(:input_digest) |> blank_to_nil()
    }

    encoded = Jason.encode!(entry)

    cond do
      byte_size(encoded) > @max_entry_bytes ->
        {:error, {:entry_too_large, byte_size(encoded), @max_entry_bytes}}

      event not in ["thought.started", "thought.completed", "thought.failed", "thought.refused"] ->
        {:error, {:unknown_event, event}}

      phase not in ["fast", "slow", "synthesis", "execution", "unknown"] ->
        {:error, {:unknown_phase, phase}}

      true ->
        {:ok, entry}
    end
  rescue
    e -> {:error, {:invalid_entry, Exception.message(e)}}
  end

  # `normalize/1` already encoded this entry to measure it, so encoding it again here
  # cannot fail: `encode_to_iodata!/1` raises where `encode/1` would have returned an
  # error the caller could not act on. One write, one failure to report.
  defp append(entry, path) do
    line = Jason.encode_to_iodata!(entry)

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(path, [line, "\n"], [:append]) do
      :ok
    end
  end

  defp decode_line(line) do
    case Jason.decode(String.trim(line)) do
      {:ok, entry} when is_map(entry) -> entry
      _ -> nil
    end
  end

  defp filters(opts) do
    %{
      trace_id: fetch(opts, :trace_id),
      session_id: fetch(opts, :session_id),
      task_id: fetch(opts, :task_id),
      phase: fetch(opts, :phase),
      event: fetch(opts, :event),
      since: opts |> fetch(:since) |> normalize_filter_time(),
      until: opts |> fetch(:until) |> normalize_filter_time()
    }
  end

  defp matches?(entry, filters) do
    Enum.all?(filters, fn
      {:since, nil} -> true
      {:until, nil} -> true
      {:since, time} -> compare_time(entry["recorded_at"], time, :gte)
      {:until, time} -> compare_time(entry["recorded_at"], time, :lte)
      {_key, nil} -> true
      {key, wanted} -> entry[Atom.to_string(key)] == to_string(wanted)
    end)
  end

  defp compare_time(nil, _time, _direction), do: false

  defp compare_time(stamp, time, direction) do
    case DateTime.from_iso8601(stamp) do
      {:ok, parsed, _offset} ->
        case direction do
          :gte -> DateTime.compare(parsed, time) in [:gt, :eq]
          :lte -> DateTime.compare(parsed, time) in [:lt, :eq]
        end

      _ ->
        false
    end
  end

  defp normalize_filter_time(nil), do: nil
  defp normalize_filter_time(%DateTime{} = time), do: time
  defp normalize_filter_time(%NaiveDateTime{} = time), do: DateTime.from_naive!(time, "Etc/UTC")
  defp normalize_filter_time(value) when is_binary(value), do: normalize_time(value)
  defp normalize_filter_time(_), do: nil

  defp normalize_limit(value) when is_integer(value) and value > 0, do: min(value, @max_limit)
  defp normalize_limit(_), do: 50

  defp normalize_time(nil), do: nil
  defp normalize_time(%DateTime{} = time), do: Timestamp.utc_iso8601(time)
  defp normalize_time(%NaiveDateTime{} = time), do: Timestamp.utc_iso8601(time)

  defp normalize_time(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, time, _offset} -> Timestamp.utc_iso8601(time)
      _ -> nil
    end
  end

  defp normalize_time(_), do: nil

  defp normalize_steps(steps) when is_list(steps) do
    steps
    |> Enum.take(@max_steps)
    |> Enum.map(&redact/1)
  end

  defp normalize_steps(_), do: []

  defp normalize_metadata(metadata) when is_map(metadata), do: redact(metadata)
  defp normalize_metadata(_), do: %{}

  defp normalize_confidence(value) when is_number(value) and value >= 0 and value <= 1,
    do: value

  defp normalize_confidence(_), do: nil

  defp normalize_duration(value) when is_integer(value) and value >= 0, do: value
  defp normalize_duration(_), do: nil

  defp text_or_nil(nil), do: nil
  defp text_or_nil(value) when is_binary(value), do: blank_to_nil(value)
  defp text_or_nil(value), do: value |> inspect() |> blank_to_nil()

  defp blank_to_nil(nil), do: nil

  defp blank_to_nil(value) when is_binary(value),
    do: if(String.trim(value) == "", do: nil, else: value)

  defp blank_to_nil(value), do: to_string(value)

  defp redact(map) when is_map(map) do
    Map.new(map, fn {key, value} ->
      if key |> to_string() |> then(&Regex.match?(@sensitive, &1)) do
        {key, "[REDACTED]"}
      else
        {key, redact(value)}
      end
    end)
  end

  defp redact(list) when is_list(list), do: Enum.map(list, &redact/1)
  defp redact(value), do: value

  defp fetch(opts, key, default \\ nil)

  defp fetch(opts, key, default) when is_list(opts), do: Keyword.get(opts, key, default)

  defp fetch(opts, key, default) when is_map(opts) do
    Map.get(opts, key, Map.get(opts, Atom.to_string(key), default))
  end
end
