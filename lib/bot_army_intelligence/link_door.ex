defmodule BotArmyIntelligence.LinkDoor do
  @moduledoc """
  The `bridge.nexus.intelligence.blackboard.link` door: plan vocabulary links between theories, and
  post them only when the caller says so.

  A dry run is the default and `apply` must be `true` in the payload. The Falsifier's door forbids the
  flag outright because a verdict costs a model call; a link is cheap and repeatable by construction
  (its id is derived from the pair), so the write is allowed — but never by accident.
  """

  alias BotArmyIntelligence.Linker

  @spec run(map(), (keyword() -> term())) :: {:ok, map()} | {:error, term()}
  def run(params, link_fn \\ &Linker.run/1) when is_map(params) do
    apply? = params["apply"] == true
    max = max_of(params["max"])

    case link_fn.(apply: apply?, max: max) do
      {:ok, %{} = result} ->
        {:ok,
         %{
           "apply" => apply?,
           "orphans" => result.orphans,
           "candidates" => result.candidates,
           "links" => Enum.map(result.links, &link_row/1),
           "why_not" => Map.get(result, :diagnostic),
           "note" => note(apply?, result.links)
         }}

      {:skip, {:no_match, opts}} ->
        orphans = opts[:orphans]
        candidates = opts[:candidates]
        diagnostic = Keyword.get(opts, :diagnostic, %{})

        {:ok,
         %{
           "apply" => apply?,
           "orphans" => orphans,
           "candidates" => candidates,
           "links" => [],
           "why_not" => diagnostic,
           "note" =>
             "Nothing matched: #{orphans} orphan(s), #{candidates} candidate(s). " <>
               miss_note(diagnostic) <>
               " An orphan with no match is a claim whose family is not on this board."
         }}

      {:skip, reason} ->
        {:ok, %{"apply" => apply?, "links" => [], "note" => "Nothing to do: #{inspect(reason)}"}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp link_row(link) do
    %{
      "orphan_id" => link.orphan_id,
      "candidate_id" => link.candidate_id,
      "shared" => link.shared,
      "ratio" => link.ratio,
      "posted" => Map.get(link, :posted, false)
    }
  end

  # The one number a reader needs to judge the rule: how short the closest miss fell.
  defp miss_note(
         %{"thresholds" => %{"min_shared" => need}, "closest" => [%{"shared" => best} | _]} =
           diagnostic
       )
       when is_integer(need) and is_integer(best) do
    "The closest miss shared #{best} word(s); the rule needs #{need}." <> hub_note(diagnostic)
  end

  defp miss_note(_none), do: ""

  # The sentence that stops a well-meant loosening: if widening the rule would send most of them to
  # one theory, the board has a hub, not a map.
  defp hub_note(%{"hubs" => [%{"candidate_id" => id, "orphans" => n} | _], "at_or_above" => above})
       when is_integer(n) and is_integer(above) and above > 0 do
    " #{n} of the #{above} that clear the word floor point at #{id}."
  end

  defp hub_note(_none), do: ""

  defp note(false, []), do: "Dry run: nothing was written."
  defp note(false, links), do: "Dry run: #{length(links)} link(s) planned, nothing was written."
  defp note(true, []), do: "Nothing was written."
  defp note(true, links), do: "Posted #{length(links)} context row(s); no standing changed."

  defp max_of(n) when is_integer(n) and n > 0, do: min(n, 10)
  defp max_of(_none), do: 3
end
