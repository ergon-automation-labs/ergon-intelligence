defmodule BotArmyIntelligence.FalsifyDoor do
  @moduledoc """
  The `bridge.nexus.intelligence.blackboard.falsify` door: one dry-run verdict from the Falsifier.

  It never posts. `apply: false` is set after any caller or config options, and the payload is never
  read for it, so a request cannot turn a read into a write.
  """

  alias BotArmyIntelligence.Falsifier

  @spec run(map(), (String.t(), keyword() -> term())) ::
          {:ok, map()} | {:error, term()}
  def run(params, falsify_fn \\ &Falsifier.falsify/2) when is_map(params) do
    case params["theory_id"] do
      id when is_binary(id) ->
        case String.trim(id) do
          "" -> {:error, :invalid_theory_id}
          theory_id -> judge(theory_id, falsify_fn)
        end

      _ ->
        {:error, :invalid_theory_id}
    end
  end

  defp judge(theory_id, falsify_fn) do
    opts =
      :bot_army_intelligence
      |> Application.get_env(:falsify_door_opts, [])
      |> Keyword.put(:apply, false)

    case falsify_fn.(theory_id, opts) do
      {:dry_run, body} -> {:ok, data(theory_id, body)}
      {:skip, :no_evidence} -> {:error, :no_evidence}
      {:error, reason} -> {:error, reason}
      other -> {:error, {:unexpected, other}}
    end
  end

  defp data(theory_id, body) do
    meta = body["metadata"] || %{}
    judgment = body["judgment"] || %{}

    %{
      "theory_id" => theory_id,
      "verdict" => meta["verdict"],
      "row" => judgment["row"],
      "reason" => judgment["reason"],
      "cited_evidence_id" => meta["cited_evidence_id"],
      "model_used" => meta["model_used"],
      "provider" => meta["provider"],
      "model_type" => meta["model_type"],
      "confidence" => meta["confidence"],
      "read_theory_id" => meta["read_theory_id"],
      "read_count" => meta["read_count"],
      "dry_run" => true
    }
  end
end
