defmodule BotArmyIntelligence.Linker do
  @moduledoc """
  Links a claim to the theory it belongs to, so the Falsifier can reach it.

  ## The deadlock this exists to break

  `Falsifier.next_candidate/2` will only judge a theory that has a window, and a window is built
  from evidence rows (`Falsifier.window/3`). A theory with no evidence of its own and no parent has
  an empty window, so it is skipped — forever. Nothing about it is wrong; it is simply invisible to
  the one process that could close it.

  Measured on the live board (2026-12-07): of 114 theories, **55 had neither an evidence row nor a
  parent**, and 53 of those were written as falsifiable claims — tier 0, the class the Falsifier
  prefers, unreachable. Evidence rows were concentrated in five feed theories (3,829 of ~3,860).

  So the board's resolver eats evidence, and the only thing in the loop that produces evidence is
  the resolver. The missing verb is not "judge": it is **"this belongs with that"**.

  ## What a link is, and what it is not

  A link is a `context` row posted on the orphan, naming the theory it shares its vocabulary with
  and quoting that theory's statement. Two consequences are deliberate:

    * **`context` cannot move standing.** `Blackboard.standing/1` counts `support` and `refute` only,
      so a lexical guess can never retire a claim. The Falsifier stays the only judge.
    * **It gives the orphan a window.** The row is real evidence of *a relation*, and the Falsifier
      can now select the orphan and judge it against a proposition instead of nothing.

  The rule is shared vocabulary, and it is named as that in every row it writes
  (`metadata.rule: "shared_vocabulary"`, with the words listed). This is the same rule the boards
  map draws as a line — one rule, two surfaces — and it is a guess about *relatedness*, never a
  claim about truth.

  ## What counts as a candidate

  Only theories that already have a window of their own (an evidence row or a parent). Linking two
  orphans would give each a row about the other and no data between them — a louder silence.
  """

  require Logger

  alias BotArmyIntelligence.Domain.TextMatch
  alias BotArmyIntelligence.Blackboard
  alias BotArmyLibraryRuntime.Timestamp

  @min_shared 3
  @min_ratio 0.5
  @max_links 3
  @max_list 200
  @near_shown 8
  @observer "Sovereign Linker"
  @source "claude_bridge Linker"
  @summary_chars 600
  @statement_chars 400

  @doc """
  One pass: find orphans, link the best-supported match for up to `:max` of them.

  Options: `:apply` (default `false` — a dry run reports the links it would post and writes nothing),
  `:max` (default #{@max_links}), `:blackboard` (injectable), `:now` (for tests).

  Returns `{:ok, %{links: [...], orphans: n, candidates: m}}` where each link is
  `%{orphan_id, candidate_id, shared, ratio, posted}`, or `{:skip, reason}` when there is nothing to
  do — including `{:no_match, ...}`, which is a finding, not an error: the board is a set of
  monologues and the numbers say how many.
  """
  def run(opts \\ []) do
    board = Keyword.get(opts, :blackboard, Blackboard)

    with {:ok, theories} <- board.list_theories(limit: @max_list) do
      plan(
        theories,
        board,
        Keyword.get(opts, :apply, false),
        Keyword.get(opts, :max, @max_links),
        opts
      )
    end
  end

  defp plan(theories, board, apply?, max, opts) do
    orphans = orphans(theories)
    candidates = candidates(theories)

    links =
      orphans
      |> Enum.map(&match(&1, candidates))
      |> Enum.reject(&is_nil/1)
      |> Enum.take(max)

    diagnostic = diagnose(orphans, candidates)

    case links do
      [] ->
        {:skip,
         {:no_match,
          orphans: length(orphans), candidates: length(candidates), diagnostic: diagnostic}}

      links ->
        posted = Enum.map(links, &post(&1, board, apply?, opts))

        {:ok,
         %{
           links: posted,
           diagnostic: diagnostic,
           orphans: length(orphans),
           candidates: length(candidates),
           posted: apply?
         }}
    end
  end

  @doc "Theories the Falsifier can never select: no evidence row of their own, no parent, still open."
  @spec orphans([map()]) :: [map()]
  def orphans(theories) do
    theories
    |> List.wrap()
    |> Enum.filter(&orphan?/1)
    |> Enum.sort_by(&(&1["created_at"] || ""), :desc)
  end

  @doc "Theories that can carry a link: they already have a window, so a link to them says something."
  @spec candidates([map()]) :: [map()]
  def candidates(theories) do
    theories
    |> List.wrap()
    |> Enum.reject(&orphan?/1)
    |> Enum.filter(fn theory ->
      (evidence_count(theory) > 0 or parent_id(theory) != nil) and
        standing(theory) != "closed" and statement(theory) != ""
    end)
  end

  @doc """
  The best candidate for one orphan that clears the rule, or `nil`.

  A match needs #{@min_shared} shared content words **and** half of the shorter statement's
  vocabulary. Ties go to the candidate that carries more evidence, because a link to a theory with
  data is worth more than a link to one with none, and then to the id, so two runs agree.
  """
  @spec match(map(), [map()]) :: map() | nil
  def match(orphan, candidates) do
    case best(orphan, candidates) do
      nil -> nil
      scored -> if clears?(scored), do: scored, else: nil
    end
  end

  @doc """
  The best candidate for one orphan, whether or not it clears the rule.

  This is the near-miss measure: a board where the best miss shares one word is a board of
  monologues, and a board where the best miss shares two is one word away from a map. Returned as
  `%{orphan, candidate, shared, ratio}`, or `nil` when there is no candidate at all to compare with.
  """
  @spec best(map(), [map()]) :: map() | nil
  def best(orphan, candidates) do
    own = orphan |> statement() |> TextMatch.content_words() |> MapSet.new()

    candidates
    |> Enum.map(&scored(orphan, own, &1))
    |> Enum.reject(&is_nil/1)
    |> Enum.sort_by(fn scored ->
      {-scored.ratio, -length(scored.shared), -evidence_count(scored.candidate),
       scored.candidate["id"]}
    end)
    |> List.first()
  end

  @doc """
  Why nothing matched: the rule, the histogram of best-miss word counts, and the closest misses.

  A count of zero links says the rule did not fire; it does not say whether it missed by one word or
  by the whole sentence. This does, so the threshold can be judged instead of guessed at.
  """
  @spec diagnose([map()], [map()]) :: map()
  def diagnose(orphans, candidates) do
    rows =
      orphans
      |> List.wrap()
      |> Enum.map(fn orphan ->
        case best(orphan, List.wrap(candidates)) do
          nil ->
            %{
              "orphan_id" => orphan["id"],
              "candidate_id" => nil,
              "shared" => 0,
              "ratio" => 0.0,
              "words" => []
            }

          scored ->
            %{
              "orphan_id" => orphan["id"],
              "candidate_id" => scored.candidate["id"],
              "shared" => length(scored.shared),
              "ratio" => Float.round(scored.ratio, 3),
              "words" => scored.shared
            }
        end
      end)

    closest =
      rows
      |> Enum.sort_by(&{-&1["shared"], -&1["ratio"], &1["orphan_id"]})
      |> Enum.take(@near_shown)

    above = Enum.filter(rows, &(&1["shared"] >= @min_shared))

    %{
      "thresholds" => %{"min_shared" => @min_shared, "min_ratio" => @min_ratio},
      "best_shared" => rows |> Enum.frequencies_by(& &1["shared"]) |> Map.new(),
      "closest" => closest,
      "orphans_measured" => length(rows),
      "at_or_above" => length(above),
      "hubs" => hubs(above)
    }
  end

  # Where the links would land if the ratio half of the rule were loosened. A corpus that shares its
  # words with one theory is one star, not a map, and that is worth knowing before anyone widens the
  # rule: the count per candidate is the difference between "a graph" and "everything joins the hub".
  defp hubs(rows) do
    rows
    |> Enum.frequencies_by(& &1["candidate_id"])
    |> Enum.map(fn {id, orphans} -> %{"candidate_id" => id, "orphans" => orphans} end)
    |> Enum.sort_by(&{-&1["orphans"], &1["candidate_id"] || ""})
    |> Enum.take(@near_shown)
    |> Enum.filter(&(&1["candidate_id"] != nil))
  end

  defp clears?(scored) do
    length(scored.shared) >= @min_shared and scored.ratio >= @min_ratio
  end

  defp scored(orphan, own, candidate) do
    theirs = candidate |> statement() |> TextMatch.content_words() |> MapSet.new()
    shared = MapSet.intersection(own, theirs)
    shorter = min(MapSet.size(own), MapSet.size(theirs))

    cond do
      shorter == 0 ->
        nil

      candidate["id"] == orphan["id"] ->
        nil

      parent_id(candidate) == orphan["id"] ->
        nil

      true ->
        %{
          orphan: orphan,
          candidate: candidate,
          shared: Enum.sort(shared),
          ratio: MapSet.size(shared) / shorter
        }
    end
  end

  defp post(link, _board, false, _opts) do
    %{
      orphan_id: link.orphan["id"],
      candidate_id: link.candidate["id"],
      shared: link.shared,
      ratio: Float.round(link.ratio, 3),
      posted: false
    }
  end

  defp post(link, board, true, opts) do
    attrs = attrs(link, opts)

    case board.post_evidence(link.orphan["id"], attrs, Keyword.take(opts, [:now])) do
      {:ok, _row} ->
        %{
          orphan_id: link.orphan["id"],
          candidate_id: link.candidate["id"],
          shared: link.shared,
          ratio: Float.round(link.ratio, 3),
          posted: true
        }

      {:error, reason} ->
        Logger.warning(
          "[Linker] could not link #{link.orphan["id"]} to #{link.candidate["id"]}: #{inspect(reason)}"
        )

        %{
          orphan_id: link.orphan["id"],
          candidate_id: link.candidate["id"],
          shared: link.shared,
          ratio: Float.round(link.ratio, 3),
          posted: false,
          error: reason
        }
    end
  end

  # The id is derived from the pair, so a second pass finds the row already in place by writing the
  # same key — and an orphan that has been linked has evidence, so it stops being an orphan. The set
  # drains; it does not accumulate.
  defp attrs(link, opts) do
    candidate_statement = clamp(statement(link.candidate), @statement_chars)

    %{
      "id" => id(link.orphan["id"], link.candidate["id"]),
      "stance" => "context",
      "summary" => summary(link),
      "source" => @source,
      "observed_by" => @observer,
      "observed_at" => Timestamp.utc_iso8601(now(opts)),
      "metadata" => %{
        "kind" => "link",
        "rule" => "shared_vocabulary",
        "shared" => link.shared,
        "ratio" => Float.round(link.ratio, 3),
        "candidate_id" => link.candidate["id"],
        "candidate_statement" => candidate_statement,
        "candidate_evidence" => evidence_count(link.candidate),
        "linker_version" => 1
      }
    }
  end

  defp summary(link) do
    "Belongs with #{link.candidate["id"]}: #{clamp(statement(link.candidate), @summary_chars)} " <>
      "Shared vocabulary: #{Enum.join(link.shared, ", ")}. " <>
      "A vocabulary link, not a verdict: this row adds context and leaves the standing alone."
  end

  @doc "The deterministic evidence id for a pair, so a link is written once however often it is planned."
  def id(orphan_id, candidate_id) do
    digest =
      :crypto.hash(:sha256, "#{orphan_id}\u0000#{candidate_id}")
      |> Base.encode16(case: :lower)
      |> binary_part(0, 16)

    "link-" <> digest
  end

  defp now(opts) do
    case Keyword.get(opts, :now) do
      %DateTime{} = dt -> dt
      _ -> DateTime.utc_now()
    end
  end

  defp orphan?(theory) do
    evidence_count(theory) == 0 and parent_id(theory) == nil and standing(theory) != "closed"
  end

  defp evidence_count(theory) do
    case theory["evidence_counts"] do
      %{} = counts ->
        Enum.sum(Enum.map(~w(support refute context), &integer(counts[&1])))

      _ ->
        length(List.wrap(theory["evidence"]))
    end
  end

  defp integer(n) when is_integer(n) and n > 0, do: n
  defp integer(_n), do: 0

  defp parent_id(theory), do: get_in(theory, ["metadata", "parent_theory_id"])

  defp standing(theory), do: to_string(theory["standing"] || "open")

  defp statement(theory) do
    case theory["statement"] do
      text when is_binary(text) -> text
      _ -> ""
    end
  end

  defp clamp(text, limit) do
    flat = text |> to_string() |> String.split() |> Enum.join(" ")
    if String.length(flat) <= limit, do: flat, else: String.slice(flat, 0, limit - 1) <> "…"
  end
end
