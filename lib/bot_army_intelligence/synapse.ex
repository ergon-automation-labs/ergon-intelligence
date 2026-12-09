defmodule BotArmyIntelligence.Synapse do
  @moduledoc """
  A signal-to-action edge between bots.

  A synapse is deliberately small and declarative:

      %{
        "name" => "trading.drawdown-to-gtd",
        "on" => %{"subject" => "trading.signal.*", "match" => %{"severity" => "critical"}},
        "then" => %{
          "subject" => "gtd.task.create",
          "payload" => %{
            "title" => "Review drawdown: $signal.payload.symbol",
            "priority" => "high"
          }
        }
      }

  `plan/2` matches an incoming signal and renders the action without touching
  the wire. `fire/3` executes the action through `Relay`, which means the
  subject still has to be on the relay allow-list and an execution action still
  needs an `Agency` approval. A synapse is permission to *propose* an action,
  not permission to bypass the policy plane.

  Signal payloads are copied only through explicit `$signal.` templates. There
  is no arbitrary expression language, no string interpolation of secrets, and
  a missing path is an error rather than an empty string.
  """

  alias BotArmyIntelligence.Relay
  alias BotArmyLibraryRuntime.Timestamp

  @schema_version "1.0"
  @kind "intelligence.synapse"
  @max_name_bytes 64
  @max_subject_bytes 256
  @max_payload_bytes 32_768
  @max_match_keys 8
  @signal_ref ~r/\$signal\.([A-Za-z0-9_]+(?:\.[A-Za-z0-9_]+)*)/

  @doc """
  Match `signal` against `synapse` and render the action payload.

  A non-match is a successful answer (`"matched" => false`), not an error: a
  signal that does not concern this synapse is ordinary traffic.
  """
  @spec plan(map(), map()) :: {:ok, map()} | {:error, term()}
  def plan(synapse, signal) when is_map(synapse) and is_map(signal) do
    with {:ok, synapse} <- validate(synapse),
         {:ok, signal_subject} <- signal_subject(signal),
         {:ok, signal_payload} <- signal_payload(signal) do
      cond do
        not Relay.subject_matches?(synapse["on"]["subject"], signal_subject) ->
          {:ok, non_match(synapse, signal_subject, "subject")}

        not payload_match?(synapse["on"]["match"], signal_payload) ->
          {:ok, non_match(synapse, signal_subject, "payload")}

        true ->
          with {:ok, rendered} <- render(synapse["then"]["payload"], signal) do
            {:ok,
             %{
               "schema_version" => @schema_version,
               "kind" => @kind,
               "matched" => true,
               "name" => synapse["name"],
               "signal" => %{"subject" => signal_subject},
               "action" => %{
                 "subject" => synapse["then"]["subject"],
                 "payload" => rendered,
                 "relay_allowed" => Relay.allowed?(synapse["then"]["subject"], Relay.allowlist())
               },
               "at" => Timestamp.utc_iso8601(DateTime.utc_now())
             }}
          end
      end
    end
  end

  def plan(_synapse, _signal), do: {:error, {:invalid, :synapse_or_signal}}

  @doc """
  Execute a matched synapse through `Relay`.

  Options are passed through where they matter: `:approval`, `:ticket`,
  `:timeout_ms`, `:now`, and `:allow`. `:request` is the Relay transport
  injection used by tests.
  """
  @spec fire(map(), map(), keyword()) :: {:ok, map()} | {:error, term()} | {:refused, term()}
  def fire(synapse, signal, opts \\ []) do
    case plan(synapse, signal) do
      {:ok, %{"matched" => false} = non_match} ->
        {:ok, Map.put(non_match, "fired", false)}

      {:ok, plan} ->
        request_opts =
          [
            approval: Keyword.get(opts, :approval),
            ticket: Keyword.get(opts, :ticket),
            timeout_ms: Keyword.get(opts, :timeout_ms),
            principal: Keyword.get(opts, :principal),
            trace_id: Keyword.get(opts, :trace_id),
            now: Keyword.get(opts, :now),
            allow: Keyword.get(opts, :allow),
            request: Keyword.get(opts, :request)
          ]
          |> Enum.reject(fn {_key, value} -> is_nil(value) end)

        case Relay.request(plan["action"]["subject"], plan["action"]["payload"], request_opts) do
          {:ok, result} ->
            {:ok, plan |> Map.put("fired", true) |> Map.put("relay", result)}

          other ->
            other
        end

      {:error, _} = error ->
        error
    end
  end

  @doc "Validate a synapse definition without a signal."
  @spec validate(map()) :: {:ok, map()} | {:error, term()}
  def validate(synapse) when is_map(synapse) do
    with {:ok, name} <- required_string(synapse, "name", @max_name_bytes),
         {:ok, on} <- required_map(synapse, "on"),
         {:ok, on_subject} <- required_string(on, "subject", @max_subject_bytes),
         {:ok, match} <- optional_match(on),
         {:ok, then} <- required_map(synapse, "then"),
         {:ok, action_subject} <- required_string(then, "subject", @max_subject_bytes),
         {:ok, payload} <- optional_payload(then) do
      {:ok,
       %{
         "name" => name,
         "on" => %{"subject" => on_subject, "match" => match},
         "then" => %{"subject" => action_subject, "payload" => payload}
       }}
    end
  end

  def validate(_synapse), do: {:error, {:invalid, :synapse}}

  @doc "Look up a dotted path in a nested map. Public so templates are testable."
  @spec get_path(map(), String.t()) :: {:ok, term()} | :error
  def get_path(map, path) when is_map(map) and is_binary(path) do
    path
    |> String.split(".", trim: true)
    |> Enum.reduce_while({:ok, map}, fn key, {:ok, current} ->
      case current do
        %{} when is_map_key(current, key) -> {:cont, {:ok, Map.fetch!(current, key)}}
        _ -> {:halt, :error}
      end
    end)
  end

  def get_path(_map, _path), do: :error

  defp signal_text(value, _path) when is_binary(value), do: {:ok, value}

  defp signal_text(value, _path) when is_number(value) or is_boolean(value),
    do: {:ok, to_string(value)}

  defp signal_text(_value, path), do: {:error, {:invalid_signal_value, path}}

  defp non_match(synapse, signal_subject, reason) do
    %{
      "schema_version" => @schema_version,
      "kind" => @kind,
      "matched" => false,
      "name" => synapse["name"],
      "signal" => %{"subject" => signal_subject},
      "reason" => reason
    }
  end

  defp signal_subject(signal) do
    case Map.get(signal, "subject") do
      subject when is_binary(subject) ->
        if String.trim(subject) == "",
          do: {:error, {:missing, :signal_subject}},
          else: {:ok, String.trim(subject)}

      _ ->
        {:error, {:missing, :signal_subject}}
    end
  end

  defp signal_payload(signal) do
    case Map.get(signal, "payload", %{}) do
      payload when is_map(payload) -> {:ok, payload}
      _ -> {:error, {:invalid, :signal_payload}}
    end
  end

  defp payload_match?(match, _payload) when map_size(match) == 0, do: true

  defp payload_match?(match, payload) do
    Enum.all?(match, fn {path, expected} ->
      case get_path(payload, path) do
        {:ok, actual} -> expected?(actual, expected)
        :error -> false
      end
    end)
  end

  defp expected?(actual, expected) when is_list(expected), do: actual in expected
  defp expected?(actual, expected), do: actual == expected

  defp render(value, signal) when is_binary(value) do
    @signal_ref
    |> Regex.scan(value, capture: :all_but_first)
    |> List.flatten()
    |> Enum.uniq()
    |> Enum.reduce_while({:ok, value}, fn path, {:ok, acc} ->
      with {:ok, found} <- get_path(signal, path),
           {:ok, text} <- signal_text(found, path) do
        {:cont, {:ok, String.replace(acc, "$signal.#{path}", text)}}
      else
        :error -> {:halt, {:error, {:missing_signal_path, path}}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp render(value, signal) when is_map(value) do
    value
    |> Enum.reduce_while({:ok, %{}}, fn {key, nested}, {:ok, acc} ->
      case render(nested, signal) do
        {:ok, rendered} -> {:cont, {:ok, Map.put(acc, key, rendered)}}
        error -> {:halt, error}
      end
    end)
    |> validate_rendered_size()
  end

  defp render(value, signal) when is_list(value) do
    value
    |> Enum.reduce_while({:ok, []}, fn nested, {:ok, acc} ->
      case render(nested, signal) do
        {:ok, rendered} -> {:cont, {:ok, [rendered | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, rendered} -> {:ok, Enum.reverse(rendered)}
      error -> error
    end
  end

  defp render(value, _signal), do: {:ok, value}

  defp validate_rendered_size({:ok, rendered}) do
    if byte_size(Jason.encode!(rendered)) <= @max_payload_bytes,
      do: {:ok, rendered},
      else: {:error, {:too_large, :payload, @max_payload_bytes}}
  end

  defp validate_rendered_size(error), do: error

  defp required_string(map, key, max) do
    case Map.get(map, key) do
      value when is_binary(value) ->
        value = String.trim(value)

        cond do
          value == "" -> {:error, {:missing, key}}
          byte_size(value) > max -> {:error, {:too_large, key, max}}
          true -> {:ok, value}
        end

      _ ->
        {:error, {:missing, key}}
    end
  end

  defp required_map(map, key) do
    case Map.get(map, key) do
      value when is_map(value) -> {:ok, value}
      _ -> {:error, {:missing, key}}
    end
  end

  defp optional_match(on) do
    case Map.get(on, "match", %{}) do
      match when is_map(match) and map_size(match) <= @max_match_keys -> {:ok, match}
      match when is_map(match) -> {:error, {:too_many, :match, @max_match_keys}}
      _ -> {:error, {:invalid, :match}}
    end
  end

  defp optional_payload(then) do
    case Map.get(then, "payload", %{}) do
      payload when is_map(payload) -> {:ok, payload}
      _ -> {:error, {:invalid, :payload}}
    end
  end
end
