defmodule BotArmyIntelligence.Dreamer do
  @moduledoc """
  The Imagination-Driven Dream System.
  Synthesizes Right-Turns and Friction into novel architectural hypotheses.

  The loop is: harvest the ledgers -> one LLM turn -> one ComfyUI render -> one
  `intelligence.proposals` publish -> one inbox row she can open. The publish is the
  bus's copy; the row is the delivered one (`ProposalInbox`). Each step names its own
  failure, because the door that triggers this can only report what `dream/0` tells it.
  """

  require Logger

  alias BotArmyIntelligence.Domain.{Friction, RightTurns}
  alias BotArmyIntelligence.Dreamer.{ComfyClient, ProposalInbox}
  alias BotArmyLibraryRuntime.NATS.Publisher

  # mini holds it and air does not, so the node travels with the model name.
  @model "qwen4:35b-a3b-q4_K_M"
  @model_node "mini"

  @proposals_subject "intelligence.proposals"

  # A 35B mixture reading twenty right turns and twenty friction points is not a 60 s turn:
  # measured 147 s on mini for a 10 KB prompt (2026-12-19), which is why the first budget of
  # 120 s failed a dream that was, in fact, working. The door's own deadline
  # (`Doors.deadline_ms/1`) is larger than this so that the answer says "the model did not
  # reply", not "the door timed out".
  @synthesis_timeout_ms 300_000

  @doc """
  Triggers a dream cycle.
  """
  def dream do
    Logger.info("Dream cycle started")

    with {:ok, context} <- harvest_context(),
         {:ok, synthesis} <- synthesize(context),
         {:ok, image_path} <- ComfyClient.render(synthesis["visual_prompt"] || ""),
         {:ok, proposal} <- publish(synthesis, image_path) do
      outcome = deliver(proposal)
      Logger.info("Dream cycle completed: #{proposal["title"]} (#{inspect(outcome["inbox"])})")
      {:ok, outcome}
    else
      {:error, reason} ->
        Logger.error("Dream cycle failed: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp harvest_context do
    turns = RightTurns.recent(limit: 20) |> RightTurns.render()

    friction =
      Friction.recent(limit: 20)
      |> Enum.map_join("\n", fn p -> "#{p["friction_class"]}: #{p["reason"]}" end)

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
    2. `summary`: One sentence, the bottom line for someone who will read nothing else.
    3. `priority`: low, normal, high, or urgent.
    4. `context`: A synthesis of the Right Turns and Friction that led to this idea.
    5. `proposed_action`: A concrete plan to implement this shift.
    6. `verification`: How we know the dream is realized.
    7. `visual_prompt`: A detailed, vivid prompt for a generative AI image (ComfyUI) that captures the *essence* of this architectural shift as a visual metaphor. Use a cyberpunk/blueprint/ethereal aesthetic.
    8. `tags`: A list of relevant tags.

    Here is the context:
    Right Turns:
    #{context["right_turns"]}

    Friction Points:
    #{context["friction_points"]}
    """

    with {:ok, body} <-
           BotArmyIntelligence.LLM.request_chat(@model, prompt,
             ollama_node: @model_node,
             timeout_ms: @synthesis_timeout_ms
           ),
         {:ok, synthesis} <- BotArmyIntelligence.LLM.decode_object(body) do
      {:ok, synthesis}
    else
      # A model answering prose, or an object that was cut off, is not a dream that
      # happened. The error carries what came back, because the next reader's question is
      # "what did it actually say".
      {:error, {:not_json_object, other}} -> {:error, {:synthesis_not_json, other}}
      {:error, reason} -> {:error, reason}
    end
  end

  # The documented shape (`docs/architecture/PROPOSAL_SCHEMA.md`) plus the fields the
  # session prompt on the other side reads. `signal_id` names what started the dream: the
  # ledgers, not a person and not a clock.
  defp proposal(synthesis, image_path) do
    %{
      "proposal_id" => "dream-#{DateTime.utc_now() |> DateTime.to_unix()}",
      "signal_id" => "dreamer.ledgers",
      "lane" => "dream",
      "summary" => synthesis["summary"] || synthesis["title"],
      "title" => synthesis["title"],
      "priority" => synthesis["priority"],
      "analysis" => synthesis["context"],
      "context" => synthesis["context"],
      "proposed_action" => synthesis["proposed_action"],
      "verification" => synthesis["verification"],
      "tags" => synthesis["tags"],
      "dream_image" => image_path,
      "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601()
    }
  end

  defp publish(synthesis, image_path) do
    proposal = proposal(synthesis, image_path)

    case Publisher.publish(@proposals_subject, proposal) do
      {:ok, _subject} -> {:ok, proposal}
      {:error, reason} -> {:error, {:publish_failed, reason}}
    end
  end

  @doc """
  Files `proposal` in the inbox and reports what the door should answer.

  Filing is the second half of delivery, and its failure is reported rather than swallowed:
  the dream happened, the proposal is on the bus, and nobody will see it. The answer carries
  `inbox.filed` — a boolean and a reason, not a tuple, because this map is encoded as JSON
  for the caller. `:file` is injectable so the "it landed" and "it did not" branches can be
  tested without a broker.
  """
  def deliver(proposal, opts \\ []) do
    file = Keyword.get(opts, :file, &ProposalInbox.file/1)

    inbox =
      case file.(proposal) do
        {:ok, message_id} -> %{"filed" => true, "message_id" => message_id, "reason" => nil}
        {:error, reason} -> %{"filed" => false, "message_id" => nil, "reason" => inspect(reason)}
      end

    %{
      "title" => proposal["title"],
      "summary" => proposal["summary"],
      "proposal_id" => proposal["proposal_id"],
      "dream_image" => proposal["dream_image"],
      "inbox" => inbox
    }
  end
end
