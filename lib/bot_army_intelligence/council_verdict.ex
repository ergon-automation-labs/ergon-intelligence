defmodule BotArmyIntelligence.CouncilVerdict do
  @moduledoc """
  The quorum rule for a council report.

  A council is a **synthesis** tool, not an execution tool. Its report can say
  that several seats answered and the synthesis completed; that is enough to
  carry a proposal to Agency, never enough to perform the action. This module
  makes that boundary machine-readable instead of leaving every caller to
  re-derive it from `counts` and `synthesis.status`.

  The rule is deterministic and deliberately coarse:

    * `hold` — fewer than the required number of seats answered; there is no
      quorum to synthesize.
    * `review` — quorum was reached, but a seat failed or synthesis did not
      complete. A missing seat is named in the council's own `blind_spots`;
      this rule never replaces it with a silent default.
    * `act` — quorum reached, every seat answered, synthesis completed. `act`
      means "ready to propose through Agency"; it is not permission to execute.

  No model is called, no score is invented, and `requires_agency` is always
  true. The verdict is attached to `council.run` output as `act_rule`.
  """

  @schema_version "1.0"
  @kind "intelligence.council_verdict"
  @default_min_quorum 2
  @max_min_quorum 5

  @rule "act requires at least the minimum answered seats, zero failed seats, and a completed synthesis; act is a proposal for Agency, never execution"

  @doc """
  Compute the verdict for a council report.

  Options:

    * `:min_quorum` — required answered seats, default #{@default_min_quorum},
      clamped to 1..#{@max_min_quorum}

  Returns a map (safe for NATS) or `{:error, {:invalid, :report, value}}` when
  the report is not a map.
  """
  @spec verdict(map(), keyword()) :: map() | {:error, term()}
  def verdict(report, opts \\ [])

  def verdict(report, opts) when is_map(report) do
    min_quorum = clamp_quorum(Keyword.get(opts, :min_quorum, @default_min_quorum))
    responses = responses(report["responses"])
    answered = Enum.count(responses, &(status(&1) == "ok"))
    failed = Enum.count(responses, &(status(&1) == "failed"))
    synthesis_ok? = get_in(report, ["synthesis", "status"]) == "ok"
    {verdict, reason} = decide(answered, failed, synthesis_ok?, min_quorum)

    %{
      "schema_version" => @schema_version,
      "kind" => @kind,
      "verdict" => verdict,
      "reason" => reason,
      "min_quorum" => min_quorum,
      "answered" => answered,
      "failed" => failed,
      "synthesis" => if(synthesis_ok?, do: "ok", else: "failed"),
      "requires_agency" => true,
      "rule" => @rule
    }
  end

  def verdict(other, _opts), do: {:error, {:invalid, :report, other}}

  defp decide(answered, _failed, _synthesis_ok?, min_quorum) when answered < min_quorum do
    {"hold", "only #{answered} of #{min_quorum} required seats answered"}
  end

  defp decide(_answered, failed, false, _min_quorum) when failed > 0 do
    {"review", "#{failed} seat(s) failed and synthesis did not complete"}
  end

  defp decide(_answered, failed, _synthesis_ok?, _min_quorum) when failed > 0 do
    {"review", "#{failed} seat(s) failed"}
  end

  defp decide(_answered, _failed, false, _min_quorum) do
    {"review", "synthesis did not complete"}
  end

  defp decide(answered, _failed, true, _min_quorum) do
    {"act", "#{answered} seats answered and synthesis completed"}
  end

  defp responses(value) when is_list(value), do: value
  defp responses(_value), do: []

  defp status(%{"status" => status}) when is_binary(status), do: status
  defp status(_response), do: "unknown"

  defp clamp_quorum(value) when is_integer(value), do: value |> max(1) |> min(@max_min_quorum)
  defp clamp_quorum(_value), do: @default_min_quorum
end
