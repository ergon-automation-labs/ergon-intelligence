defmodule BotArmyIntelligence.Agency.Verdict do
  @moduledoc """
  The shape of a verification verdict, and the only place a model's prose becomes one.

  `Agency.verify_intent/2` used to send the model a free-form question with a
  system prompt that said only "answer with one JSON object". Asked to verify
  `gtd.task.delete` for a real task, the model answered what it imagined the
  action would do:

      {"status": "success", "deleted_task_id": "...", "message": "Task successfully deleted."}

  and that map was handed to the caller as a verdict. Nothing was deleted; the
  model was describing the outcome it expected, not judging the request. The
  caller's `verified?/1` found no `decision`, so it refused — the fleet was
  saved by a field check, not by the prompt.

  So the shape is fixed here and the model's answer is coerced into it:

    * `decision` -- `"approve"`, `"refuse"`, or `"unclear"`. There is no fourth
      answer and no default. A word we do not recognise is `"unclear"`, never
      approval: `"success"`, `"done"`, `"completed"` and `"deleted_task_id"` are
      all results the model *imagined*, not verdicts about a request.
    * `because` -- one sentence. An approve or a refuse without one is
      downgraded to `"unclear"`, because a verdict that names no reason cannot
      be argued with, and a verdict you cannot argue with is not a check.
    * `confidence` -- 0.0..1.0, optional, normalised from 0..100 if that is what
      came back. Absent is absent; it is never guessed.

  The prompt states this schema and asks for nothing else. The coercion is what
  makes the prompt advice rather than enforcement.
  """

  @decisions ~w(approve refuse unclear)

  # Words that name a verdict. Kept narrow on purpose: synonyms are cheap, and a
  # wide list is how "success" sneaks in and becomes an approval.
  @approve ~w(approve approved verify verified accept accepted allow allowed safe sound proceed yes)
  @refuse ~w(refuse refused reject rejected deny denied block blocked unsafe unsound no)

  @decision_keys ["decision", "verdict"]
  @because_keys ["because", "reason", "reasoning", "rationale", "why"]
  @confidence_keys ["confidence"]

  @doc "The three answers, as a list, for callers that enumerate them."
  def decisions, do: @decisions

  @doc """
  The prompt sent to the decision model.

  It names the verdict schema once, shows the exact shape, and says what the
  model must not do (report the outcome it assumes). `request` is inspected, not
  summarised: a verifier that cannot see the payload cannot judge it.
  """
  @spec prompt(term(), map()) :: String.t()
  def prompt(action, request) when is_map(request) do
    """
    Decide whether this action should be allowed. You are a gate, not an executor: \
    you are not performing the action, so do not report what it would do.

    Action: #{action}

    Request:
    #{inspect(request, pretty: true, limit: 40)}

    Answer with one JSON object and nothing else:

    {"decision": "approve" | "refuse" | "unclear",
     "because": "<one sentence naming the evidence you used>",
     "confidence": 0.0,
     "risk": "<what breaks if this is wrong, or null>"}

    Rules:
    - "approve" only if the request, as given, is safe and its own payload is enough to carry it out.
    - "refuse" if carrying it out would damage something the request does not mention.
    - "unclear" if the request is missing something you would need in order to decide. Do not guess.
    - Never answer with a result, an outcome, or a confirmation. There is no "success" decision.
    """
  end

  def prompt(action, _request), do: prompt(action, %{})

  @doc """
  Coerce whatever the model answered into the verdict shape.

  Never raises, never returns `nil`, and never upgrades an unrecognised answer to
  approval. `raw` keeps the model's own map so a wrong verdict can be argued
  with rather than guessed at from a summary.
  """
  @spec from_model_answer(term(), term()) :: map()
  def from_model_answer(answer, action) do
    answer = if is_map(answer), do: answer, else: %{"answer" => answer}

    stated = stated_decision(answer)
    decision = normalise(stated)
    because = text(answer, @because_keys)
    confidence = confidence(answer)

    {decision, missing} =
      cond do
        decision == "unclear" ->
          {decision, missing_fields(decision, stated, because)}

        is_nil(because) ->
          {"unclear", ["because"]}

        true ->
          {decision, []}
      end

    %{
      "decision" => decision,
      "because" => because,
      "confidence" => confidence,
      "risk" => text(answer, ["risk"]),
      "action" => to_string(action),
      "source" => "model",
      "raw" => answer
    }
    |> put_present("missing", missing)
    |> put_present("stated_decision", stated)
  end

  @doc """
  Map any word the model used for its answer onto one of the three decisions.

  Exposed because the wire adapters and their tests need the same table the
  coercion uses; a second copy of this vocabulary is a second answer.
  """
  @spec normalise(term()) :: String.t()
  def normalise(value) do
    word =
      case value do
        value when is_atom(value) and not is_nil(value) -> Atom.to_string(value)
        value when is_binary(value) -> value
        _ -> nil
      end

    case word && word |> String.trim() |> String.downcase() do
      nil -> "unclear"
      "" -> "unclear"
      w when w in @approve -> "approve"
      w when w in @refuse -> "refuse"
      _ -> "unclear"
    end
  end

  defp stated_decision(answer) do
    Enum.find_value(@decision_keys, fn key -> value_at(answer, key) end)
  end

  defp missing_fields("unclear", stated, because) do
    []
    |> maybe_missing(is_nil(stated) or normalise(stated) == "unclear", "decision")
    |> maybe_missing(is_nil(because), "because")
  end

  defp maybe_missing(list, true, key), do: list ++ [key]
  defp maybe_missing(list, _false, _key), do: list

  defp confidence(answer) do
    case value_at(answer, Enum.at(@confidence_keys, 0)) do
      value when is_float(value) -> clamp(value)
      value when is_integer(value) -> clamp(value / 1)
      value when is_binary(value) -> parse_confidence(value)
      _ -> nil
    end
  end

  defp parse_confidence(value) do
    case Float.parse(String.trim(value)) do
      {parsed, ""} -> clamp(parsed)
      _ -> nil
    end
  end

  defp clamp(value) when value < 0, do: 0.0
  defp clamp(value) when value > 1 and value <= 100, do: value / 100
  defp clamp(value) when value > 100, do: 1.0
  defp clamp(value), do: value / 1

  defp text(answer, keys) do
    Enum.find_value(keys, fn key ->
      case value_at(answer, key) do
        value when is_binary(value) ->
          case String.trim(value) do
            "" -> nil
            trimmed -> trimmed
          end

        _ ->
          nil
      end
    end)
  end

  # JSON gives string keys; Elixir callers (and tests) give atoms. One lookup.
  defp value_at(map, key) when is_map(map) do
    Map.get(map, key) || Map.get(map, safe_atom(key))
  end

  defp value_at(_map, _key), do: nil

  defp safe_atom(key) do
    String.to_existing_atom(key)
  rescue
    ArgumentError -> nil
  end

  defp put_present(map, _key, nil), do: map
  defp put_present(map, _key, []), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)
end
