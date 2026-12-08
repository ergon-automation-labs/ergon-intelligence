defmodule BotArmyIntelligence.Domain.TextMatch do
  @moduledoc """
  Whether a ledger row is a candidate for a search query.

  A query is read as words, not as a phrase. Someone asking "why did the deploy
  ship older code" is describing the row that says the deploy built on the node's
  checkout and shipped the older version — and a substring match on the whole
  sentence finds nothing, so the ranker downstream never sees a candidate and the
  answer is "no ledger lessons matched". Matching *any* word is the generous side
  of the same question; ordering is still decided by token overlap in
  `BotArmyIntelligence.Memory`, so a loose candidate list
  costs a little work, not a wrong answer.

  Words shorter than #{3} characters ("ok", "!!") are not words worth matching, so
  a query made only of them keeps the old substring behaviour rather than matching
  every row.
  """

  @min_token 3
  @separator ~r/[^a-z0-9_]+/u

  @doc "The words a query is made of: lowercased, at least #{@min_token} characters."
  @spec words(term()) :: [String.t()]
  def words(query) when is_binary(query) do
    query
    |> String.downcase()
    |> String.split(@separator, trim: true)
    |> Enum.filter(&(String.length(&1) >= @min_token))
  end

  def words(_query), do: []

  # The words a ranking pass counts, as opposed to the words an answer is about.
  # Two lists on purpose: this one decides what a *match* may key on (grammar words
  # must not, or "what did the deploy do" ranks every row that says "do"), while
  # `@stopwords` below decides what a sentence is *about*. Dropping "the" from a
  # match and keeping "the" out of a content word are different jobs.
  @query_stopwords ~w(the and for with that this from what when where which while into over under your you are was were has have had not but all any can could should would about)

  @doc """
  Split `text` into the distinct ranked words: lowercased, at least `min_length`
  characters, no query stopwords, first appearance order preserved.
  """
  @spec tokens(term(), non_neg_integer()) :: [String.t()]
  def tokens(text, min_length) when is_binary(text) and is_integer(min_length) do
    text
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9_\-]+/, " ")
    |> String.split()
    |> Enum.reject(&(String.length(&1) < min_length or &1 in @query_stopwords))
    |> Enum.uniq()
  end

  def tokens(_text, _min_length), do: []

  @doc """
  True when any word of the query appears in any value of the row.

  A row is a map of already-normalised strings (see the domain modules), so this
  looks at every value; the id, class and task_id are as searchable as the reason.
  """
  @spec matches?(map(), term()) :: boolean()
  def matches?(row, query) when is_map(row) and is_binary(query) do
    case words(query) do
      [] -> contains?(row, String.downcase(query))
      words -> Enum.any?(words, &contains?(row, &1))
    end
  end

  def matches?(_row, _query), do: true

  # The words a sentence is *about*, as opposed to the words that hold it together. Kept here because
  # "what counts as a word" is one decision for the whole bridge: the Linker compares two claims with
  # this list, and a second copy elsewhere would let the same two sentences be "about the same thing"
  # in one module and not in another.
  @stopwords ~w(
    about above after again against also among another any because been before being below between
    both could does doing down during each either else even every from further have having here
    into itself just like made make many might more most much must near neither never next none
    nor not now off often once only other ought ours over same shall should since some such than
    that their theirs them then there these they this those though through thus toward under until
    upon very were what when where whether which while whom whose will with within without would
    your yours said says still being theory theories claim claims
  )
  @content_min 4

  @doc """
  The content words of a sentence: lowercased, at least #{@content_min} letters, no stopwords, no bare numbers.

  Order is first appearance and repeats are kept; a caller that counts uses `Enum.uniq/1`.
  """
  @spec content_words(term()) :: [String.t()]
  def content_words(text) when is_binary(text) do
    text
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9'\s]+/u, " ")
    |> String.split()
    |> Enum.map(&String.trim(&1, "'"))
    |> Enum.filter(&(&1 != "" and String.length(&1) >= @content_min and &1 not in @stopwords))
    |> Enum.reject(&(&1 =~ ~r/^\d+$/))
  end

  def content_words(_text), do: []

  defp contains?(row, needle) do
    row
    |> Map.values()
    |> Enum.any?(&String.contains?(String.downcase(to_string(&1)), needle))
  end
end
