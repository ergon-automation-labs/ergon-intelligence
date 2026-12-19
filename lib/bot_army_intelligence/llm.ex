defmodule BotArmyIntelligence.LLM do
  @moduledoc """
  One synchronous chat turn against the fleet's LLM gateway.

  The transport is `BotArmyLibraryRuntime.NATS.Publisher.request/3`, the same one
  `Relay`, `Gate`, `CognitiveRedundancy` and the sovereign watchdog use. This bot
  used to carry its own publisher (`BotArmyIntelligence.NATS.Publisher`) that spoke
  to a `nats-gateway` HTTP host; when that host left the fleet the module kept
  compiling, kept being deployed, and answered every call
  `%Req.TransportError{reason: :nxdomain}` (2026-12-19). One publisher per fleet is
  the rule; a second one is a place for the wire to drift out of sight.

  The reply is the gateway's own body — `%{"content" => ..., "model_used" => ...}` —
  not the request envelope the bridge wraps around it. `answer/1` reads both, and
  answers `{:error, {:unexpected_llm_reply, body}}` for anything else, so a caller
  learns the shape changed instead of reading a `nil` as an empty answer.

  `:ollama_node` is passed through for a node that is `explicit_only`: naming the
  model is not enough to reach mini, and the default chain asks air's daemon first
  (2026-12-19: `qwen4` — mini-only — came back `{:http_error, 404}` from air in
  9 ms, and the gate reported `:no_providers_available` for a model that was up).
  """

  require Logger

  alias BotArmyLibraryRuntime.NATS.Publisher

  @default_timeout_ms 60_000

  @doc """
  Ask `model` one question and return its answer.

  `opts`:
    * `:ollama_node` - the node that holds the model, when it is not the default one
    * `:timeout_ms`  - how long to wait for the gateway (default #{@default_timeout_ms})
    * `:request`     - the transport, `fn subject, payload, opts -> ... end`
      (default `&BotArmyLibraryRuntime.NATS.Publisher.request/3`)
  """
  @spec request_chat(String.t(), String.t(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def request_chat(model, prompt, opts \\ []) do
    request = Keyword.get(opts, :request, &Publisher.request/3)

    payload =
      %{
        "model" => model,
        "messages" => [%{"role" => "user", "content" => prompt}],
        "response_format" => %{"type" => "json_object"}
      }
      |> put_present("ollama_node", Keyword.get(opts, :ollama_node))

    case request.("llm.request.chat", payload,
           timeout_ms: Keyword.get(opts, :timeout_ms, @default_timeout_ms)
         ) do
      # A degraded answer is a sentence written by the fallback, not by the model.
      # Returning it as content is how a caller ends up parsing prose as JSON and
      # blaming its own prompt.
      {:ok, %{"degraded" => true} = body} ->
        Logger.warning("LLM request degraded: #{inspect(body["degrade_reason"])}")
        {:error, {:llm_degraded, body["degrade_reason"]}}

      {:ok, body} ->
        answer(body)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp put_present(payload, _key, nil), do: payload
  defp put_present(payload, _key, ""), do: payload
  defp put_present(payload, key, value), do: Map.put(payload, key, value)

  defp answer(text) when is_binary(text), do: {:ok, text}
  defp answer(%{"content" => content} = _body) when is_binary(content), do: {:ok, content}
  defp answer(%{"ok" => false, "error" => error}), do: {:error, error}
  defp answer(%{"ok" => true, "data" => data}), do: answer(data)
  defp answer(other), do: {:error, {:unexpected_llm_reply, other}}
end
