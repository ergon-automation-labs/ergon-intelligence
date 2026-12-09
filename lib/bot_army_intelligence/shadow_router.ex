defmodule BotArmyIntelligence.ShadowRouter do
  @moduledoc """
  Canary routing by subject suffix, with live-proof promotion.

  A shadow deployment answers the same contract on `subject.canary`. Production
  traffic never reaches it until a live proof has answered on that canary
  subject. This module owns the naming and the **gate**, not the deploy: it
  returns a plan and refuses promotion without a successful proof.

  The suffix is part of the subject, not a header or a metadata field. That is
  deliberate — a canary must be separable in NATS monitoring, in logs, and in a
  `nats sub` command without trusting the publisher to set a flag.

  Promotion is still an operator action. `promote/3` returns the production
  subject only after checking the proof; the caller applies the Hot-Swap. A
  policy module that performed the swap itself would be a second deploy button.
  """

  alias BotArmyLibraryRuntime.Timestamp

  @suffix ".canary"
  @invalid ~r/[\s*>]/

  @type plan :: %{
          production: String.t(),
          canary: String.t(),
          manifest: String.t() | nil,
          proof_required: true,
          promotion: map()
        }

  @doc """
  Route a subject to production or the canary lane.

  `shadow: true` appends `.canary`; `shadow: false` strips it if present. The
  operation is idempotent.
  """
  @spec route(String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def route(subject, opts \\ []) do
    with {:ok, production} <- production_subject(subject) do
      if Keyword.get(opts, :shadow, false) do
        {:ok, production <> @suffix}
      else
        {:ok, production}
      end
    end
  end

  @doc "The canary subject for a production subject."
  @spec canary_subject(String.t()) :: {:ok, String.t()} | {:error, term()}
  def canary_subject(subject), do: route(subject, shadow: true)

  @doc "The production subject, stripping a `.canary` suffix if present."
  @spec production_subject(String.t()) :: {:ok, String.t()} | {:error, term()}
  def production_subject(subject) when is_binary(subject) do
    subject = String.trim(subject)

    cond do
      subject == "" ->
        {:error, :empty_subject}

      Regex.match?(@invalid, subject) ->
        {:error, {:invalid_subject, subject}}

      String.ends_with?(subject, @suffix) ->
        production_subject(String.replace_suffix(subject, @suffix, ""))

      true ->
        {:ok, subject}
    end
  end

  def production_subject(_), do: {:error, :invalid_subject}

  @doc "Whether a subject names the canary lane."
  @spec canary?(String.t()) :: boolean()
  def canary?(subject) when is_binary(subject), do: String.ends_with?(subject, @suffix)
  def canary?(_), do: false

  @doc """
  Describe the canary plan without touching NATS.

  `:manifest` is the live-proof manifest path (for example
  `bot_army_infra/live_proof/claude_bridge.air.json`). It is carried through so
  the operator and the proof runner agree on what was validated.
  """
  @spec plan(String.t(), keyword()) :: {:ok, plan()} | {:error, term()}
  def plan(subject, opts \\ []) do
    with {:ok, production} <- production_subject(subject) do
      canary = production <> @suffix

      {:ok,
       %{
         production: production,
         canary: canary,
         manifest: Keyword.get(opts, :manifest),
         proof_required: true,
         promotion: %{
           from: canary,
           to: production,
           requires: ["the canary answered", "live_proof.py reported ok"],
           apply: "hot_swap",
           rollback: production
         }
       }}
    end
  end

  @doc """
  Gate promotion on a live-proof result.

  A proof is a map with `"ok" => true` (or `:ok`). When it names a subject, that
  subject must be the canary. Anything else is refused with the reason, so the
  caller can show why the canary did not become production.
  """
  @spec promote(String.t(), term(), keyword()) :: {:ok, map()} | {:error, term()}
  def promote(subject, proof, opts \\ []) do
    with {:ok, plan} <- plan(subject, opts),
         :ok <- validate_proof(plan.canary, proof) do
      {:ok,
       %{
         production: plan.production,
         canary: plan.canary,
         manifest: plan.manifest,
         proof: proof,
         promoted_at: Timestamp.utc_iso8601(DateTime.utc_now())
       }}
    end
  end

  defp validate_proof(_canary, nil), do: {:error, :live_proof_required}

  defp validate_proof(canary, proof) when is_map(proof) do
    ok = Map.get(proof, "ok", Map.get(proof, :ok, false))

    subject =
      Map.get(proof, "subject", Map.get(proof, :subject, Map.get(proof, "canary", :none)))

    cond do
      ok != true ->
        {:error, {:live_proof_failed, Map.get(proof, "reason", Map.get(proof, :reason, :not_ok))}}

      subject not in [:none, nil, canary] ->
        {:error, {:proof_subject_mismatch, canary, subject}}

      true ->
        :ok
    end
  end

  defp validate_proof(_canary, _proof), do: {:error, :malformed_live_proof}
end
