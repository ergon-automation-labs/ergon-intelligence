defmodule BotArmyIntelligence.Envelope do
  @moduledoc """
  The shared language for asynchronous **findings** and synchronous **requests**.

  Two verbs, two shapes, one schema version:

    * a **finding** is a discovery. It is published, not answered, and it never
      carries a reply inbox. Other bots may cite it, refute it, or ignore it.
    * a **request** is a collaboration attempt. It names a target subject, an
      action, and a payload, and it expects a reply. `reply/3` turns a finding
      into the answer to a request by carrying the request's id and correlation.

  The distinction is the whole point: an asynchronous finding must not be
  mistaken for work someone is waiting on, and a request must not be filed as a
  passive observation. `expects_reply` is computed here, not supplied by the
  caller.

  Validation is strict where a wrong value would be silently misread (kind,
  confidence, timestamps) and bounded where an unbounded value would become a
  KV or mailbox problem (statement, payload, metadata, tags). Secrets are not
  redacted here — this is a wire shape, not an audit log; the Thinking Registry
  owns redaction.
  """

  alias BotArmyLibraryRuntime.Timestamp

  @schema_version "1.0"
  @max_statement 8_192
  @max_payload_bytes 32_768
  @max_metadata_bytes 16_384
  @max_tags 20
  @max_tag 64
  @priorities ~w(low normal high critical)

  @type envelope :: map()

  @doc "The schema version written into every envelope."
  @spec schema_version() :: String.t()
  def schema_version, do: @schema_version

  @doc """
  Build a finding.

  Required: `statement`. Optional: `confidence` (0..1), `tags`, `evidence`,
  `source`, `observed_at`, `observed_by`, `in_reply_to`, `metadata`. The
  caller may pass `:now` to pin `created_at` in tests.
  """
  @spec finding(map(), keyword()) :: {:ok, envelope()} | {:error, term()}
  def finding(attrs, opts \\ [])

  def finding(attrs, opts) when is_map(attrs) do
    with {:ok, statement} <- text(attrs, :statement, @max_statement),
         {:ok, confidence} <- confidence(fetch(attrs, :confidence)),
         {:ok, tags} <- tags(fetch(attrs, :tags)),
         {:ok, observed_at} <- iso(fetch(attrs, :observed_at)),
         {:ok, metadata} <- metadata(fetch(attrs, :metadata)),
         {:ok, evidence} <- string_list(fetch(attrs, :evidence), 50, @max_statement),
         {:ok, id} <- identity(attrs, :id),
         {:ok, correlation_id} <- identity(attrs, :correlation_id),
         {:ok, created_at} <- created_at(attrs, opts) do
      {:ok,
       base("finding", id, correlation_id, created_at, attrs)
       |> Map.merge(%{
         "statement" => statement,
         "confidence" => confidence,
         "tags" => tags,
         "evidence" => evidence,
         "expects_reply" => false,
         "in_reply_to" => blank(fetch(attrs, :in_reply_to)),
         "observed_at" => observed_at,
         "metadata" => metadata
       })}
    end
  end

  def finding(_attrs, _opts), do: {:error, :malformed_envelope}

  @doc """
  Build a request.

  Required: `target` (a NATS subject) and `action`. Optional: `payload`
  (map, max 32 KiB encoded), `reply_to`, `deadline`, `priority` (low / normal /
  high / critical), `metadata`.
  """
  @spec request(map(), keyword()) :: {:ok, envelope()} | {:error, term()}
  def request(attrs, opts \\ [])

  def request(attrs, opts) when is_map(attrs) do
    with {:ok, target} <- text(attrs, :target, 256),
         {:ok, action} <- text(attrs, :action, 128),
         {:ok, payload} <- payload(fetch(attrs, :payload), @max_payload_bytes),
         {:ok, deadline} <- iso(fetch(attrs, :deadline)),
         {:ok, metadata} <- metadata(fetch(attrs, :metadata)),
         {:ok, priority} <- priority(fetch(attrs, :priority)),
         {:ok, id} <- identity(attrs, :id),
         {:ok, correlation_id} <- identity(attrs, :correlation_id),
         {:ok, created_at} <- created_at(attrs, opts) do
      {:ok,
       base("request", id, correlation_id, created_at, attrs)
       |> Map.merge(%{
         "target" => target,
         "action" => action,
         "payload" => payload,
         "deadline" => deadline,
         "priority" => priority,
         "reply_to" => blank(fetch(attrs, :reply_to)),
         "expects_reply" => true,
         "metadata" => metadata
       })}
    end
  end

  def request(_attrs, _opts), do: {:error, :malformed_envelope}

  @doc """
  Build the finding that answers a request.

  The answer carries the request's `id` in `in_reply_to` and the request's
  `correlation_id`, so a chain of hops stays attributable without the answer
  inventing a new correlation.
  """
  @spec reply(envelope(), map(), keyword()) :: {:ok, envelope()} | {:error, term()}
  def reply(request, attrs, opts \\ []) when is_map(request) and is_map(attrs) do
    with {:ok, finding} <- finding(attrs, opts) do
      {:ok,
       finding
       |> Map.put("in_reply_to", request["id"] || fetch(request, :id))
       |> Map.put("correlation_id", request["correlation_id"] || request["id"])}
    end
  end

  @doc "Validate and normalize an existing envelope without changing its identity."
  @spec validate(map()) :: {:ok, envelope()} | {:error, term()}
  def validate(%{"kind" => "finding"} = envelope), do: finding(envelope)
  def validate(%{"kind" => "request"} = envelope), do: request(envelope)
  def validate(%{"kind" => kind}) when is_binary(kind), do: {:error, {:unknown_kind, kind}}
  def validate(_), do: {:error, :unknown_kind}

  @doc "Encode an envelope after validation."
  @spec encode(map()) :: {:ok, String.t()} | {:error, term()}
  def encode(envelope) do
    with {:ok, validated} <- validate(envelope) do
      Jason.encode(validated)
    end
  end

  @doc "Decode and validate a JSON envelope."
  @spec decode(String.t()) :: {:ok, envelope()} | {:error, term()}
  def decode(binary) when is_binary(binary) do
    case Jason.decode(binary) do
      {:ok, map} when is_map(map) -> validate(map)
      {:ok, _} -> {:error, :malformed_envelope}
      {:error, reason} -> {:error, {:invalid_json, reason}}
    end
  end

  def decode(_), do: {:error, :malformed_envelope}

  @doc "Whether the envelope expects a reply."
  @spec expects_reply?(map()) :: boolean()
  def expects_reply?(%{"kind" => "request"}), do: true
  def expects_reply?(_), do: false

  defp base(kind, id, correlation_id, created_at, attrs) do
    %{
      "schema_version" => @schema_version,
      "id" => id,
      "kind" => kind,
      "correlation_id" => correlation_id,
      "created_at" => created_at,
      "observed_at" => nil,
      "observed_by" => attrs |> fetch(:observed_by) |> blank(),
      "source" => attrs |> fetch(:source) |> blank(),
      "metadata" => %{}
    }
  end

  defp identity(attrs, key) do
    case fetch(attrs, key) do
      nil ->
        {:ok, UUID.uuid4()}

      value when is_binary(value) ->
        value = String.trim(value)

        cond do
          value == "" -> {:ok, UUID.uuid4()}
          byte_size(value) > 256 -> {:error, {:too_large, key, 256}}
          true -> {:ok, value}
        end

      _ ->
        {:error, {:invalid, key}}
    end
  end

  defp created_at(attrs, opts) do
    case fetch(attrs, :created_at) do
      nil -> {:ok, now_string(attrs, opts)}
      value -> iso(value)
    end
  end

  defp now_string(attrs, opts) do
    now = fetch(attrs, :now) || Keyword.get(opts, :now) || DateTime.utc_now()

    case iso(now) do
      {:ok, value} when is_binary(value) -> value
      _ -> Timestamp.utc_iso8601(DateTime.utc_now())
    end
  end

  defp text(attrs, key, max_bytes) do
    case fetch(attrs, key) do
      value when is_binary(value) ->
        value = String.trim(value)

        cond do
          value == "" -> {:error, {:missing, key}}
          byte_size(value) > max_bytes -> {:error, {:too_large, key, max_bytes}}
          true -> {:ok, value}
        end

      nil ->
        {:error, {:missing, key}}

      _ ->
        {:error, {:invalid, key}}
    end
  end

  defp confidence(nil), do: {:ok, nil}

  defp confidence(value) when is_number(value) and value >= 0 and value <= 1,
    do: {:ok, value}

  defp confidence(_), do: {:error, :invalid_confidence}

  defp tags(nil), do: {:ok, []}

  defp tags(values) when is_list(values) do
    with {:ok, tags} <- string_list(values, @max_tags, @max_tag) do
      {:ok, Enum.map(tags, &String.downcase/1)}
    end
  end

  defp tags(_), do: {:error, :invalid_tags}

  defp string_list(nil, _max_count, _max_bytes), do: {:ok, []}

  defp string_list(values, max_count, max_bytes) when is_list(values) do
    values = Enum.filter(values, &(is_binary(&1) and String.trim(&1) != ""))

    cond do
      length(values) > max_count ->
        {:error, :too_many_values}

      Enum.any?(values, &(byte_size(&1) > max_bytes)) ->
        {:error, :value_too_large}

      true ->
        {:ok, Enum.map(values, &String.trim/1)}
    end
  end

  defp string_list(_, _max_count, _max_bytes), do: {:error, :invalid_list}

  defp payload(value, max_bytes) do
    case value do
      nil ->
        {:ok, %{}}

      map when is_map(map) ->
        if encoded_size(map) <= max_bytes,
          do: {:ok, map},
          else: {:error, {:too_large, :payload, max_bytes}}

      _ ->
        {:error, {:invalid, :payload}}
    end
  end

  defp metadata(value) do
    case value do
      nil ->
        {:ok, %{}}

      map when is_map(map) ->
        if encoded_size(map) <= @max_metadata_bytes,
          do: {:ok, map},
          else: {:error, {:too_large, :metadata, @max_metadata_bytes}}

      _ ->
        {:error, {:invalid, :metadata}}
    end
  end

  defp encoded_size(value) do
    value |> Jason.encode!() |> byte_size()
  rescue
    _ -> 1_000_000
  end

  defp priority(nil), do: {:ok, "normal"}

  defp priority(value) when is_binary(value) do
    value = String.downcase(String.trim(value))
    if value in @priorities, do: {:ok, value}, else: {:error, {:invalid, :priority}}
  end

  defp priority(_), do: {:error, {:invalid, :priority}}

  defp iso(nil), do: {:ok, nil}

  defp iso(value) when is_struct(value, DateTime),
    do: {:ok, Timestamp.utc_iso8601(value)}

  defp iso(value) when is_struct(value, NaiveDateTime),
    do: {:ok, Timestamp.utc_iso8601(value)}

  defp iso(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} -> {:ok, Timestamp.utc_iso8601(datetime)}
      {:error, reason} -> {:error, {:invalid_time, reason}}
    end
  end

  defp iso(_), do: {:error, {:invalid_time, :not_a_time}}

  defp blank(nil), do: nil

  defp blank(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank(_), do: nil

  # `finding/2` and `request/2` both refuse a non-map before this is reached, so the
  # `map` here is the whole type. A second clause returning nil for "anything else" was
  # dead code dialyzer proved dead — the guard is the check, and it lives at the door.
  defp fetch(map, key) do
    Map.get(map, key) || Map.get(map, Atom.to_string(key))
  end
end
