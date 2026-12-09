defmodule BotArmyIntelligence.Relay do
  @moduledoc """
  Governed inter-bot request: agency with a leash.

  Bots may ask other bots for facts, but "can make a NATS request" is not a
  capability a model should hold by default. Every call goes through three
  gates:

    1. **A subject allow-list.** Exact subjects or NATS-token patterns
       (`gtd.task.*`, `system.health.>`). No `$` subjects, no reply inboxes, no
       whitespace, no unbounded wildcards in the request itself.
    2. **Agency classification.** The request's subject is classified by
       `Agency` (the final action token decides synthesis vs. execution). Reads
       and checks pass; writes, sends, deploys, and mutations require an
       explicit approval with an owner, a scope, and a future expiry.
    3. **A bounded timeout.** A relayed request cannot hold the caller open for
       longer than 30 seconds; the caller's own deadline still wins.

  A caller that is building a chain presents a `Governor` ticket. The relay
  advances it one hop, refuses a loop or an expired trace, and returns the
  child ticket so the next bot can continue the same trace. A request without
  a ticket stays a single hop; the bridge's `relay.request` handler opens a
  fresh trace for those callers.

  The actual transport is `BotArmyLibraryRuntime.NATS.Publisher.request/3`,
  which already carries the kill switch, tracing, correlation, retries, and
  circuit-breaker support. This module does not reimplement that. It adds the
  policy that says whether the request may be made at all.

  The allow-list comes from
  `config :bot_army_intelligence, :intelligence_relay_allowlist`:

      config :bot_army_intelligence, :intelligence_relay_allowlist,
        ["gtd.task.*", "gtd.project.*", "bridge.system.fact"]

  If it is unset, the list is empty and refuses everything. A governed
  capability that is on by accident is not governed.
  """

  alias BotArmyIntelligence.{Governor, Policy}
  alias BotArmyLibraryRuntime.{NATS.Publisher, Timestamp}

  @default_timeout_ms 10_000
  @min_timeout_ms 500
  @max_timeout_ms 30_000
  @max_subject_bytes 256
  @invalid ~r/[\s>$]/

  @doc """
  Make an allow-listed inter-bot request.

  Options: `:allow` (list of patterns), `:approval`, `:timeout_ms`, `:now`,
  `:ticket` (a Governor ticket to advance), `:governor` (server for tests), and
  `:request` (`subject, payload, opts` function for tests).
  """
  @spec request(String.t(), map(), keyword()) ::
          {:ok, map()} | {:error, term()} | {:refused, term()}
  def request(subject, payload, opts \\ [])

  def request(subject, payload, opts) when is_binary(subject) and is_map(payload) do
    with {:ok, subject} <- validate_subject(subject),
         :ok <- allowed(subject, opts),
         {:ok, action} <- action(subject, opts),
         {:ok, trace} <- trace_binding(subject, opts),
         {:ok, verdict} <- authorize(action, trace, opts),
         {:ok, governed} <- govern(subject, opts),
         {:ok, response} <- perform(subject, payload, opts, governed) do
      {:ok,
       %{
         "subject" => subject,
         "action" => action,
         "mode" => Atom.to_string(verdict.mode),
         "may_execute" => verdict.may_execute,
         "response" => response,
         "ticket" => ticket(governed),
         "governor" => governor_summary(governed),
         "at" => Timestamp.utc_iso8601(DateTime.utc_now())
       }
       |> Map.merge(principal_fields(verdict))}
    end
  end

  def request(subject, _payload, _opts) when not is_binary(subject),
    do: {:refused, :invalid_subject}

  def request(_subject, _payload, _opts), do: {:refused, :invalid_payload}

  @doc "Whether a subject is allowed by a list of exact or token patterns."
  @spec allowed?(String.t(), [String.t()]) :: boolean()
  def allowed?(subject, patterns) when is_binary(subject) and is_list(patterns) do
    Enum.any?(patterns, &subject_matches?(&1, subject))
  end

  def allowed?(_, _), do: false

  @doc "The allow-list in use for this process."
  @spec allowlist(keyword()) :: [String.t()]
  def allowlist(opts \\ []) do
    Keyword.get(opts, :allow) ||
      Application.get_env(:bot_army_intelligence, :intelligence_relay_allowlist, [])
  end

  @doc "NATS-token pattern matching: `*` is one token, `>` is one or more."
  @spec subject_matches?(String.t(), String.t()) :: boolean()
  def subject_matches?(pattern, subject)
      when is_binary(pattern) and is_binary(subject) do
    match_tokens(String.split(pattern, "."), String.split(subject, "."))
  end

  def subject_matches?(_, _), do: false

  defp match_tokens([">"], [_ | _]), do: true
  defp match_tokens([">"], []), do: false
  defp match_tokens(["*" | rest], [_ | subject]), do: match_tokens(rest, subject)
  defp match_tokens([same | rest], [same | subject]), do: match_tokens(rest, subject)
  defp match_tokens([], []), do: true
  defp match_tokens(_, _), do: false

  defp trace_binding(subject, opts) do
    case Keyword.get(opts, :ticket) do
      nil ->
        {:ok, Keyword.get(opts, :trace_id)}

      ticket ->
        governor = Keyword.get(opts, :governor, Governor)

        case Governor.check(ticket, subject,
               name: governor,
               now: Keyword.get(opts, :now),
               secret: Keyword.get(opts, :secret)
             ) do
          {:ok, %{"remaining_ms" => remaining}} when remaining < @min_timeout_ms ->
            {:refused, {:ticket_expires_too_soon, remaining}}

          {:ok, view} ->
            # The ticket is signed. Its trace id is the only trace a principal
            # can be frozen on here; a caller-supplied trace id cannot route
            # around it.
            {:ok, view["trace_id"]}

          other ->
            other
        end
    end
  end

  defp authorize(action, trace, opts) do
    request = %{"action" => action, "approval" => Keyword.get(opts, :approval)}
    request = Map.put(request, "trace_id", trace)

    case Keyword.get(opts, :principal) do
      nil ->
        # The legacy path is still a policy path: a required action must be
        # refused even when the caller supplies no principal. Policy with a
        # nil token delegates to Agency unless a principal is required.
        Policy.authorize(nil, request,
          now: Keyword.get(opts, :now, DateTime.utc_now()),
          require_principal:
            Keyword.get(opts, :require_principal, Policy.require_principal?()) || false,
          required_actions: Keyword.get(opts, :required_actions, Policy.required_actions()) || []
        )

      token ->
        Policy.authorize(token, request,
          policy: Keyword.get(opts, :policy) || Policy,
          now: Keyword.get(opts, :now, DateTime.utc_now()),
          secret: Keyword.get(opts, :secret)
        )
    end
  end

  defp principal_fields(%{principal: principal, policy: policy}) do
    %{"principal" => principal, "policy" => policy}
  end

  defp principal_fields(_), do: %{}

  defp validate_subject(subject) do
    subject = String.trim(subject)

    cond do
      subject == "" ->
        {:refused, :empty_subject}

      byte_size(subject) > @max_subject_bytes ->
        {:refused, {:subject_too_long, @max_subject_bytes}}

      Regex.match?(@invalid, subject) ->
        {:refused, {:invalid_subject, subject}}

      String.contains?(subject, "..") or String.starts_with?(subject, ".") or
          String.ends_with?(subject, ".") ->
        {:refused, {:invalid_subject, subject}}

      true ->
        {:ok, subject}
    end
  end

  defp allowed(subject, opts) do
    if allowed?(subject, allowlist(opts)),
      do: :ok,
      else: {:refused, {:subject_not_allowed, subject}}
  end

  defp action(subject, _opts), do: {:ok, subject}

  defp govern(subject, opts) do
    case Keyword.get(opts, :ticket) do
      nil ->
        {:ok, nil}

      ticket ->
        governor = Keyword.get(opts, :governor, Governor)

        case Governor.step(ticket, subject,
               name: governor,
               now: Keyword.get(opts, :now),
               secret: Keyword.get(opts, :secret)
             ) do
          {:ok, view} ->
            if view["remaining_ms"] >= @min_timeout_ms,
              do: {:ok, view},
              else: {:refused, {:ticket_expires_too_soon, view["remaining_ms"]}}

          other ->
            other
        end
    end
  end

  defp perform(subject, payload, opts, governed) do
    timeout = timeout(opts, governed)
    requester = Keyword.get(opts, :request, &Publisher.request/3)

    case requester.(subject, payload, timeout_ms: timeout) do
      {:ok, response} -> {:ok, response}
      {:error, reason} -> {:error, {:relay_failed, subject, reason}}
      other -> {:error, {:relay_failed, subject, other}}
    end
  end

  defp ticket(nil), do: nil
  defp ticket(view), do: view["ticket"]

  defp governor_summary(nil), do: nil

  defp governor_summary(view) do
    Map.take(view, [
      "trace_id",
      "depth",
      "hops",
      "visited",
      "opened_at",
      "expires_at",
      "remaining_ms"
    ])
  end

  defp timeout(opts, nil), do: timeout(opts)

  defp timeout(opts, %{"remaining_ms" => remaining}) when is_integer(remaining) do
    min(timeout(opts), max(remaining, @min_timeout_ms))
  end

  defp timeout(opts, _governed), do: timeout(opts)

  defp timeout(opts) do
    case Keyword.get(opts, :timeout_ms, @default_timeout_ms) do
      value when is_integer(value) -> value |> max(@min_timeout_ms) |> min(@max_timeout_ms)
      _ -> @default_timeout_ms
    end
  end
end
