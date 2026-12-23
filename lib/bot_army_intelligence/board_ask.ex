defmodule BotArmyIntelligence.BoardAsk do
  @moduledoc """
  A question put to the blackboard, answered with what is written on it.

  Read-only and deterministic: no model is called, and nothing is written. The answer is a
  ranked list of **sources**, each one a row that is on the board, so every line can be checked.

  Three kinds of row can answer:

    * `article` - a piece of evidence with a link, matched on its title. The RSS streams'
      own statements ("RSS findings for rss_x_stream") say nothing about content, so the
      articles are what carry the words.
    * `conclusion` - an analyst insight, matched on its statement and reasoning. This is what
      the system concluded.
    * `claim` - any other theory with a statement of its own (an agent's claim).

  An article posted more than once is one article: the copy with the highest sieve score
  stands, then the newest.

  Matching is on words, with a trailing `s` ignored. "compilers" will not find "Cranelift",
  and the answer says so when nothing matched, instead of saying the board is empty.
  """

  alias BotArmyIntelligence.Blackboard
  alias BotArmyIntelligence.Domain.TextMatch

  @default_limit 10
  @max_limit 25
  @max_question 500
  @max_text 280
  @min_token 2
  @short_stopwords ~w(of to in on is it an as at be by do he if me my no or so up us we)
  # Words that frame a question without being about anything.
  @question_words ~w(what whats how why who when where which has have had been being was were are is about written wrote tell show find found any some does did do there their they them these those say said saying gathered concluded conclude thing things)
  @stream_prefix "RSS findings for "
  @title_prefix "High-signal RSS item: "
  @kind_order %{"conclusion" => 0, "claim" => 1, "article" => 2}

  @doc """
  Ask the board. `params` carries `"question"` (required), and optionally `"category"` and
  `"limit"`. Options: `:include_seed`, and the `Blackboard` test seams (`:kv`, `:conn`, `:bucket`).
  """
  @spec ask(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def ask(params, opts \\ []) when is_map(params) do
    with {:ok, question} <- question(params["question"]),
         {:ok, category} <- category(params["category"]),
         {:ok, snapshot} <- Blackboard.snapshot(opts) do
      {:ok, answer(question, category, limit(params["limit"]), snapshot)}
    end
  end

  @doc false
  def answer(question, category, limit, %{theories: theories, evidence: evidence}) do
    words = terms(question)
    # A closed claim is retired, not answered: the reader asked what we believe, and a row we
    # stopped testing is not a belief we hold. It stays readable by id and on the board.
    scoped =
      Enum.filter(theories, fn theory ->
        theory["closed"] == nil and (category == nil or theory["category"] == category)
      end)

    by_id = Map.new(scoped, &{&1["id"], &1})

    articles = articles(evidence, by_id)
    prose = prose(scoped, Enum.group_by(evidence, & &1["theory_id"]))

    rows = Enum.map(articles ++ prose, &with_terms/1)
    weights = weights(rows, words)

    hits =
      rows
      |> Enum.map(&match(&1, words, weights))
      |> Enum.reject(&(&1["relevance"] == 0))

    shown =
      hits
      |> Enum.sort_by(&sort_key/1)
      |> Enum.take(limit)
      |> Enum.map(&Map.delete(&1, "_at"))

    %{
      "question" => question,
      "words" => words,
      "category" => category,
      "hits" => shown,
      "matched" => %{
        "total" => length(hits),
        "shown" => length(shown),
        "articles" => Enum.count(hits, &(&1["kind"] == "article")),
        "conclusions" => Enum.count(hits, &(&1["kind"] == "conclusion")),
        "claims" => Enum.count(hits, &(&1["kind"] == "claim"))
      },
      "scanned" => %{
        "theories" => length(scoped),
        "articles" => length(articles),
        "conclusions_and_claims" => length(prose)
      },
      "note" => note(words, hits, articles, prose),
      "limits" => [
        "Read-only: nothing is written and no model is called.",
        "Matching is on words in titles, conclusions and claims; a related idea in other words is not found.",
        "An article's score is the sieve's 0-10 reading, not how well it answers this question."
      ]
    }
  end

  defp articles(evidence, by_id) do
    evidence
    |> Enum.filter(&(&1["stance"] == "support" and Map.has_key?(by_id, &1["theory_id"])))
    |> Enum.flat_map(&article(&1, by_id))
    |> Enum.group_by(& &1["url"])
    |> Enum.map(fn {_url, copies} ->
      Enum.max_by(copies, &{&1["score"] || -1, &1["_at"]})
    end)
  end

  defp article(row, by_id) do
    case link(row["source_url"]) || link(get_in(row, ["metadata", "url"])) do
      nil ->
        []

      url ->
        [
          %{
            "kind" => "article",
            "theory_id" => row["theory_id"],
            "category" => by_id[row["theory_id"]]["category"],
            "title" => title(row, url),
            "url" => url,
            "score" => score(get_in(row, ["metadata", "score"])),
            "_at" => row["observed_at"] || row["created_at"] || "",
            "freshness_weight" =>
              Blackboard.weight_for_stamp(row["observed_at"] || row["created_at"]),
            "_text" => title(row, url)
          }
        ]
    end
  end

  defp prose(theories, evidence) do
    theories
    |> Enum.reject(&stream?/1)
    |> Enum.map(fn theory ->
      reasoning = get_in(theory, ["metadata", "reasoning"])
      statement = to_string(theory["statement"] || "")
      freshness = Blackboard.freshness(theory, Map.get(evidence, theory["id"], []))

      %{
        "kind" =>
          if(String.starts_with?(to_string(theory["id"]), "insight-"),
            do: "conclusion",
            else: "claim"
          ),
        "theory_id" => theory["id"],
        "category" => theory["category"],
        "title" => clamp(statement, @max_text),
        "url" => nil,
        "score" => nil,
        "standing" => theory["standing"],
        "_at" => theory["created_at"] || "",
        "_text" => statement <> " " <> if(is_binary(reasoning), do: reasoning, else: "")
      }
      |> Map.merge(freshness)
    end)
  end

  defp stream?(theory), do: String.starts_with?(to_string(theory["statement"]), @stream_prefix)

  defp with_terms(row), do: Map.put(row, "_terms", row["_text"] |> terms() |> MapSet.new())

  # A word that few rows contain says more than one that most do, so a matched word is worth
  # more the rarer it is on the board being asked.
  defp weights(rows, words) do
    total = length(rows)

    Map.new(words, fn word ->
      containing = Enum.count(rows, &MapSet.member?(&1["_terms"], word))
      {word, :math.log((total + 1) / (containing + 1)) + 1}
    end)
  end

  defp match(row, words, weights) do
    matched = Enum.filter(words, &MapSet.member?(row["_terms"], &1))

    row
    |> Map.drop(["_text", "_terms"])
    |> Map.put("relevance", length(matched))
    |> Map.put(
      "weight",
      matched
      |> Enum.map(&weights[&1])
      |> Enum.sum()
      |> Kernel.*(Map.get(row, "freshness_weight", 1.0))
      |> Float.round(2)
    )
    |> Map.put("matched", matched)
  end

  # Heaviest matched words first; a conclusion before a claim before an article on a tie; then
  # the sieve's score; then the newest.
  defp sort_key(hit) do
    {-hit["weight"], Map.fetch!(@kind_order, hit["kind"]), -(hit["score"] || -1),
     invert(hit["_at"])}
  end

  defp invert(stamp), do: stamp |> String.to_charlist() |> Enum.map(&(-&1))

  defp terms(text) do
    text
    |> TextMatch.tokens(@min_token)
    |> Enum.reject(&(&1 in @short_stopwords or &1 in @question_words))
    |> Enum.map(&stem/1)
    |> Enum.uniq()
  end

  # Light suffix stripping, so "sandboxed" and "sandboxes" find "sandbox" and "compilers" finds
  # "compiler". It is not a stemmer: "compiling" and "compile" still differ.
  defp stem(word) do
    cond do
      String.length(word) > 5 and String.ends_with?(word, "ing") ->
        String.slice(word, 0..-4//1)

      String.length(word) > 4 and String.ends_with?(word, "ed") ->
        String.slice(word, 0..-3//1)

      Regex.match?(~r/(x|ss|ch|sh)es$/, word) and String.length(word) > 4 ->
        String.slice(word, 0..-3//1)

      String.length(word) > 3 and String.ends_with?(word, "s") and
          not String.ends_with?(word, "ss") ->
        String.slice(word, 0..-2//1)

      true ->
        word
    end
  end

  defp note([], _hits, _articles, _prose),
    do:
      "No words in the question could be matched (very short words and common words are ignored)."

  defp note(_words, [], [], []),
    do: "The board has no articles, conclusions or claims in this scope."

  defp note(_words, [], _articles, _prose),
    do:
      "No titles, conclusions or claims contain these words. That does not mean the board has nothing on the subject: try other words, or a different spelling."

  defp note(_words, _hits, _articles, _prose), do: nil

  defp question(q) when is_binary(q) do
    case String.trim(q) do
      "" ->
        {:error, {:invalid, :question}}

      trimmed when byte_size(trimmed) > @max_question ->
        {:error, {:too_large, :question, @max_question}}

      trimmed ->
        {:ok, trimmed}
    end
  end

  defp question(_), do: {:error, {:invalid, :question}}

  defp category(nil), do: {:ok, nil}
  defp category(c) when is_binary(c) and c != "", do: {:ok, c}
  defp category(_), do: {:error, {:invalid, :category}}

  defp limit(n) when is_integer(n), do: n |> max(1) |> min(@max_limit)
  defp limit(_), do: @default_limit

  defp link(url) when is_binary(url) do
    url = String.trim(url)

    case URI.parse(url) do
      %URI{scheme: scheme, host: host}
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        url

      _ ->
        nil
    end
  end

  defp link(_), do: nil

  defp title(row, url) do
    from_meta = get_in(row, ["metadata", "title"])
    from_summary = row["summary"] |> to_string() |> String.replace_prefix(@title_prefix, "")

    [from_meta, from_summary]
    |> Enum.find(&(is_binary(&1) and String.trim(&1) != ""))
    |> case do
      nil -> url
      text -> clamp(text, @max_text)
    end
  end

  defp score(n) when is_integer(n) and n in 0..10, do: n
  defp score(_), do: nil

  defp clamp(text, max) do
    text = String.trim(text)
    if String.length(text) <= max, do: text, else: String.slice(text, 0, max) <> "…"
  end
end
