defmodule BotArmyIntelligence.Sovereign do
  @moduledoc """
  The Sovereign governs the army's strategic focus.

  The Sovereign periodically reviews the active decree and the
  highest-signal insights from the Analyst. It uses the Decision
  model to determine if the current decree is still valid or if
  the world has shifted enough to warrant a new directive.
  """

  require Logger

  alias BotArmyIntelligence.{Decision, DecisionLedger, Gate, SovereignStore}
  alias BotArmyIntelligence.Blackboard

  alias BotArmyIntelligence.Decree

  @doc """
  Evaluates the current state and decides whether to update the decree.

  Returns `{:keep, decree}` or `{:update, new_decree}`.
  """
  @spec evaluate() :: {:keep, map()} | {:update, map()} | {:error, term()}
  def evaluate, do: evaluate([])

  @doc """
  Evaluate with injectable storage and transport, for tests and replays.

  Options:

    * `:store` — a module with `get_decree/1`, `set_decree/2` (default
      `SovereignStore`)
    * `:decision` — a module with `query/2` (default `Decision`)
    * `:insights` — an already-read insight list
    * `:ledger` — a module with `record/1` (default `DecisionLedger`)
    * `:pair` / `:request` — the gate's pair and transport, for tests
  """
  @spec evaluate(keyword()) :: {:keep, map()} | {:update, map()} | {:error, term()}
  def evaluate(opts) when is_list(opts) do
    Logger.info("[Sovereign] Evaluating strategic focus...")
    store = Keyword.get(opts, :store, SovereignStore)

    with {:ok, current} <- store.get_decree(),
         {:ok, insights} <- fetch_top_insights(opts) do
      case decide_on_focus(current, insights, opts) do
        {:ok, :keep} ->
          Logger.info("[Sovereign] Current decree remains authoritative.")
          {:keep, current}

        {:ok, new_decree} ->
          Logger.info("[Sovereign] World shift detected. Synthesizing new decree...")

          case store.set_decree(new_decree) do
            :ok ->
              record_update(current, new_decree, opts)
              {:update, new_decree}

            {:error, reason} ->
              Logger.error("[Sovereign] Could not persist the new decree: #{inspect(reason)}")
              {:error, {:decree_write_failed, reason}}
          end

        {:error, reason} ->
          Logger.error("[Sovereign] Decision failed: #{inspect(reason)}")
          {:error, reason}
      end
    else
      {:error, :no_decree} ->
        initialize_first_decree(store, opts)

      {:error, :not_found} ->
        initialize_first_decree(store, opts)

      {:error, reason} ->
        Logger.error("[Sovereign] Evaluation failed: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp fetch_top_insights(opts) do
    case Keyword.fetch(opts, :insights) do
      {:ok, insights} when is_list(insights) ->
        {:ok, insights}

      _ ->
        read_top_insights()
    end
  end

  defp read_top_insights do
    case Blackboard.list_theories(limit: 20) do
      {:ok, theories} ->
        insights =
          theories
          |> Enum.filter(fn t -> t["topic"] == "Analyst Insight" end)
          |> Enum.sort_by(&confidence/1, :desc)
          |> Enum.take(5)
          |> Enum.map(fn t ->
            %{
              "statement" => t["statement"],
              "confidence" => confidence(t),
              "reasoning" => metadata(t)["reasoning"]
            }
          end)

        {:ok, insights}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp metadata(theory) when is_map(theory), do: theory["metadata"] || %{}
  defp metadata(_theory), do: %{}

  defp confidence(theory) do
    case metadata(theory)["confidence"] do
      value when is_number(value) -> value
      _ -> 0
    end
  end

  @doc """
  The state the gate reads: the decree and the top signals, compact.

  Public so the gate's input is assertable without a broker — the point of the
  gate is that it sees the same facts the writer does, in fewer tokens.
  """
  @spec gate_state(map(), list()) :: String.t()
  def gate_state(current, insights) when is_map(current) and is_list(insights) do
    signals =
      Enum.map_join(insights, "\n", fn i ->
        "- [Conf: #{i["confidence"]}] #{i["statement"]}"
      end)

    """
    Decree: #{current["title"]} — #{current["statement"]}
    Next action: #{current["next_action"]}
    Signals:
    #{signals}
    """
  end

  defp gate_focus(current, insights, opts) do
    # The question is `Gate`'s (one `choice` for every caller); the state is the
    # decree and the signals. A `choice` answer is a comparison the model makes in
    # one pass, so it does not depend on how this sentence happens to be phrased.
    case Gate.worth_writing?(
           gate_state(current, insights),
           Keyword.take(opts, [:pair, :request])
         ) do
      {:go, probability} ->
        Logger.debug("[Sovereign] Gate go: p(changes)=#{Float.round(probability, 2)}")
        :ok

      {:skip, probability} ->
        Logger.info(
          "[Sovereign] Gate kept the decree: p(changes)=#{Float.round(probability, 2)} — " <>
            "the signals do not require a change."
        )

        :keep

      {:gate_unavailable, reason} ->
        Logger.warning(
          "[Sovereign] Gate unavailable (#{inspect(reason)}); asking the writer unguarded."
        )

        :ok
    end
  end

  defp decide_on_focus(current, insights, opts) do
    prompt = """
    You are the Sovereign. Your role is to maintain the single most critical strategic focus for the Bot Army.

    CURRENT DECREE:
    Title: #{current["title"]}
    Statement: #{current["statement"]}
    Next Action: #{current["next_action"]}

    TOP STRATEGIC SIGNALS (From Analyst):
    #{Enum.map_join(insights, "\n", fn i -> "- [Conf: #{i["confidence"]}] #{i["statement"]} (Why: #{i["reasoning"]})" end)}

    Instructions:
    1. Compare the current decree against the emerging signals.
    2. If the current decree is still the most urgent and correct priority, respond with "KEEP".
    3. If the signals indicate a more critical shift in the environment or a failure of the current priority, synthesize a NEW Decree.

    A NEW Decree must include:
    - title: A concise, punchy name for the directive.
    - statement: The core strategic truth the army must operate under.
    - next_action: The single most important first move.
    - gates: A list of 2-4 verification checks (each with "id", "title", "check", and "state").
    - scorecard: A list of metrics to track progress (each with "metric", "current", "target", "note", and "role").

    Format your response as JSON:
    {
      "decision": "KEEP" or "UPDATE",
      "new_decree": { ... } // Only if decision is "UPDATE"
    }
    """

    case gate_focus(current, insights, opts) do
      :keep -> {:ok, :keep}
      :ok -> query_decision(prompt, opts)
    end
  end

  defp query_decision(prompt, opts) do
    case Keyword.get(opts, :decision, Decision).query(prompt) do
      {:ok, %{"decision" => "KEEP"} = _result} ->
        {:ok, :keep}

      {:ok, %{"decision" => "UPDATE", "new_decree" => new} = _result} when is_map(new) ->
        {:ok, new}

      {:ok, other} ->
        Logger.error("[Sovereign] Unexpected Decision format: #{inspect(other)}")
        {:error, :unexpected_format}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp record_update(previous, new_decree, opts) do
    ledger = Keyword.get(opts, :ledger, DecisionLedger)

    case ledger.record(decision_attrs(previous, new_decree)) do
      {:ok, decision} ->
        Logger.info("[Sovereign] Recorded decision #{decision["id"]} for the new decree.")
        :ok

      {:error, reason} ->
        Logger.error("[Sovereign] Could not record the decree decision: #{inspect(reason)}")
        :ok
    end
  end

  defp decision_attrs(previous, new_decree) do
    title = new_decree["title"] || "the decree"
    next_action = new_decree["next_action"] || "unstated"

    %{
      "statement" => new_decree["statement"] || title,
      "expected_outcome" =>
        new_decree["expected_outcome"] || "The next action moves the decree: #{next_action}",
      "question" => "Is #{title} still the right focus?",
      "rationale" => rationale(previous, new_decree),
      "review_on" => new_decree["review_on"],
      "gates" => new_decree["gates"] || [],
      "decided_by" => "sovereign",
      "source" => "sovereign",
      "metadata" => %{
        "previous_decree_id" => previous && previous["id"],
        "previous_title" => previous && previous["title"],
        "new_decree_id" => new_decree["id"]
      }
    }
  end

  defp rationale(nil, new_decree) do
    "Sovereign seeded the baseline decree: #{new_decree["title"] || "untitled"}."
  end

  defp rationale(previous, new_decree) do
    "Sovereign revised '#{previous["title"]}' into '#{new_decree["title"] || "a new decree"}'."
  end

  defp initialize_first_decree(store, opts) do
    Logger.info("[Sovereign] No active decree found. Initializing baseline...")
    baseline = Decree.baseline()

    case store.set_decree(baseline) do
      :ok ->
        record_update(nil, baseline, opts)
        {:update, baseline}

      {:error, reason} ->
        Logger.error("[Sovereign] Could not seed the baseline decree: #{inspect(reason)}")
        {:error, {:decree_write_failed, reason}}
    end
  end
end
