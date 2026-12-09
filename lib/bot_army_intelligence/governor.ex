defmodule BotArmyIntelligence.Governor do
  @moduledoc """
  The leash for autonomous synapses: signed tickets, TTLs, and loop detection.

  Sprint 2 made an inter-bot request possible. This module makes a *chain* of
  requests safe. A caller opens a ticket, and every hop carries it forward. The
  ticket is signed so a caller cannot reset the depth, extend the expiry, or
  erase the visited subjects.

  A ticket is intentionally small and self-describing:

      %{
        "v" => 1,
        "trace_id" => "...",
        "depth" => 0,
        "hops" => 0,
        "visited" => ["gtd.task.get"],
        "opened_at" => "2026-11-17T16:00:00Z",
        "expires_at" => "2026-11-17T16:02:00Z",
        "origin" => "bridge.relay"
      }

  The wire form is `v1.<base64url-json>.<hmac>`. The HMAC secret is read from
  `config :bot_army_intelligence, :intelligence_governor_secret`, or generated
  once per VM when unset. A ticket generated on one node is therefore not
  accepted on another unless the secret is configured consistently.

  This module is a **policy plane**, not a transport. It does not make the
  request; `Relay` does. It refuses:

    * a ticket past its absolute `expires_at`;
    * a chain deeper than `max_depth` or longer than `max_hops`;
    * a subject already in `visited` (recursive loop);
    * a ticket with a bad signature or malformed claims;
    * a new trace when `max_active` traces are already open.

  `status/1` reports open traces without payloads or message bodies.
  """

  use GenServer

  alias BotArmyLibraryRuntime.Timestamp

  @default_ttl_ms 120_000
  @min_ttl_ms 1_000
  @max_ttl_ms 600_000
  @default_max_depth 5
  @max_max_depth 12
  @default_max_hops 64
  @max_max_hops 256
  @default_max_visited 32
  @max_max_visited 128
  @default_max_active 1_000
  @max_max_active 10_000
  @max_subject_bytes 256
  @max_trace_id_bytes 128
  @max_origin_bytes 128
  @invalid_subject ~r/[\s>$*]/
  @prune_interval_ms 60_000
  @call_timeout_ms 5_000

  @type name :: GenServer.server()

  @doc false
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Open a new trace and return its signed ticket.

  Options: `:trace_id`, `:origin`, `:ttl_ms`, `:now`, `:secret`, `:name`, plus
  the limit options in `limits/1`. `:now` is for tests; the wire never supplies
  it.
  """
  @spec open(keyword()) :: {:ok, map()} | {:refused, term()}
  def open(opts \\ []), do: call(Keyword.get(opts, :name, __MODULE__), {:open, opts})

  @doc """
  Verify a ticket for `subject` without advancing it.

  Returns the current ticket view. It never changes the trace.
  """
  @spec check(String.t(), String.t(), keyword()) :: {:ok, map()} | {:refused, term()}
  def check(ticket, subject, opts \\ []),
    do: call(Keyword.get(opts, :name, __MODULE__), {:check, ticket, subject, opts})

  @doc """
  Advance a ticket one hop into `subject` and return the child ticket.

  The child keeps the parent's `trace_id`, `opened_at`, and `expires_at`; only
  `depth`, `hops`, and `visited` grow. A refusal never mutates the trace.
  """
  @spec step(String.t(), String.t(), keyword()) :: {:ok, map()} | {:refused, term()}
  def step(ticket, subject, opts \\ []),
    do: call(Keyword.get(opts, :name, __MODULE__), {:step, ticket, subject, opts})

  @doc """
  Read the open traces, bounded and without payloads.
  """
  @spec status(keyword()) :: {:ok, map()} | {:refused, term()}
  def status(opts \\ []), do: call(Keyword.get(opts, :name, __MODULE__), {:status, opts})

  @doc """
  The limits in force, for a caller that wants to plan before opening a trace.
  """
  @spec limits(keyword()) :: map()
  def limits(opts \\ []) do
    %{
      "ttl_ms" => ttl_ms(opts),
      "max_ttl_ms" => max_ttl_ms(opts),
      "max_depth" => max_depth(opts),
      "max_hops" => max_hops(opts),
      "max_visited" => max_visited(opts),
      "max_active" => max_active(opts)
    }
  end

  defp call(name, message) do
    GenServer.call(name, message, @call_timeout_ms)
  catch
    :exit, reason -> {:refused, {:governor_unavailable, reason}}
  end

  @impl true
  def init(opts) do
    tid = :ets.new(__MODULE__, [:set, :public, read_concurrency: true])
    Process.send_after(self(), :prune, @prune_interval_ms)
    {:ok, %{tid: tid, secret: Keyword.get(opts, :secret)}}
  end

  @impl true
  def handle_call({:open, opts}, _from, state) do
    now = now(opts)
    now_ms = unix_ms(now)

    if active_count(state.tid, now_ms) >= max_active(opts) do
      {:reply, {:refused, :too_many_traces}, state}
    else
      with {:ok, trace_id} <- trace_id(opts),
           {:ok, origin} <- origin(opts) do
        ttl = ttl_ms(opts)
        expires = DateTime.add(now, ttl, :millisecond)
        claims = claims(trace_id, origin, now, expires)
        token = sign(claims, secret(state, opts))

        :ets.insert(state.tid, {trace_id, claims, unix_ms(expires), now_ms})

        {:reply, {:ok, view(token, claims, ttl, opts)}, state}
      else
        {:refused, reason} -> {:reply, {:refused, reason}, state}
      end
    end
  end

  def handle_call({:check, ticket, subject, opts}, _from, state) do
    now = now(opts)
    now_ms = unix_ms(now)

    with {:ok, claims} <- verify(ticket, secret(state, opts)),
         :ok <- check_claims(claims, subject, now, opts) do
      expires = parse_time(claims["expires_at"])
      remaining = max(unix_ms(expires) - now_ms, 0)
      {:reply, {:ok, view(ticket, claims, remaining, opts)}, state}
    else
      {:refused, reason} -> {:reply, {:refused, reason}, state}
    end
  end

  def handle_call({:step, ticket, subject, opts}, _from, state) do
    now = now(opts)
    now_ms = unix_ms(now)

    with {:ok, claims} <- verify(ticket, secret(state, opts)),
         :ok <- check_claims(claims, subject, now, opts) do
      child =
        claims
        |> Map.put("depth", claims["depth"] + 1)
        |> Map.put("hops", claims["hops"] + 1)
        |> Map.put("visited", claims["visited"] ++ [subject])

      token = sign(child, secret(state, opts))
      expires_ms = unix_ms(parse_time(child["expires_at"]))
      opened_ms = unix_ms(parse_time(child["opened_at"]))
      :ets.insert(state.tid, {child["trace_id"], child, expires_ms, opened_ms})

      {:reply, {:ok, view(token, child, max(expires_ms - now_ms, 0), opts)}, state}
    else
      {:refused, reason} -> {:reply, {:refused, reason}, state}
    end
  end

  def handle_call({:status, opts}, _from, state) do
    now = now(opts)
    now_ms = unix_ms(now)
    prune(state.tid, now_ms)
    rows = :ets.tab2list(state.tid)
    limit = 50

    traces =
      rows
      |> Enum.sort_by(fn {_trace_id, _claims, _expires, opened} -> opened end, :desc)
      |> Enum.take(limit)
      |> Enum.map(fn {_trace_id, claims, _expires, _opened} ->
        %{
          "trace_id" => claims["trace_id"],
          "origin" => claims["origin"],
          "depth" => claims["depth"],
          "hops" => claims["hops"],
          "visited_count" => length(claims["visited"]),
          "opened_at" => claims["opened_at"],
          "expires_at" => claims["expires_at"],
          "remaining_ms" => max(unix_ms(parse_time(claims["expires_at"])) - now_ms, 0)
        }
      end)

    {:reply,
     {:ok,
      %{
        "as_of" => Timestamp.utc_iso8601(now),
        "active" => length(rows),
        "truncated" => length(rows) > limit,
        "traces" => traces,
        "limits" => limits(opts)
      }}, state}
  end

  @impl true
  def handle_info(:prune, state) do
    prune(state.tid, unix_ms(DateTime.utc_now()))
    Process.send_after(self(), :prune, @prune_interval_ms)
    {:noreply, state}
  end

  defp claims(trace_id, origin, now, expires) do
    %{
      "v" => 1,
      "trace_id" => trace_id,
      "depth" => 0,
      "hops" => 0,
      "visited" => [],
      "opened_at" => Timestamp.utc_iso8601(now),
      "expires_at" => Timestamp.utc_iso8601(expires),
      "origin" => origin
    }
  end

  defp view(token, claims, remaining, opts) do
    %{
      "ticket" => token,
      "trace_id" => claims["trace_id"],
      "origin" => claims["origin"],
      "depth" => claims["depth"],
      "hops" => claims["hops"],
      "visited" => claims["visited"],
      "opened_at" => claims["opened_at"],
      "expires_at" => claims["expires_at"],
      "remaining_ms" => remaining,
      "max_depth" => max_depth(opts),
      "max_hops" => max_hops(opts)
    }
  end

  defp check_claims(claims, subject, now, opts) do
    with :ok <- valid_claims(claims),
         {:ok, expires} <- parse_time_result(claims["expires_at"]),
         :ok <- unexpired(expires, now),
         :ok <- under_depth(claims, opts),
         :ok <- under_hops(claims, opts),
         :ok <- under_visited(claims, opts),
         {:ok, subject} <- valid_subject(subject),
         :ok <- not_visited(claims, subject) do
      :ok
    end
  end

  defp valid_claims(claims) do
    valid? =
      claims["v"] == 1 and is_binary(claims["trace_id"]) and
        is_integer(claims["depth"]) and claims["depth"] >= 0 and
        is_integer(claims["hops"]) and claims["hops"] >= 0 and
        is_list(claims["visited"]) and Enum.all?(claims["visited"], &is_binary/1) and
        is_binary(claims["opened_at"]) and is_binary(claims["expires_at"])

    if valid?, do: :ok, else: {:refused, :invalid_ticket}
  end

  defp unexpired(expires, now) do
    if DateTime.compare(expires, now) == :gt,
      do: :ok,
      else: {:refused, :expired}
  end

  defp under_depth(%{"depth" => depth}, opts) do
    max = max_depth(opts)

    if depth >= max,
      do: {:refused, {:too_deep, max}},
      else: :ok
  end

  defp under_hops(%{"hops" => hops}, opts) do
    max = max_hops(opts)

    if hops >= max,
      do: {:refused, {:too_many_hops, max}},
      else: :ok
  end

  defp under_visited(%{"visited" => visited}, opts) do
    max = max_visited(opts)

    if length(visited) >= max,
      do: {:refused, {:too_many_subjects, max}},
      else: :ok
  end

  defp not_visited(%{"visited" => visited}, subject) do
    if subject in visited,
      do: {:refused, {:loop_detected, subject}},
      else: :ok
  end

  defp valid_subject(subject) when is_binary(subject) do
    subject = String.trim(subject)

    cond do
      subject == "" ->
        {:refused, :invalid_subject}

      byte_size(subject) > @max_subject_bytes ->
        {:refused, {:subject_too_long, @max_subject_bytes}}

      Regex.match?(@invalid_subject, subject) ->
        {:refused, {:invalid_subject, subject}}

      String.contains?(subject, "..") or String.starts_with?(subject, ".") or
          String.ends_with?(subject, ".") ->
        {:refused, {:invalid_subject, subject}}

      true ->
        {:ok, subject}
    end
  end

  defp valid_subject(_), do: {:refused, :invalid_subject}

  defp trace_id(opts) do
    case Keyword.get(opts, :trace_id) do
      nil ->
        {:ok, UUID.uuid4()}

      value when is_binary(value) ->
        value = String.trim(value)

        cond do
          value == "" -> {:refused, :invalid_trace_id}
          byte_size(value) > @max_trace_id_bytes -> {:refused, :invalid_trace_id}
          Regex.match?(~r/\s/, value) -> {:refused, :invalid_trace_id}
          true -> {:ok, value}
        end

      _ ->
        {:refused, :invalid_trace_id}
    end
  end

  defp origin(opts) do
    case Keyword.get(opts, :origin) do
      nil ->
        {:ok, "unknown"}

      value when is_binary(value) ->
        value = String.trim(value)

        cond do
          value == "" -> {:refused, :invalid_origin}
          byte_size(value) > @max_origin_bytes -> {:refused, :invalid_origin}
          true -> {:ok, value}
        end

      _ ->
        {:refused, :invalid_origin}
    end
  end

  defp sign(claims, secret) do
    encoded = claims |> Jason.encode!() |> Base.url_encode64(padding: false)
    signature = :crypto.mac(:hmac, :sha256, secret, encoded) |> Base.url_encode64(padding: false)
    "v1." <> encoded <> "." <> signature
  end

  defp verify(token, secret) when is_binary(token) do
    with ["v1", encoded, signature] <- String.split(token, ".", parts: 3),
         true <- secure_compare(signature, hmac(encoded, secret)),
         {:ok, json} <- Base.url_decode64(encoded, padding: false),
         {:ok, claims} when is_map(claims) <- Jason.decode(json) do
      {:ok, claims}
    else
      _ -> {:refused, :invalid_ticket}
    end
  end

  defp verify(_, _), do: {:refused, :invalid_ticket}

  defp hmac(encoded, secret) do
    :crypto.mac(:hmac, :sha256, secret, encoded) |> Base.url_encode64(padding: false)
  end

  defp secure_compare(left, right) when byte_size(left) == byte_size(right) do
    left
    |> :binary.bin_to_list()
    |> Enum.zip(:binary.bin_to_list(right))
    |> Enum.reduce(0, fn {a, b}, acc -> Bitwise.bor(acc, Bitwise.bxor(a, b)) end)
    |> Kernel.==(0)
  end

  defp secure_compare(_, _), do: false

  defp secret(%{secret: secret}, _opts) when is_binary(secret), do: secret
  defp secret(_state, opts), do: Keyword.get(opts, :secret) || configured_secret() || vm_secret()

  defp configured_secret do
    case Application.get_env(:bot_army_intelligence, :intelligence_governor_secret) do
      secret when is_binary(secret) and byte_size(secret) > 0 -> secret
      _ -> nil
    end
  end

  defp vm_secret do
    key = {__MODULE__, :secret}

    case :persistent_term.get(key, :undefined) do
      :undefined ->
        secret = :crypto.strong_rand_bytes(32)
        :persistent_term.put(key, secret)
        secret

      secret ->
        secret
    end
  end

  defp now(opts) do
    case Keyword.get(opts, :now) do
      %DateTime{} = now -> now
      _ -> DateTime.utc_now()
    end
  end

  defp parse_time(value) do
    case DateTime.from_iso8601(value) do
      {:ok, dt, _offset} -> dt
      _ -> DateTime.utc_now()
    end
  end

  defp parse_time_result(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, dt, _offset} -> {:ok, dt}
      _ -> {:refused, :invalid_ticket}
    end
  end

  defp parse_time_result(_), do: {:refused, :invalid_ticket}

  defp unix_ms(%DateTime{} = dt), do: DateTime.to_unix(dt, :millisecond)

  defp active_count(tid, now_ms) do
    prune(tid, now_ms)
    :ets.info(tid, :size)
  end

  defp prune(tid, now_ms) do
    :ets.select_delete(tid, [{{:_, :_, :"$1", :_}, [{:<, :"$1", now_ms}], [true]}])
  end

  defp ttl_ms(opts) do
    value = Keyword.get(opts, :ttl_ms, @default_ttl_ms)
    value = if is_integer(value), do: value, else: @default_ttl_ms
    value |> max(@min_ttl_ms) |> min(max_ttl_ms(opts))
  end

  defp max_ttl_ms(opts) do
    clamp(Keyword.get(opts, :max_ttl_ms), @default_ttl_ms, @min_ttl_ms, @max_ttl_ms)
  end

  defp max_depth(opts) do
    clamp(Keyword.get(opts, :max_depth), @default_max_depth, 1, @max_max_depth)
  end

  defp max_hops(opts) do
    clamp(Keyword.get(opts, :max_hops), @default_max_hops, 1, @max_max_hops)
  end

  defp max_visited(opts) do
    clamp(Keyword.get(opts, :max_visited), @default_max_visited, 1, @max_max_visited)
  end

  defp max_active(opts) do
    clamp(Keyword.get(opts, :max_active), @default_max_active, 1, @max_max_active)
  end

  defp clamp(value, _default, minimum, maximum) when is_integer(value),
    do: value |> max(minimum) |> min(maximum)

  defp clamp(_value, default, _minimum, _maximum), do: default
end
