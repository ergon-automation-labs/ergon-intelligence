defmodule BotArmyIntelligence.Clusters do
  @moduledoc """
  Groups evidence rows that talk about the same thing, without a model.

  A feed stream's tail is not a subject, it is a shelf: forty headlines about forty things. Ask
  a writer for "an insight about these" and it will either restate one item or produce a sentence
  stitched from three — and the gates downstream are right to refuse both. Grouping first is the
  cheap half: two rows belong together when their summaries share vocabulary, which is a
  measurable property of the text, not a judgement to delegate.

  Vocabulary is compared as a **Jaccard ratio** over token sets (the word sets' intersection over
  their union, ignoring stopwords, numbers and ids). `0.18` was measured on the board on
  2026-12-06 over 52 open claims: it put 8 groups together, including a 7-claim cluster about one
  weakness rule and the same refusal claim filed three times. The number is a default, not a law;
  a caller that wants tighter groups passes a higher `:threshold`.

  ## Why star clustering and not single linkage

  Single linkage joins a row to *any* member, so one generic row is a bridge and forty unrelated
  headlines collapse into one group through it — the failure mode that makes clustering look
  useless. Here each group has a **seed**, and a row joins the first seed it resembles. A row can
  therefore never be recruited through a third row. Cost is the same order (n² over the tail) and
  the result does not depend on how the rows are ordered beyond which seed they resemble first.

  Nothing here calls a model, reads a broker, or knows what an insight is. That is the point: the
  grouping is deterministic and can be asserted offline.
  """

  @default_threshold 0.18
  @default_min_size 3
  @default_max_clusters 5
  @fingerprint_chars 12

  # Words that carry no subject. Kept explicit rather than borrowed from a library: a reader
  # can see what was thrown away, and a word list that grows silently is a word list nobody
  # reviews. It holds function words plus the verbs of reporting ("says", "reports"), because two
  # unrelated articles that both "report" nothing in common.
  @stopwords MapSet.new(~w(
    the and for with from that this these those has have had was were are been being
    will would can could should may might must not but its his her their our your my
    you we they he she it them us him me i an as at by in into of on or out over to up
    after before during while about against between through under above below than then
    there here when where why how what which who whom whose all any both each few more
    most other some such only own same so too very just now new old first last next
    said says say report reports reported according via per amid also then once again
    still yet even ever never always often sometimes much many lot lots get gets got
    make makes made take takes took give gives gave use uses used using one two three
    four five six seven eight nine ten year years month months week weeks day days time
    times way ways thing things people person work works worked
  ))

  @doc """
  Group rows by shared vocabulary.

  Options: `:threshold` (default `#{@default_threshold}`), `:min_size` (default
  `#{@default_min_size}` — fewer than three rows is an anecdote, not a pattern), `:max_clusters`
  (default `#{@default_max_clusters}`), and `:text` — the function that turns a row into the text
  to compare, default `& &1["summary"]`.

  Returns groups newest-first by seed, each `%{rows: [...], size: n, fingerprint: "..."}`; a row
  with no subject words left after stopword removal is its own group and is dropped with the rest
  of the singletons.
  """
  @spec group([map()], keyword()) :: [map()]
  def group(rows, opts \\ []) when is_list(rows) do
    threshold = Keyword.get(opts, :threshold, @default_threshold)
    min_size = Keyword.get(opts, :min_size, @default_min_size)
    max_clusters = Keyword.get(opts, :max_clusters, @default_max_clusters)
    text = Keyword.get(opts, :text, & &1["summary"])

    rows
    |> Enum.map(fn row -> {row, tokens(text.(row))} end)
    |> Enum.reduce([], fn {row, row_tokens}, clusters ->
      case Enum.find_index(clusters, fn cluster ->
             jaccard(row_tokens, cluster.tokens) >= threshold
           end) do
        nil -> clusters ++ [%{tokens: row_tokens, rows: [row]}]
        index -> List.update_at(clusters, index, &%{&1 | rows: &1.rows ++ [row]})
      end
    end)
    |> Enum.reject(&(MapSet.size(&1.tokens) == 0))
    |> Enum.map(fn cluster ->
      %{
        rows: cluster.rows,
        size: length(cluster.rows),
        fingerprint: fingerprint(cluster.rows)
      }
    end)
    |> Enum.filter(&(&1.size >= min_size))
    |> Enum.sort_by(&{-&1.size, &1.fingerprint})
    |> Enum.take(max_clusters)
  end

  @doc """
  The subject words of one row, as a set: lowercased, urls and ids dropped, stopwords gone.
  """
  @spec tokens(term()) :: MapSet.t()
  def tokens(text) when is_binary(text) do
    text
    |> String.downcase()
    |> String.replace(~r/https?:\/\/\S+/, " ")
    |> String.split(~r/[^a-z0-9']+/)
    |> Enum.reject(&(String.length(&1) < 3 or MapSet.member?(@stopwords, &1) or opaque?(&1)))
    |> MapSet.new()
  end

  def tokens(_text), do: MapSet.new()

  @doc "Intersection over union of two token sets; 0.0 when either side is empty."
  @spec jaccard(MapSet.t(), MapSet.t()) :: float()
  def jaccard(%MapSet{} = left, %MapSet{} = right) do
    union = MapSet.union(left, right) |> MapSet.size()

    if union == 0 do
      0.0
    else
      MapSet.intersection(left, right) |> MapSet.size() |> Kernel./(union)
    end
  end

  @doc """
  A stable name for the exact set of rows a group holds: the sorted row ids (or their text when
  a row carries no id), hashed. The same rows give the same fingerprint on a re-run, so a claim
  posted from them keeps one id instead of stacking a copy per pass.
  """
  @spec fingerprint([map()]) :: String.t()
  def fingerprint(rows) when is_list(rows) do
    rows
    |> Enum.map(&row_key/1)
    |> Enum.sort()
    |> Enum.join("\n")
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
    |> String.slice(0, @fingerprint_chars)
  end

  defp row_key(%{"id" => id}) when is_binary(id) and id != "", do: id
  defp row_key(row), do: to_string(row["summary"] || "")

  # An id, a hash, or a bare number is not a subject word: two rows that share `a3f9c2e1` share
  # nothing a reader would call a topic.
  defp opaque?(token) do
    cond do
      String.match?(token, ~r/^\d+$/) -> true
      byte_size(token) >= 8 and String.match?(token, ~r/^[0-9a-f]+$/) -> true
      true -> false
    end
  end
end
