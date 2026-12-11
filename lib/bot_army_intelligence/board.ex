defmodule BotArmyIntelligence.Board do
  @moduledoc """
  The board's request doors, answered where the board lives.

  Every subject here used to be answered by `claude_bridge`, which read the same KV
  bucket from inside another bot. The reader and the store were in different processes,
  so a write door and a read door could disagree about a row that had just landed. They
  are one process now: this module answers the door, and `BotArmyIntelligence.Blackboard`
  is the only reader.

  ## The shapes are the contract

  The reply body is exactly what the bridge built (`Reply.ok(%{key => value})` and the
  three named failures), because callers hold those shapes: `global_surface` reads
  `data.categories.categories` and `data.theories.theories`, and a `theory.get` miss is
  `"Theory not found"` with `:not_found`. Moving the door must not move the words.

  ## What stayed behind, and why

  Two doors still answer in the bridge, each because it carries a closure the bridge
  owns: `link` needs the `Linker` its hourly loop shares, and `falsify` needs `Decision`
  and the model config. Neither is a second reader of the board for a caller's sake —
  both are the next move. The board's scheduled writers (the analyst pass, the surprise
  wake, the falsifier loop) also still run in the bridge.
  """

  alias BotArmyIntelligence.{Blackboard, BoardAsk, Sieve}
  alias BotArmyLibraryRuntime.NATS.{Connection, Reply}

  @prefix "bridge.nexus.intelligence."

  # The doors this module answers, in the order an operator reads them. `read: true`
  # subjects publish an `operator.read.record` receipt, exactly as the bridge's doors did.
  @doors [
    %{subject: "blackboard.theory.post", name: "theory.post"},
    %{subject: "blackboard.evidence.post", name: "evidence.post"},
    %{subject: "blackboard.theory.get", name: "theory.get", read: true},
    %{subject: "blackboard.theories.list", name: "theories.list", read: true},
    %{subject: "blackboard.evidence.list", name: "evidence.list", read: true},
    %{subject: "blackboard.theory.promote", name: "theory.promote"},
    %{subject: "blackboard.promotions.list", name: "promotions.list", read: true},
    %{subject: "blackboard.sieve.pass", name: "sieve.pass"},
    %{subject: "blackboard.sieve.digest", name: "sieve.digest", read: true},
    %{subject: "blackboard.sieve.interrupts", name: "interrupts.list", read: true},
    %{subject: "blackboard.theory.close", name: "theory.close"},
    %{subject: "blackboard.categories.list", name: "categories.list", read: true},
    %{subject: "blackboard.ask", name: "ask", read: true},
    %{subject: "insight.rate", name: "insight.rate"},
    %{subject: "models.scorecard", name: "models.scorecard"}
  ]

  @doc "Subjects this module answers, by public subject and door name."
  def doors, do: Enum.map(@doors, &%{&1 | subject: @prefix <> &1.subject})

  # What discovery says about a door. These are the bridge's registry sentences, kept
  # word for word: an operator reading `bot_army.registry.bots.list` should not have to
  # relearn a subject because the answering process changed.
  @descriptions %{
    "theory.post" => "Post a theory to the shared NATS KV blackboard",
    "evidence.post" => "Attach support, refute, or context evidence to a blackboard theory",
    "theory.get" => "Read one theory with its evidence and computed standing",
    "theories.list" => "List blackboard theories newest first with evidence counts",
    "evidence.list" => "List evidence rows newest first, optionally for one theory or one stance",
    "theory.promote" => "Promote a supported theory into durable, append-only memory",
    "theory.close" =>
      "Retire a theory with a reason: closed is not refuted, it is no longer open",
    "promotions.list" =>
      "List promoted theory snapshots newest first, by tier and since when asked",
    "sieve.pass" =>
      "Run the anti-fatigue gate: promote claims whose corroborations crossed three or five in a week",
    "sieve.digest" =>
      "What the gate promoted in the last day: high first, counts, and the thresholds that would fill it",
    "interrupts.list" =>
      "What the high tier paged: one delivery record per promotion, sent or failed, with the level and hits it carried",
    "categories.list" => "List the fixed theory categories with theory and evidence counts",
    "ask" =>
      "Ask the blackboard a question: ranked, linked articles, conclusions and claims whose words match. Read-only, no model",
    "insight.rate" =>
      "Rate an Analyst insight's usefulness 1-5 (one rating per rater per insight)",
    "models.scorecard" => "Per-model usefulness: insights produced, rated, and the mean rating"
  }

  @doc "The registry sentence for a door."
  def description(name), do: Map.fetch!(@descriptions, name)

  @doc "The door name for a public subject, or `nil`."
  def name_for(subject) do
    case Enum.find(@doors, &(@prefix <> &1.subject == subject)) do
      nil -> nil
      %{name: name} -> name
    end
  end

  @doc "Whether a door is a read door that owes the fleet a receipt."
  def read?(subject) do
    case Enum.find(@doors, &(@prefix <> &1.subject == subject)) do
      %{read: true} -> true
      _ -> false
    end
  end

  @doc """
  Answer one door. Returns `{body, effects}` where `body` is the JSON the caller reads
  and `effects` are the fire-and-forget publishes the answer implies.

  `:conn` is used to measure the reply budget: a full board is bigger than the broker's
  payload cap, and `theory.get` trims its evidence rows to fit rather than failing.
  """
  @spec answer(String.t(), map(), keyword()) :: {binary(), [{:publish, String.t(), map()}]}
  def answer(name, params, opts \\ [])

  def answer("theory.post", params, opts) do
    reply("theory", board(opts).post_theory(params))
  end

  def answer("evidence.post", params, opts) do
    case board(opts).post_evidence(Map.get(params, "theory_id"), params) do
      {:ok, evidence} = ok ->
        # The wake is a cast, never part of the reply: the caller is owed an answer about
        # the row, not about the analysis. The bridge's Surprise GenServer listens.
        {body, []} = reply("evidence", ok)

        {body,
         [
           {:publish, "bridge.nexus.intelligence.surprise.consider",
            %{"theory_id" => evidence["theory_id"]}}
         ]}

      other ->
        reply("evidence", other)
    end
  end

  def answer("theory.get", params, opts) do
    id = Map.get(params, "id") || Map.get(params, "theory_id")

    window =
      [evidence_limit: Map.get(params, "evidence_limit"), since: Map.get(params, "since")]
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)

    reply("theory", id |> board(opts).get_theory(window) |> fit_theory_reply(opts))
  end

  def answer("theory.promote", params, opts) do
    reply("promotion", board(opts).promote(Map.get(params, "theory_id"), params))
  end

  def answer("promotions.list", params, opts) do
    reply(
      "promotions",
      board(opts).list_promotions(
        limit: Map.get(params, "limit"),
        min_tier: Map.get(params, "min_tier"),
        since: Map.get(params, "since")
      )
    )
  end

  # The anti-fatigue gate, on demand: classify the newest theories and promote the ones
  # whose corroborations crossed a line. The loop runs the same pass on a timer, so this
  # door exists for an operator and for a digest that wants today's levels now.
  def answer("sieve.pass", _params, opts) do
    reply("sieve", Sieve.pass(Keyword.take(opts, [:board, :now, :scan])))
  end

  # The reader half of the ladder: what crossed a line in the last day, high first, with
  # the thresholds that would fill an empty answer.
  def answer("sieve.digest", params, opts) do
    reply(
      "sieve",
      Sieve.Digest.build(
        Keyword.take(opts, [:board, :now]) ++
          [
            window_hours: Map.get(params, "window_hours"),
            since: Map.get(params, "since"),
            limit: Map.get(params, "limit")
          ]
      )
    )
  end

  # The delivery half of the ladder: a digest says what crossed a line, this says whether
  # anyone was told. A high promotion with no record here is a page that has not landed.
  def answer("interrupts.list", params, opts) do
    reply("interrupts", board(opts).list_interrupts(limit: Map.get(params, "limit")))
  end

  def answer("theory.close", params, opts) do
    reply("theory", board(opts).close_theory(Map.get(params, "theory_id"), params))
  end

  def answer("theories.list", params, opts) do
    board(opts).list_theories(
      limit: Map.get(params, "limit"),
      category: Map.get(params, "category"),
      include_seed: Map.get(params, "include_seed") == true,
      # `!= false`, not `== true`: the default is the one the caller has always been
      # given, and a move that also changes the default changes what every reader sees.
      # A page that carries too much is trimmed by `fit_theories/2` below and says so,
      # which is the one answer a reader can act on: the newest theories, and how many
      # there were.
      evidence: Map.get(params, "evidence") != false,
      evidence_limit: Map.get(params, "evidence_limit")
    )
    |> reply_page("theories", opts)
  end

  # Rows, not counts: asking "what landed this week" used to mean pulling sixty theories
  # with their rows inside them. A row names its theory.
  def answer("evidence.list", params, opts) do
    reply(
      "evidence",
      list_evidence(
        board(opts),
        Map.get(params, "theory_id"),
        Map.get(params, "limit"),
        Map.get(params, "stance")
      )
    )
  end

  def answer("categories.list", params, opts) do
    reply(
      "categories",
      board(opts).categories(include_seed: Map.get(params, "include_seed") == true)
    )
  end

  def answer("ask", params, _opts) do
    reply("answer", BoardAsk.ask(params, include_seed: Map.get(params, "include_seed") == true))
  end

  def answer("insight.rate", params, opts) do
    reply("rating", board(opts).post_rating(Map.get(params, "insight_id"), params))
  end

  def answer("models.scorecard", _params, opts) do
    reply("models", board(opts).model_scorecard())
  end

  ## Evidence listing

  # One theory's rows come back oldest first from the store; a list door answers newest
  # first, so the reader does not have to reverse a page to see the newest verdict.
  #
  # The store caps a read at 200 rows, so a stance filter applies to the newest 200 and
  # then cuts to `limit`. Filtering after a limit would answer "none" whenever the newest
  # page happened to hold none of the stance asked for, which reads as an empty ledger
  # rather than a narrow page.
  @evidence_scan 200

  defp list_evidence(board, nil, limit, stance) do
    with {:ok, rows} <- board.list_evidence(limit: scan_width(limit, stance)) do
      {:ok, rows |> Enum.filter(&stance_filter(&1, stance)) |> Enum.take(normalize_limit(limit))}
    end
  end

  defp list_evidence(board, theory_id, limit, stance) do
    with {:ok, rows} <- board.evidence(theory_id) do
      rows =
        rows
        |> Enum.filter(&stance_filter(&1, stance))
        |> Enum.reverse()
        |> Enum.take(normalize_limit(limit))

      {:ok, rows}
    end
  end

  defp stance_filter(_row, nil), do: true
  defp stance_filter(row, stance), do: row["stance"] == stance

  defp scan_width(_limit, nil), do: nil
  defp scan_width(_limit, _stance), do: @evidence_scan

  defp normalize_limit(nil), do: 50
  defp normalize_limit(value) when is_integer(value) and value > 0, do: value
  defp normalize_limit(_), do: 50

  # The board is injectable so a test never needs a live KV: the doors are shapes and
  # decisions, and the store is one module behind them.
  defp board(opts), do: Keyword.get(opts, :board, Blackboard)

  ## Replies

  defp fit_theory_reply({:ok, theory}, opts),
    do: {:ok, Blackboard.fit_evidence(theory, reply_budget(opts))}

  defp fit_theory_reply(other, _opts), do: other

  # A list read is a page, not a dump. The live board's default `theories.list` measured
  # 6,325,355 bytes against a 943,718-byte connection, so the honest answer was never
  # delivered at all. Fit the page, and when rows were left out say how many there were:
  # a short page must never read as a short board.
  defp reply_page({:ok, rows}, key, opts) when is_list(rows) do
    fitted = Blackboard.fit_theories(rows, reply_budget(opts))
    total = length(rows)

    data =
      if length(fitted) == total do
        %{key => fitted}
      else
        %{key => fitted, "#{key}_total" => total, "#{key}_truncated" => true}
      end

    {Reply.ok(data), []}
  end

  defp reply_page(other, key, _opts), do: reply(key, other)

  # What the reply may weigh, leaving room for the envelope `Reply.ok` wraps it in.
  defp reply_budget(opts) do
    envelope = 4_096
    conn = Keyword.get(opts, :conn)

    Connection.payload_budget(conn) - envelope
  end

  defp reply(key, {:ok, value}) do
    {Reply.ok(%{key => value}), []}
  end

  defp reply(_key, {:error, :theory_not_found}) do
    {Reply.error("Theory not found", :not_found), []}
  end

  defp reply(_key, {:error, {:store, reason}}) do
    {Reply.error("Blackboard store failed: #{inspect(reason)}", :upstream_error), []}
  end

  defp reply(_key, {:error, {:connection, reason}}) do
    {Reply.error("Blackboard connection failed: #{inspect(reason)}", :upstream_error), []}
  end

  defp reply(_key, {:error, reason}) do
    {Reply.error("Blackboard refused this entry: #{inspect(reason)}", :validation_error), []}
  end
end
