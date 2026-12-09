defmodule BotArmyIntelligence.Gate do
  @moduledoc """
  The cheap half of a two-speed decision: a Clef gate decides whether a pass is
  worth a chat-model call.

  `BotArmyLlm.Clef` does not write text. It scores typed questions over a state
  and answers probabilities — `noul` (is this true?), `choice`, `score` — on
  `/v1/systemone` in tens of milliseconds, locally, for free. `Decision` needs the
  opposite: a sentence of reasoning inside a JSON object. Two different jobs, so
  the pair is configured together in **one** knob:

      DECISION_PAIR={"gate":"local","gate_threshold":0.5,"chat_partner":"gemma4:31b-cloud"}

  `gate` is a `where` from `llm:clef` (`local`, `large`, `cloud`) — **not** a model
  name, because `BotArmyLlm.Clef` already owns that mapping and a second copy of it
  is the drift that cost this fleet a night (`LLM_ROUTES` naming a provider the
  chain did not hold; a `decision_model` naming a model nobody held). `chat_partner`
  is a chat model the llm bot can serve. One JSON object means the two cannot be
  set independently, and `verify/0` proves at boot that the llm bot holds the gate.

  ## The gate is advisory, never a block

  `worth_writing?/2` answers `{:go, probability}`, `{:skip, probability}` or
  `{:gate_unavailable, reason}`. A caller treats `:gate_unavailable` as `:go`:
  a broken gate must not silence analysis, and the cost of one extra writer call
  is smaller than the cost of a lane that quietly stops. The reason is logged once
  per pass by the caller, at `:warning`, naming the gate `where`.

  Missing config (`DECISION_PAIR` unset) is not an error in the same sense: with no
  pair there is no gate, and `worth_writing?/2` answers `{:gate_unavailable,
  :unpaired}` so the writer runs exactly as it did before the pair existed.

  ## Ask for a comparison, never for a number

  The gate asks **one `choice` question**, not a `noul` one:

      "Does this evidence say what the theory already says, or does it change what
       the theory says?"
        already — the claim is repeated, restated, illustrated or supported
        changes — it is contradicted, or made materially different

  `worth_writing?/2` answers `{:go, p_changes}` / `{:skip, p_changes}` from
  `p(changes)` against the pair's threshold.

  This replaced a `noul` question with an absolute bar, after the bar turned out
  to rest on a scale that moves. Same state, same question, three batches a few
  minutes apart (clef-flash, air, 2026-11-27/28):

      "This evidence contradicts the theory's statement as written." (noul)
         blatant contradiction  0.94  0.94
         verbatim duplicate     0.63  0.93  0.42
         real refutation        0.28  0.18  0.29

  A duplicate is not a contradiction, and a scale that rates it 0.93 in one
  batch and 0.42 in the next cannot be thresholded: at 0.5 the same evidence
  writes or does not write depending on when the question was asked. The
  `noul` *sentence* was never the whole problem either — the earlier prose
  version ("materially change, sharpen, or contradict") scored a real refutation
  (0.438) *below* a verbatim duplicate (0.435), i.e. the ordering itself inverted.

  A `choice` over two named options, scored in one pass, separates cleanly and
  reproduces across batches (same five-state corpus, twice, one minute apart):

      state                        p(already)  p(changes)
      blatant contradiction             0.022       0.978
      verbatim duplicate                0.978       0.022
      paraphrase duplicate              0.972       0.028
      real refutation (board row)       0.024       0.976
      illustration, not a change        0.808       0.192

  The two options are scored against each other, so a drift common to both
  cancels; the threshold sits in a gap (0.19 … 0.97) rather than on a slope.
  Re-measure the corpus before changing `@instructions` or `@criteria`: the
  question, not the bar, is what the model is answering.

  ## The wire

  The request/answer shape is Clef's own (`llm.decide`), not the chat envelope:
  `%{"state" => text, "questions" => %{name => %{"type" => "choice",
  "instructions" => text, "criteria" => %{option => definition}}}, "where" => where}`;
  the answer is the envelope the llm bot stamps, and the numbers live at
  `payload.answers.<name>.probabilities`.
  """

  require Logger

  alias BotArmyLibraryRuntime.NATS.Publisher

  @wheres ~w(local large cloud)
  @default_threshold 0.5

  # 30 s, not 20: the gate is a local model and its latency grows with the state
  # (~1.8 s per 1k chars over 2k, measured on air 2026-11-28). A caller's tail
  # (Analyst: 12 rows × 300 chars ≈ 3.6k chars) lands near 11 s with headroom, and
  # a state that is *too* big to answer now fails as a timeout rather than as
  # silence — the caller's fail-open warning names `:timeout`, which is what sent
  # the RSS streams' over-long tails back to be bounded.
  @timeout_ms 30_000
  @question "worth_writing"

  # One phrasing for every caller. Three call sites with three sentences is how
  # the gate grew a question whose answers depended on the sentence (`noul`)
  # rather than on the evidence. The options are what the model scores.
  @instructions "Does this evidence say what the theory already says, or does it change what the theory says?"

  @criteria %{
    "already" =>
      "The evidence repeats, restates, illustrates or merely supports the theory's claim.",
    "changes" => "The evidence contradicts the theory's claim, or makes it materially different."
  }

  @type pair :: %{
          gate: String.t() | nil,
          threshold: float(),
          partner: String.t() | nil
        }

  @doc """
  The configured pair, or the refusal.

  `raw` overrides the environment (tests, and a caller that already decoded it).
  `DECISION_MODEL` is still read for `chat_partner` when `DECISION_PAIR` does not
  name one, so a plist that has not been re-rendered yet keeps working.
  """
  @spec pair(String.t() | nil) :: {:ok, pair()} | {:error, term()}
  def pair(raw \\ nil) do
    case raw do
      nil ->
        # If raw is nil, we try DECISION_PAIR env var.
        # To avoid infinite recursion, we call a private helper that handles the env lookup.
        do_pair(System.get_env("DECISION_PAIR"))

      val when is_binary(val) ->
        do_pair(val)
    end
  end

  defp do_pair(nil) do
    # If DECISION_PAIR is also nil, try DECISION_MODEL.
    case System.get_env("DECISION_MODEL") do
      partner when is_binary(partner) and partner != "" ->
        {:ok, %{gate: nil, threshold: @default_threshold, partner: partner}}

      _ ->
        {:error, :unpaired}
    end
  end

  defp do_pair("") do
    do_pair(nil)
  end

  defp do_pair(raw) when is_binary(raw) do
    with {:ok, decoded} when is_map(decoded) <- Jason.decode(raw),
         {:ok, gate} <- validate_gate(Map.get(decoded, "gate")),
         {:ok, threshold} <- validate_threshold(Map.get(decoded, "gate_threshold")),
         {:ok, partner} <- validate_partner(decoded) do
      {:ok, %{gate: gate, threshold: threshold, partner: partner}}
    else
      {:error, %Jason.DecodeError{} = e} ->
        {:error, {:invalid_pair, Exception.message(e)}}

      {:error, _} = error ->
        error

      {:ok, _other} ->
        {:error, {:invalid_pair, "DECISION_PAIR must be a JSON object"}}
    end
  end

  @doc "The chat model that writes. `nil` means nothing is configured — refuse loudly."
  @spec partner_model() :: String.t() | nil
  def partner_model do
    case pair() do
      {:ok, %{partner: partner}} -> partner
      {:error, _} -> nil
    end
  end

  @doc """
  Ask the gate whether this pass is worth a writer call.

  `state` is what the gate reads (the theory and its evidence tail, the current
  decree and the signals) and it always answers the same `choice` question. The
  probability returned is `p(changes)`: how much of the model's mass says the
  evidence changes the claim rather than restating it.

  Options: `:pair` (a decoded pair), `:request`
  (`(body, timeout_ms) -> {:ok, map} | {:error, reason}`, for tests) and
  `:timeout_ms`.
  """
  @spec worth_writing?(String.t(), keyword()) ::
          {:go, float()} | {:skip, float()} | {:gate_unavailable, term()}
  def worth_writing?(state, opts \\ []) when is_binary(state) do
    with {:ok, pair} <- fetch_pair(opts),
         {:ok, where} <- require_gate(pair),
         {:ok, probability} <- ask(where, state, opts) do
      if probability >= pair.threshold do
        {:go, probability}
      else
        {:skip, probability}
      end
    else
      {:error, reason} -> {:gate_unavailable, reason}
    end
  end

  @doc "The question the gate is asked, and the two options it scores."
  @spec instructions() :: String.t()
  def instructions, do: @instructions

  @doc "The two options, each with the definition the model scores against."
  @spec criteria() :: %{String.t() => String.t()}
  def criteria, do: @criteria

  @doc """
  Prove the pair at boot: one trivial question to the configured gate, one log line.

  Deliberately cheap and non-fatal. What it catches is the failure the fleet has
  paid for twice: a configured name the serving bot does not hold. `model_not_
  configured` from `llm.decide` names the missing `where` and the available ones.
  """
  @spec verify() :: :ok | {:error, term()}
  def verify(opts \\ []) do
    case pair() do
      {:ok, %{gate: nil, partner: partner}} ->
        Logger.info(
          "[DecisionPair] no gate configured; chat partner #{inspect(partner)} writes every pass"
        )

        :ok

      {:ok, %{gate: where, partner: partner}} ->
        state =
          "Theory: the gate is being verified at boot.\nNew evidence: [context] a boot probe."

        case ask(where, state, opts) do
          {:ok, probability} ->
            Logger.info(
              "[DecisionPair] gate=#{where} answered p(changes)=#{probability}; " <>
                "chat partner=#{inspect(partner)}"
            )

            :ok

          {:error, reason} ->
            Logger.error(
              "[DecisionPair] gate #{inspect(where)} is not usable: #{inspect(reason)} — " <>
                "passes will call the writer unguarded. Check llm:clef:#{where} and that " <>
                "llm_proxy answers llm.decide (#{inspect(partner)} is only the writer)."
            )

            {:error, reason}
        end

      {:error, reason} ->
        Logger.warning("[DecisionPair] not configured (#{inspect(reason)}); no gate, no partner")
        {:error, reason}
    end
  end

  @doc """
  As `verify/1`, off the caller's process and after the connection has settled.

  Boot starts this before the NATS link is necessarily connected; a probe that
  ran in that window would report `:no_connection_manager` and look like a
  broken gate. Five seconds is enough for the link, and the probe is cheap.
  """
  @spec verify_async() :: :ok
  def verify_async do
    Task.start(fn ->
      Process.sleep(5_000)
      verify()
    end)

    :ok
  end

  defp ask(where, state, opts) do
    request = Keyword.get(opts, :request, &request/2)
    timeout = Keyword.get(opts, :timeout_ms, @timeout_ms)

    body = %{
      "state" => state,
      "where" => where,
      "questions" => %{
        @question => %{
          "type" => "choice",
          "instructions" => @instructions,
          "criteria" => @criteria
        }
      }
    }

    with {:ok, reply} <- request.(body, timeout),
         {:ok, payload} <- unwrap(reply),
         {:ok, probability} <- changes(payload) do
      {:ok, probability}
    end
  end

  # The llm bot stamps its own envelope; a bare payload is accepted too, because
  # the same door answers both (`capacity_response/3`) and a reader that only
  # accepts one shape is how an envelope's fields go missing.
  defp unwrap(%{"payload" => %{} = payload}), do: {:ok, payload}
  defp unwrap(%{} = payload), do: {:ok, payload}
  defp unwrap(other), do: {:error, {:invalid_reply, other}}

  # A choice answer carries both options; if either is missing the reply is not a
  # comparison and must not be read as a verdict. `p(changes)` is the number the
  # threshold sees; `already` is required so a one-sided answer cannot pass as one.
  defp changes(%{"ok" => true, "answers" => %{@question => %{"probabilities" => p}}})
       when is_map(p) do
    case {Map.get(p, "already"), Map.get(p, "changes")} do
      {already, changes} when is_number(already) and is_number(changes) ->
        {:ok, changes * 1.0}

      _ ->
        {:error, {:unexpected_gate_answer, {:incomplete_choice, p}}}
    end
  end

  defp changes(%{"ok" => false, "error" => error}), do: {:error, {:gate_refused, error}}
  defp changes(%{"error" => error}) when is_map(error), do: {:error, {:gate_refused, error}}
  defp changes(other), do: {:error, {:unexpected_gate_answer, other}}

  defp request(body, timeout) do
    case Publisher.request("llm.decide", body, timeout_ms: timeout) do
      {:ok, %{} = reply} -> {:ok, reply}
      {:error, _} = error -> error
    end
  end

  defp require_gate(%{gate: nil}), do: {:error, :no_gate_configured}
  defp require_gate(%{gate: where}), do: {:ok, where}

  # Accept the decoded pair (the documented option) or the `{:ok, pair}` shape a
  # caller may already hold from `pair/1`.
  defp fetch_pair(opts) do
    case Keyword.fetch(opts, :pair) do
      {:ok, {:ok, %{} = pair}} -> {:ok, pair}
      {:ok, %{} = pair} -> {:ok, pair}
      {:ok, other} -> {:error, {:invalid_pair_option, other}}
      :error -> pair()
    end
  end

  defp validate_gate(nil), do: {:ok, nil}
  defp validate_gate(""), do: {:ok, nil}
  defp validate_gate(where) when where in @wheres, do: {:ok, where}

  defp validate_gate(other),
    do:
      {:error,
       {:invalid_pair, "gate must be one of #{Enum.join(@wheres, ", ")}, got #{inspect(other)}"}}

  defp validate_threshold(nil), do: {:ok, @default_threshold}

  defp validate_threshold(value) when is_number(value) and value >= 0 and value <= 1,
    do: {:ok, value * 1.0}

  defp validate_threshold(other),
    do:
      {:error, {:invalid_pair, "gate_threshold must be a number in 0..1, got #{inspect(other)}"}}

  defp validate_partner(decoded) do
    case Map.get(decoded, "chat_partner") || System.get_env("DECISION_MODEL") do
      partner when is_binary(partner) and partner != "" -> {:ok, partner}
      _ -> {:error, {:invalid_pair, "chat_partner is required (the model that writes)"}}
    end
  end
end
