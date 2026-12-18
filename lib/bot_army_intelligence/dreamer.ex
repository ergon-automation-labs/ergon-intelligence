defmodule BotArmyIntelligence.Dreamer do
  @moduledoc """
  The Imagination-Driven Dream System.
  Synthesizes Right-Turns and Friction into novel architectural hypotheses.
  """

  alias BotArmyIntelligence.Domain.{RightTurns, Friction}
  alias BotArmyIntelligence.Dreamer.ComfyClient

  @model "qwen4:35b-a3b-q4_K_M"

  @doc """
  Triggers a dream cycle.
  """
  def dream do
    case harvest_context() do
      {:ok, context} ->
        case synthesize(context) do
          {:ok, synthesis} ->
            case visualize(Map.get(synthesis, "visual_prompt", "")) do
              {:ok, image_path} ->
                case publish(synthesis, image_path) do
                  {:ok, _} -> {:ok, synthesis["title"]}
                  {:error, reason} -> {:error, reason}
                end

              {:error, reason} ->
                {:error, reason}
            end

          {:error, reason} ->
            {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp harvest_context do
    turns = RightTurns.recent(limit: 20) |> RightTurns.render() || "No recent wins."

    friction =
      Friction.recent(limit: 20)
      |> Enum.map(fn p -> "#{p["friction_class"]}: #{p["reason"]}" end)
      |> Enum.join("\n") || "No recent friction."

    {:ok,
     %{
       "right_turns" => turns,
       "friction_points" => friction
     }}
  end

  defp synthesize(context) do
    prompt = """
    You are the Architect of the Bot Army. I will provide you with the recent 'Right Turns' (wins) and 'Friction Points' (pains) of the fleet.
    Your goal is to synthesize these into a 'Dream'—a novel, imaginative architectural or cognitive shift that could propel the system forward.

    The dream must not be a simple bug fix, but a shift in *how* the system thinks or operates.

    Output your response as a JSON object with:
    1. `title`: An evocative title for the dream.
    2. `priority`: low, normal, high, or urgent.
    3. `context`: A synthesis of the Right Turns and Friction that led to this idea.
    4. `proposed_action`: A concrete plan to implement this shift.
    5. `verification`: How we know the dream is realized.
    6. `visual_prompt`: A detailed, vivid prompt for a generative AI image (ComfyUI) that captures the *essence* of this architectural shift as a visual metaphor. Use a cyberpunk/blueprint/ethereal aesthetic.
    7. `tags`: A list of relevant tags.

    Here is the context:
    Right Turns:
    #{context["right_turns"]}

    Friction Points:
    #{context["friction_points"]}
    """

    # We use the NATS LLM request for local qwen4 on mini
    case request_llm(prompt) do
      {:ok, body} ->
        case Jason.decode(body) do
          {:ok, map} -> {:ok, map}
          _ -> {:error, "LLM did not return valid JSON"}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp visualize(visual_prompt) do
    ComfyClient.render(visual_prompt)
  end

  defp publish(synthesis, image_path) do
    proposal = %{
      "proposal_id" => "dream-#{DateTime.utc_now() |> DateTime.to_unix()}",
      "title" => synthesis["title"],
      "priority" => synthesis["priority"],
      "context" => synthesis["context"],
      "proposed_action" => synthesis["proposed_action"],
      "verification" => synthesis["verification"],
      "tags" => synthesis["tags"],
      "dream_image" => image_path
    }

    # Publish to intelligence.proposals
    # Using the existing BotArmyIntelligence.NATS.Publisher if available, otherwise a raw request.
    # For now, we'll use a shell-out or a simple NATS call.
    # Since we are inside a bot, we should use the bot's NATS connection.
    case BotArmyIntelligence.NATS.Publisher.publish(
           "intelligence.proposals",
           Jason.encode!(proposal)
         ) do
      {:ok, _} -> {:ok, :published}
      {:error, reason} -> {:error, reason}
    end
  end

  defp request_llm(prompt) do
    # This is a placeholder for the actual NATS request to the LLM bot.
    # We'll use the bridge.chat.request or similar.
    # For the implementation, I'll assume there's a helper.
    BotArmyIntelligence.LLM.request_chat(@model, prompt)
  end
end
