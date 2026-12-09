defmodule BotArmyIntelligence.AgentStream do
  @moduledoc """
  The wire shape for an agent's progress stream.

  A running session publishes small, append-only progress events to
  `events.agent.stream.<session_id>`. The events are not a second mailbox and
  they are not durable: they are the live pulse a watcher can follow while a
  session is working. `SessionSubscription` is the subscriber that
  keeps a bounded recent window and relays a watched session's events to its
  watchers. Both live here, in the intelligence bot, because a stream and its
  window are one thing: the producer of a progress event and the process that
  remembers it moved together.

  The stream is deliberately narrow. It carries what changed, not a transcript:
  no prompts, no message bodies, no model output. A caller cannot choose its
  `at` timestamp; this module stamps it in UTC with an explicit offset.
  """

  alias BotArmyLibraryRuntime.NATS.Publisher
  alias BotArmyLibraryRuntime.Timestamp

  @schema_version "1.0"
  @kind "agent.stream.event"
  @subject_prefix "events.agent.stream."
  @watch_prefix "events.agent.watch."

  @events ~w(started progress blocked completed failed heartbeat)

  @max_session_id 128
  @max_task_id 128
  @max_repo 256
  @max_harness 64
  @max_summary 280
  @max_metadata_bytes 4_096
  @max_progress 100

  @session_id_re ~r/\A[A-Za-z0-9:._-]+\z/

  @type event :: %{required(String.t()) => term()}

  @doc "The schema version this module emits."
  @spec schema_version() :: String.t()
  def schema_version, do: @schema_version

  @doc "The event kind carried in every stream event."
  @spec kind() :: String.t()
  def kind, do: @kind

  @doc "The event names a stream may carry."
  @spec events() :: [String.t()]
  def events, do: @events

  @doc "The subject a session publishes its own progress to."
  @spec subject(String.t()) :: {:ok, String.t()} | {:error, term()}
  def subject(session_id) do
    with :ok <- validate_session_id(session_id) do
      {:ok, @subject_prefix <> session_id}
    end
  end

  @doc "The subject a watcher listens on for relayed progress."
  @spec watch_subject(String.t()) :: {:ok, String.t()} | {:error, term()}
  def watch_subject(session_id) do
    with :ok <- validate_session_id(session_id) do
      {:ok, @watch_prefix <> session_id}
    end
  end

  @doc "Whether a binary is a legal session id for a stream subject."
  @spec session_id?(term()) :: boolean()
  def session_id?(value), do: validate_session_id(value) == :ok

  @doc """
  Build and validate an event.

  Required: `session_id`, `event`, `summary`. Optional: `task_id`, `repo`,
  `harness`, `progress` (0..100), `metadata` (map, max 4 KiB encoded).
  `at` is always stamped here, never caller-chosen.
  """
  @spec build(map(), keyword()) :: {:ok, event()} | {:error, term()}
  def build(attrs, opts \\ []) when is_map(attrs) do
    attrs = stringify_keys(attrs)

    event = %{
      "schema_version" => @schema_version,
      "kind" => @kind,
      "session_id" => Map.get(attrs, "session_id"),
      "event" => Map.get(attrs, "event"),
      "summary" => Map.get(attrs, "summary"),
      "task_id" => Map.get(attrs, "task_id"),
      "repo" => Map.get(attrs, "repo"),
      "harness" => Map.get(attrs, "harness"),
      "progress" => Map.get(attrs, "progress"),
      "metadata" => Map.get(attrs, "metadata", %{}),
      "at" => timestamp(opts)
    }

    with {:ok, event} <- validate(event) do
      {:ok, event}
    end
  end

  @doc "Validate an already-built event. Does not add or replace `at`."
  @spec validate(term()) :: {:ok, event()} | {:error, term()}
  def validate(event) when is_map(event) do
    event = stringify_keys(event)

    with :ok <- require_string(event, "schema_version"),
         :ok <- require_value(event, "schema_version", @schema_version),
         :ok <- require_string(event, "kind"),
         :ok <- require_value(event, "kind", @kind),
         :ok <- validate_session_id(Map.get(event, "session_id")),
         :ok <- validate_event_name(Map.get(event, "event")),
         :ok <- validate_summary(Map.get(event, "summary")),
         :ok <- validate_optional_string(event, "task_id", @max_task_id),
         :ok <- validate_optional_string(event, "repo", @max_repo),
         :ok <- validate_optional_string(event, "harness", @max_harness),
         :ok <- validate_progress(Map.get(event, "progress")),
         :ok <- validate_metadata(Map.get(event, "metadata")),
         :ok <- validate_at(Map.get(event, "at")) do
      {:ok, event}
    end
  end

  def validate(_event), do: {:error, {:invalid, :event}}

  @doc """
  Publish a validated event to its session stream.

  This is a convenience for callers that already have a validated event. It
  uses the shared runtime publisher, so the army kill switch still applies.
  """
  @spec publish(event(), keyword()) :: :ok | {:error, term()}
  def publish(event, opts \\ []) do
    with {:ok, event} <- validate(event),
         {:ok, subject} <- subject(event["session_id"]) do
      # `Publisher.publish/3` answers `{:ok, subject}` or `{:error, reason}`; a bare `:ok`
      # clause here could never match, and dialyzer said so once this module moved into a
      # bot whose dialyzer gate is clean.
      case Publisher.publish(subject, event, opts) do
        {:ok, _} -> :ok
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @doc "Publish a raw attribute map after building it."
  @spec emit(map(), keyword()) :: {:ok, event()} | {:error, term()}
  def emit(attrs, opts \\ []) do
    with {:ok, event} <- build(attrs, opts),
         :ok <- publish(event, opts) do
      {:ok, event}
    end
  end

  defp timestamp(opts) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    Timestamp.utc_iso8601(now)
  end

  defp validate_session_id(value) when is_binary(value) do
    cond do
      byte_size(value) == 0 -> {:error, {:missing, "session_id"}}
      byte_size(value) > @max_session_id -> {:error, {:too_large, "session_id", @max_session_id}}
      not Regex.match?(@session_id_re, value) -> {:error, {:invalid, "session_id"}}
      true -> :ok
    end
  end

  defp validate_session_id(_), do: {:error, {:missing, "session_id"}}

  defp validate_event_name(value) when is_binary(value) do
    if value in @events do
      :ok
    else
      {:error, {:invalid, "event"}}
    end
  end

  defp validate_event_name(_), do: {:error, {:missing, "event"}}

  defp validate_summary(value) when is_binary(value) do
    cond do
      String.trim(value) == "" -> {:error, {:missing, "summary"}}
      byte_size(value) > @max_summary -> {:error, {:too_large, "summary", @max_summary}}
      true -> :ok
    end
  end

  defp validate_summary(_), do: {:error, {:missing, "summary"}}

  defp validate_optional_string(event, key, max) do
    case Map.get(event, key) do
      nil ->
        :ok

      value when is_binary(value) ->
        cond do
          String.trim(value) == "" -> {:error, {:invalid, key}}
          byte_size(value) > max -> {:error, {:too_large, key, max}}
          true -> :ok
        end

      _ ->
        {:error, {:invalid, key}}
    end
  end

  defp validate_progress(nil), do: :ok

  defp validate_progress(value) when is_integer(value) and value >= 0 and value <= @max_progress,
    do: :ok

  defp validate_progress(_), do: {:error, {:invalid, "progress"}}

  defp validate_metadata(nil), do: :ok

  defp validate_metadata(value) when is_map(value) do
    case Jason.encode(value) do
      {:ok, encoded} when byte_size(encoded) <= @max_metadata_bytes -> :ok
      {:ok, _} -> {:error, {:too_large, "metadata", @max_metadata_bytes}}
      {:error, _} -> {:error, {:invalid, "metadata"}}
    end
  end

  defp validate_metadata(_), do: {:error, {:invalid, "metadata"}}

  defp validate_at(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, _datetime, _offset} -> :ok
      {:error, :missing_offset} -> {:error, {:invalid_time, :missing_offset}}
      {:error, _} -> {:error, {:invalid, "at"}}
    end
  end

  defp validate_at(_), do: {:error, {:missing, "at"}}

  defp require_string(event, key) do
    case Map.get(event, key) do
      value when is_binary(value) and value != "" -> :ok
      _ -> {:error, {:missing, key}}
    end
  end

  defp require_value(event, key, expected) do
    if Map.get(event, key) == expected do
      :ok
    else
      {:error, {:invalid, key}}
    end
  end

  defp stringify_keys(map) when is_map(map) do
    Map.new(map, fn
      {key, value} when is_atom(key) -> {Atom.to_string(key), value}
      {key, value} -> {key, value}
    end)
  end
end
