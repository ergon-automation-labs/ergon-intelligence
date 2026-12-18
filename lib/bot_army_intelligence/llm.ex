defmodule BotArmyIntelligence.LLM do
  @moduledoc """
  Client for the fleet's LLM gateway.
  """

  def request_chat(model, prompt) do
    # We publish a request and wait for the reply.
    # Since this is a internal bot call, we can use a simple NATS request/reply.
    payload = %{
      "model" => model,
      "messages" => [%{"role" => "user", "content" => prompt}],
      "response_format" => %{"type" => "json_object"}
    }

    case BotArmyIntelligence.NATS.Publisher.request(
           "llm.request.chat",
           Jason.encode!(payload),
           60_000
         ) do
      {:ok, body} ->
        # The llm bot returns an envelope; we want the result.
        case Jason.decode(body) do
          {:ok, %{"ok" => true, "data" => data}} -> {:ok, data}
          {:ok, %{"ok" => false, "error" => err}} -> {:error, err}
          _ -> {:error, "Unexpected LLM response format"}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end
end
