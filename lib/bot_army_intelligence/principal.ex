defmodule BotArmyIntelligence.Principal do
  @moduledoc """
  A signed identity envelope for an agent acting through the bridge.

  Today most bridge requests carry a `"by"` string. That is a claim, not an
  identity: any caller can type another agent's name, and nothing revokes it.
  This module turns that claim into a short-lived, signed envelope:

      %{
        "v" => 1,
        "sub" => "agent:pi-nexus",
        "scopes" => ["read", "gtd.task.*"],
        "budget" => %{...},
        "nonce" => "…",
        "issued_at" => "2026-11-17T15:00:00Z",
        "expires_at" => "2026-11-17T16:00:00Z",
        "origin" => "operator"
      }

  The token is `p1.<base64url-json>.<hmac-sha256>`. The secret is held by the
  bridge (`:intelligence_policy_secret`, falling back to the Governor secret),
  never supplied on the wire. `issue/2` is a trusted-code API — there is
  deliberately no NATS subject that mints a principal, because a subject that
  mints any identity is a subject that mints `"*"`.

  A principal answers *who* and *what may this identity do*. It does not replace
  `Agency` approval for execution, the Relay allow-list, or the Governor trace.
  Those are separate axes, checked at the same boundary by `Policy`.
  """

  alias BotArmyLibraryRuntime.Timestamp

  @schema_version "1.0"
  @kind "intelligence.principal"
  @token_prefix "p1"
  @max_subject_bytes 128
  @max_origin_bytes 128
  @max_scopes 32
  @max_scope_bytes 128
  @max_nonce_bytes 128
  @default_ttl_ms 3_600_000
  @min_ttl_ms 1_000
  @max_ttl_ms 86_400_000
  @max_actions 100_000
  @max_writes 10_000
  @min_window_ms 1_000
  @max_window_ms 86_400_000

  @default_budget %{
    "actions" => 100,
    "writes" => 10,
    "window_ms" => 3_600_000,
    "actions_per_trace" => 25,
    "writes_per_trace" => 5
  }

  @doc """
  Issue a signed principal.

  `attrs` must include `sub`. Optional: `scopes` (default `[]`), `budget`,
  `expires_at` or `ttl_ms`, `origin`, `nonce`, `now`.
  """
  @spec issue(map() | keyword(), keyword()) :: {:ok, map()} | {:refused, term()}
  def issue(attrs, opts \\ []) do
    now = now(opts)

    with {:ok, subject} <- subject(attrs),
         {:ok, scopes} <- scopes(attrs),
         {:ok, budget} <- budget(attrs),
         {:ok, expires} <- expiry(attrs, opts, now),
         {:ok, origin} <- optional_text(attrs, :origin, @max_origin_bytes),
         {:ok, nonce} <- nonce(attrs) do
      claims = %{
        "schema_version" => @schema_version,
        "kind" => @kind,
        "v" => 1,
        "sub" => subject,
        "scopes" => scopes,
        "budget" => budget,
        "nonce" => nonce,
        "origin" => origin,
        "issued_at" => Timestamp.utc_iso8601(now),
        "expires_at" => Timestamp.utc_iso8601(expires)
      }

      token = sign(claims, secret(opts))

      {:ok,
       %{
         "token" => token,
         "claims" => claims,
         "summary" => summary(claims),
         "expires_at" => claims["expires_at"]
       }}
    end
  end

  @doc "Verify a principal token and return its claims."
  @spec verify(String.t(), keyword()) :: {:ok, map()} | {:refused, term()}
  def verify(token, opts \\ [])

  def verify(token, opts) when is_binary(token) do
    now = now(opts)

    with ["p1", encoded, signature] <- String.split(token, ".", parts: 3),
         true <- secure_compare(signature, hmac(encoded, secret(opts))),
         {:ok, json} <- Base.url_decode64(encoded, padding: false),
         {:ok, claims} when is_map(claims) <- Jason.decode(json),
         :ok <- valid_claims(claims),
         {:ok, expires} <- parse_time(claims["expires_at"]),
         :ok <- unexpired(expires, now) do
      {:ok, claims}
    else
      {:refused, reason} -> {:refused, reason}
      _ -> {:refused, :invalid_principal}
    end
  end

  def verify(_, _), do: {:refused, :invalid_principal}

  @doc "Whether the principal's scopes cover an action or subject."
  @spec scope?(map(), String.t()) :: boolean()
  def scope?(claims, action) when is_map(claims) and is_binary(action) do
    action = String.trim(action)
    scopes = claims["scopes"]

    is_list(scopes) and action != "" and Enum.any?(scopes, &scope_matches?(&1, action))
  end

  def scope?(_, _), do: false

  @doc "A payload-free view of the principal for status and replies."
  @spec summary(map()) :: map()
  def summary(claims) when is_map(claims) do
    Map.take(claims, [
      "sub",
      "scopes",
      "budget",
      "nonce",
      "origin",
      "issued_at",
      "expires_at"
    ])
  end

  @doc "The default budget for a principal that does not name one."
  def default_budget, do: @default_budget

  @doc "The secret used to sign principals in this process."
  def secret(opts \\ []) do
    Keyword.get(opts, :secret) || configured_secret() || vm_secret()
  end

  defp configured_secret do
    policy = Application.get_env(:bot_army_intelligence, :intelligence_policy_secret)
    governor = Application.get_env(:bot_army_intelligence, :intelligence_governor_secret)

    case {policy, governor} do
      {value, _} when is_binary(value) and byte_size(value) > 0 -> value
      {_, value} when is_binary(value) and byte_size(value) > 0 -> value
      _ -> nil
    end
  end

  defp vm_secret do
    key = {__MODULE__, :secret}

    case :persistent_term.get(key, :undefined) do
      :undefined ->
        value = :crypto.strong_rand_bytes(32)
        :persistent_term.put(key, value)
        value

      value ->
        value
    end
  end

  defp subject(attrs) do
    with {:ok, value} <- required_text(attrs, :sub, @max_subject_bytes) do
      if Regex.match?(~r/^[A-Za-z0-9][A-Za-z0-9:_.@+\/=-]*$/, value) do
        {:ok, value}
      else
        {:refused, {:invalid_subject, value}}
      end
    end
  end

  defp scopes(attrs) do
    case fetch(attrs, :scopes) do
      nil ->
        {:ok, []}

      values when is_list(values) and length(values) <= @max_scopes ->
        values
        |> Enum.map(&normalize_scope/1)
        |> collect_scopes()

      _ ->
        {:refused, {:invalid_scopes, @max_scopes}}
    end
  end

  defp normalize_scope(value) when is_binary(value), do: String.trim(value)
  defp normalize_scope(value) when is_atom(value), do: Atom.to_string(value)
  defp normalize_scope(_), do: nil

  defp collect_scopes(scopes) do
    cond do
      Enum.any?(scopes, &is_nil/1) ->
        {:refused, :invalid_scope}

      Enum.any?(scopes, &(&1 == "" or byte_size(&1) > @max_scope_bytes)) ->
        {:refused, :invalid_scope}

      Enum.any?(scopes, &Regex.match?(~r/\s/, &1)) ->
        {:refused, :invalid_scope}

      true ->
        {:ok, Enum.uniq(scopes)}
    end
  end

  defp budget(attrs) do
    raw = fetch(attrs, :budget)
    raw = if is_map(raw), do: raw, else: %{}

    {:ok,
     %{
       "actions" => clamp(fetch(raw, :actions), @default_budget["actions"], 1, @max_actions),
       "writes" => clamp(fetch(raw, :writes), @default_budget["writes"], 0, @max_writes),
       "window_ms" =>
         clamp(
           fetch(raw, :window_ms),
           @default_budget["window_ms"],
           @min_window_ms,
           @max_window_ms
         ),
       "actions_per_trace" =>
         clamp(
           fetch(raw, :actions_per_trace),
           @default_budget["actions_per_trace"],
           1,
           @max_actions
         ),
       "writes_per_trace" =>
         clamp(
           fetch(raw, :writes_per_trace),
           @default_budget["writes_per_trace"],
           0,
           @max_writes
         )
     }}
  end

  defp expiry(attrs, opts, now) do
    expires_at = fetch(attrs, :expires_at) || Keyword.get(opts, :expires_at)
    ttl_ms = fetch(attrs, :ttl_ms) || Keyword.get(opts, :ttl_ms)

    case expires_at do
      nil ->
        ttl = clamp(ttl_ms, @default_ttl_ms, @min_ttl_ms, @max_ttl_ms)
        {:ok, DateTime.add(now, ttl, :millisecond)}

      value ->
        with {:ok, expires} <- parse_time(value),
             :ok <- future(expires, now) do
          {:ok, expires}
        end
    end
  end

  defp future(expires, now) do
    if DateTime.compare(expires, now) == :gt,
      do: :ok,
      else: {:refused, :expired}
  end

  defp unexpired(expires, now) do
    if DateTime.compare(expires, now) == :gt,
      do: :ok,
      else: {:refused, :principal_expired}
  end

  defp nonce(attrs) do
    case fetch(attrs, :nonce) do
      nil ->
        {:ok, UUID.uuid4()}

      value when is_binary(value) ->
        value = String.trim(value)

        if value != "" and byte_size(value) <= @max_nonce_bytes,
          do: {:ok, value},
          else: {:refused, :invalid_nonce}

      _ ->
        {:refused, :invalid_nonce}
    end
  end

  defp valid_claims(claims) do
    with true <- claims["schema_version"] == @schema_version,
         true <- claims["kind"] == @kind,
         true <- claims["v"] == 1,
         true <- valid_subject?(claims["sub"]),
         true <- valid_scopes?(claims["scopes"]),
         true <- valid_budget?(claims["budget"]),
         true <- valid_text?(claims["nonce"], @max_nonce_bytes),
         true <- is_binary(claims["issued_at"]),
         true <- is_binary(claims["expires_at"]) do
      :ok
    else
      _ -> {:refused, :invalid_principal}
    end
  end

  defp valid_subject?(sub) do
    is_binary(sub) and sub != "" and byte_size(sub) <= @max_subject_bytes
  end

  defp valid_scopes?(scopes) when is_list(scopes) do
    length(scopes) <= @max_scopes and
      Enum.all?(scopes, &(is_binary(&1) and &1 != "" and byte_size(&1) <= @max_scope_bytes))
  end

  defp valid_scopes?(_), do: false

  defp valid_text?(value, max) do
    is_binary(value) and value != "" and byte_size(value) <= max
  end

  defp valid_budget?(budget) when is_map(budget) do
    Enum.all?(
      ["actions", "writes", "window_ms", "actions_per_trace", "writes_per_trace"],
      &is_integer(budget[&1])
    )
  end

  defp valid_budget?(_), do: false

  defp scope_matches?(pattern, action) when is_binary(pattern) and is_binary(action) do
    pattern == "*" or match_tokens(String.split(pattern, "."), String.split(action, "."))
  end

  defp scope_matches?(_, _), do: false

  defp match_tokens([">"], [_ | _]), do: true
  defp match_tokens([">"], []), do: false
  defp match_tokens(["*" | rest], [_ | action]), do: match_tokens(rest, action)
  defp match_tokens([same | rest], [same | action]), do: match_tokens(rest, action)
  defp match_tokens([], []), do: true
  defp match_tokens(_, _), do: false

  defp sign(claims, secret) do
    encoded = claims |> Jason.encode!() |> Base.url_encode64(padding: false)
    signature = hmac(encoded, secret)
    @token_prefix <> "." <> encoded <> "." <> signature
  end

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

  defp required_text(attrs, key, max) do
    case fetch(attrs, key) do
      value when is_binary(value) ->
        value = String.trim(value)

        if value != "" and byte_size(value) <= max,
          do: {:ok, value},
          else: {:refused, {:"invalid_#{key}", max}}

      _ ->
        {:refused, {:"invalid_#{key}", max}}
    end
  end

  defp optional_text(attrs, key, max) do
    case fetch(attrs, key) do
      nil -> {:ok, nil}
      value when is_binary(value) -> optional_text_value(value, key, max)
      _ -> {:refused, {:"invalid_#{key}", max}}
    end
  end

  defp optional_text_value(value, key, max) do
    value = String.trim(value)

    if value == "" or byte_size(value) > max,
      do: {:refused, {:"invalid_#{key}", max}},
      else: {:ok, value}
  end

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

  defp clamp(value, _default, minimum, maximum) when is_integer(value),
    do: value |> max(minimum) |> min(maximum)

  defp clamp(_value, default, _minimum, _maximum), do: default

  defp fetch(attrs, key) when is_map(attrs),
    do: Map.get(attrs, key) || Map.get(attrs, to_string(key))

  defp fetch(attrs, key) when is_list(attrs), do: Keyword.get(attrs, key)
  defp fetch(_, _), do: nil
end
