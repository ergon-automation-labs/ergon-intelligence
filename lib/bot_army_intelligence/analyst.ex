defmodule BotArmyIntelligence.Analyst do
  @moduledoc """
  The Sovereign Analyst transforms Blackboard evidence into Strategic Insights.

  The Analyst loop periodically scans the Blackboard for emerging patterns,
  synthesizes them using the Decision model, and posts the resulting insights
  back to the board as new theories.
  """

  require Logger
  alias BotArmyIntelligence.Blackboard
  alias BotArmyIntelligence.{Decision, Gate, SovereignStore}

  # Minimum evidence items before a theory is considered for synthesis
  @analysis_threshold 3

  # A theory's evidence list is unbounded: `rss_ai_stream` carried 650+ rows on
  # 2026-11-27, a few hundred KB of JSON. Ollama truncates at the 32k context and
  # still charges prompt-eval for what it reads, so a full list was a multi-minute
  # generation that held the llm bot's request lane — the 10s submit timed out
  # first and the fleet's other callers queued behind it. The tail is also the
  # honest input for the question being asked ("is this still true?"), and the
  # total is still reported so the insight's provenance keeps the real count.
  @max_evidence_rows 40
  @max_evidence_chars 400

  # The gate reads a *smaller* tail than the writer, because it is the cheaper
  # half of the pair and it runs before every writer call. Measured on air,
  # clef-flash, 2026-11-28, choice question at ~400 chars/row:
  #
  #     10 rows / 4.2k chars  16 s
  #     20 rows / 8.3k chars  27 s
  #     40 rows / 16.5k chars never answered (>60 s, twice)
  #
  # The writer's 40 rows therefore spent the gate's whole budget on the two big
  # RSS streams and fell open on every pass — a gate that never decides is the
  # same as no gate. Twelve rows at 300 chars is ~3.6k chars (~11 s), and the
  # question only asks whether the *tail* still moves the claim.
  @gate_evidence_rows 12
  @gate_evidence_chars 300

  @doc """
  Runs a full synthesis pass over the Blackboard.

  1. Lists theories.
  2. Filters for high-signal clusters (evidence >= @analysis_threshold).
  3. Synthesizes an insight for each cluster using the Decision model.
  4. Posts the resulting insight back to the Blackboard.
  """
  @spec analyze_blackboard() :: {:ok, integer()} | {:error, term()}
  def analyze_blackboard, do: analyze_blackboard([])

  @doc """
  As `analyze_blackboard/0`, with the gate, the decision module and the board injectable.

  Options: `:pair` / `:request` (the gate, see `Gate.worth_writing?/2`), `:decision` (a module
  with `query_with_provenance/1`) and `:list` (a function returning `{:ok, theories}`), both for
  tests — the halt on a degraded lane is a property of the pass, so it needs the pass to be
  callable without a broker.
  """
  @spec analyze_blackboard(keyword()) :: {:ok, integer()} | {:error, term()}
  def analyze_blackboard(opts) when is_list(opts) do
    Logger.info("[Analyst] Starting synthesis pass...")
    list = Keyword.get(opts, :list, &Blackboard.list_theories/0)

    case list.() do
      {:ok, theories} ->
        # Filter for theories with enough evidence to be meaningful
        candidates =
          theories
          |> Enum.filter(fn t ->
            # Use the computed counts from Blackboard.decorate/2
            counts = t["evidence_counts"] || %{}
            total = Enum.sum(Map.values(counts))
            total >= @analysis_threshold
          end)

        if Enum.empty?(candidates) do
          Logger.info("[Analyst] No high-signal clusters found for synthesis.")
          {:ok, 0}
        else
          candidates
          |> run_candidates(opts)
          |> finish_pass()
        end

      {:error, reason} ->
        Logger.error("[Analyst] Failed to list theories: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp run_candidates(candidates, opts) do
    Enum.reduce_while(candidates, {0, false}, fn theory, {count, _halted} ->
      case synthesize_insight(theory, opts) do
        {:ok, _} -> {:cont, {count + 1, false}}
        # An outage is not a candidate's problem: every remaining theory would ask the same
        # dead lane and pay the same timeout to hear it.
        {:error, :degraded} -> {:halt, {count, true}}
        _other -> {:cont, {count, false}}
      end
    end)
  end

  defp finish_pass({count, true}) do
    Logger.error(
      "[Analyst] Pass stopped after #{count} insight(s): the llm lane answered " <>
        "degraded (providers unavailable). That is an outage, not a quiet board."
    )

    {:error, :degraded_providers}
  end

  defp finish_pass({count, false}) do
    # Update top insights in SovereignStore
    update_top_insights()

    Logger.info("[Analyst] Synthesis pass complete. Generated #{count} insights.")
    {:ok, count}
  end

  defp metadata(theory) when is_map(theory), do: theory["metadata"] || %{}
  defp metadata(_theory), do: %{}

  defp confidence(theory) do
    case metadata(theory)["confidence"] do
      value when is_number(value) -> value
      _ -> 0
    end
  end

  defp update_top_insights do
    case Blackboard.list_theories(limit: 100) do
      {:ok, theories} ->
        insights =
          theories
          |> Enum.filter(fn t -> t["topic"] == "Analyst Insight" end)
          |> Enum.sort_by(&confidence/1, :desc)
          |> Enum.take(3)
          |> Enum.map(fn t ->
            %{
              "statement" => t["statement"],
              "confidence" => confidence(t),
              "reasoning" => metadata(t)["reasoning"],
              "created_at" => t["created_at"]
            }
          end)

        SovereignStore.set_top_insights(insights)

      {:error, reason} ->
        Logger.error("[Analyst] Failed to update top insights: #{inspect(reason)}")
    end
  end

  @doc """
  The synthesis prompt for one theory: its statement plus the most recent
  evidence, bounded by `@max_evidence_rows`/`@max_evidence_chars`.

  Public so the bound is assertable without a model: the whole point is that the
  prompt cannot grow with the board.
  """
  @spec synthesis_prompt(map()) :: String.t()
  def synthesis_prompt(theory) when is_map(theory) do
    statement = theory["statement"]
    evidence = theory["evidence"] || []
    shown = Enum.take(evidence, -@max_evidence_rows)

    evidence_text =
      Enum.map_join(shown, "\n", fn e ->
        summary = e["summary"] |> to_string() |> String.slice(0, @max_evidence_chars)
        "[#{e["stance"]}] #{summary} (Source: #{e["source"] || "unknown"})"
      end)

    heading =
      if length(evidence) > length(shown) do
        "Evidence (showing the #{length(shown)} most recent of #{length(evidence)} rows):"
      else
        "Evidence:"
      end

    """
    You are the Sovereign Analyst. Your task is to synthesize a Strategic Insight from a cluster of evidence.

    Theory: #{statement}
    #{heading}
    #{evidence_text}

    Instructions:
    1. Analyze the evidence for patterns, contradictions, or confirmation.
    2. Determine if this cluster of information represents a stable strategic signal.
    3. If it does, synthesize a concise "Strategic Insight".
    4. If the evidence is too contradictory or weak, respond with "NO_SIGNAL".

    Format your response as a JSON object:
    {
      "insight": "The concise synthesized statement",
      "confidence": 0.0 to 1.0,
      "reasoning": "Short explanation of why this is a signal"
    }
    """
  end

  @doc """
  The state the gate reads for one theory: its statement and a bounded evidence
  tail, without the instructions or the output format. Public so the gate's input
  is assertable without a broker.

  Smaller than the writer's prompt on purpose — see `@gate_evidence_rows`: the
  gate is answered by a local model whose latency grows with the state, and a
  gate that times out on the biggest streams is a gate that never gates.
  """
  @spec gate_state(map()) :: String.t()
  def gate_state(theory) when is_map(theory) do
    evidence = theory["evidence"] || []
    shown = Enum.take(evidence, -@gate_evidence_rows)

    evidence_text =
      Enum.map_join(shown, "\n", fn e ->
        summary = e["summary"] |> to_string() |> String.slice(0, @gate_evidence_chars)
        "[#{e["stance"]}] #{summary}"
      end)

    "Theory: #{theory["statement"]}\nEvidence:\n#{evidence_text}"
  end

  # The gate question lives in `Gate` now: one `choice` over "already says it" vs
  # "changes it", for every caller. Three call sites with three sentences is what
  # produced a question whose answers depended on the sentence.
  defp gate(theory, opts) do
    case Gate.worth_writing?(
           gate_state(theory),
           Keyword.take(opts, [:pair, :request])
         ) do
      {:go, probability} ->
        Logger.debug(
          "[Analyst] Gate go for #{theory["id"]}: p(changes)=#{Float.round(probability, 2)}"
        )

        :ok

      {:skip, probability} ->
        Logger.info(
          "[Analyst] Gate skipped #{theory["id"]}: p(changes)=#{Float.round(probability, 2)} — the " <>
            "evidence tail adds nothing the theory does not already say."
        )

        {:error, :gate_skip}

      {:gate_unavailable, reason} ->
        Logger.warning(
          "[Analyst] Gate unavailable for #{theory["id"]} (#{inspect(reason)}); writing unguarded."
        )

        :ok
    end
  end

  @doc false
  def synthesize_insight(theory, opts \\ []) do
    prompt = synthesis_prompt(theory)

    with :ok <- gate(theory, opts) do
      write_insight(theory, prompt, opts)
    end
  end

  defp write_insight(theory, prompt, opts) do
    theory_id = theory["id"]
    decision = Keyword.get(opts, :decision, Decision)

    case decision.query_with_provenance(prompt) do
      {:ok, %{"insight" => insight} = result, provenance} when is_binary(insight) ->
        if insight == "NO_SIGNAL" do
          Logger.debug("[Analyst] No signal found for theory #{theory_id}")
          {:error, :no_signal}
        else
          # Post the insight as a new theory on the Blackboard
          # We mark it as an "Analyst Insight" in the metadata
          post_insight(insight, result, theory, provenance)
        end

      {:ok, other, _provenance} ->
        Logger.error("[Analyst] Unexpected Decision result for #{theory_id}: #{inspect(other)}")
        {:error, :unexpected_result}

      {:error, reason} ->
        if match?({:degraded_provider, _}, reason) do
          Logger.error(
            "[Analyst] #{theory_id} got the degraded fallback (#{inspect(reason)}): the llm " <>
              "providers are unavailable, so there is no answer to read. Not an insight, not " <>
              "a no-signal."
          )

          {:error, :degraded}
        else
          Logger.error("[Analyst] Decision query failed for #{theory_id}: #{inspect(reason)}")
          {:error, reason}
        end
    end
  end

  # One insight per parent per evidence count. A re-run over unchanged evidence
  # overwrites its own insight instead of piling up a duplicate every pass; new
  # evidence yields a new insight, so the history is kept.
  @doc false
  def insight_id(parent_id, evidence_count) do
    "insight-#{parent_id}-#{evidence_count}"
  end

  # Who said it: the model that actually answered and its provider, as the LLM bot reported them.
  # An insight from a reply that named neither is marked "unrecorded", so a scorecard never
  # credits an unknown model.
  defp post_insight(statement, result, parent, provenance) do
    parent_id = parent["id"]
    evidence_count = length(parent["evidence"] || [])

    attrs = %{
      "id" => insight_id(parent_id, evidence_count),
      "statement" => statement,
      "topic" => "Analyst Insight",
      "category" => parent["category"],
      "proposed_by" => "Sovereign Analyst",
      "metadata" => %{
        "parent_theory_id" => parent_id,
        "parent_evidence_count" => evidence_count,
        "confidence" => result["confidence"],
        "reasoning" => result["reasoning"],
        "model_used" => Map.get(provenance, "model_used", "unrecorded"),
        "provider" => Map.get(provenance, "provider")
      }
    }

    case Blackboard.post_theory(attrs) do
      {:ok, theory} ->
        Logger.info("[Analyst] Posted new insight: #{statement}")
        {:ok, theory}

      {:error, reason} ->
        Logger.error("[Analyst] Failed to post insight: #{inspect(reason)}")
        {:error, reason}
    end
  end
end
