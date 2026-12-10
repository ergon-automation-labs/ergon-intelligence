defmodule BotArmyIntelligence.Sieve do
  @moduledoc """
  The anti-fatigue gate: recurrence promotes a signal, severity does not.

  `docs/architecture/SOVEREIGN_INTELLIGENCE_LOOPS.md` §4 gives the ladder — **Low** is
  logged and never shown, **Medium** (a recurring pattern, 3+ hits) folds into the daily
  digest, **High** (5+) is worth interrupting someone for. Until now only the word existed:
  the board counted support (`+4 -0`), a human could promote a theory by hand, and nothing
  ever turned the count into a level. `promotion_count` was 0 on every claim on the board
  on 2026-12-10, including claims carrying four corroborating rows.

  This module answers one question about one theory: *how many times has this been
  corroborated inside the window, and what level does that buy?*

  ## A hit is a row, counted from the store

  A hit is one `support` evidence row inside `@window_days`. Not a log line, not a
  counter this process keeps: the board is the record, so a restart cannot lose the
  count and a second reader gets the same answer. A promotion that only logs is not a
  promotion — it is the same shape as a door that answers "success" for an action the
  store never took.

  ## Only a claim can be promoted

  A stream theory (`rss_ai_stream`) is a *bucket*: 1492 rows in it is volume, not
  corroboration, and promoting a bucket would alert a human that "news happened". So the
  gate asks the board's own question first — does the theory carry a `falsified_if`? A
  claim nobody can check is a topic with better grammar (`StreamReader`), and a bucket
  nobody can check is a topic with more rows.

  ## The window is a decision, not a default

  §8 of the design note asks "3 hits over what window? Who tunes it?" — one week, and it
  is named in every classification rather than implied. A week is the span the board's
  own reader groups rows over; a fortnight of quiet should promote nothing, and a claim
  that recurs for a month should not be promoted twice for the same rows.

  ## Contention is not recurrence

  Promotion keeps the board's existing bar: only a `supported` theory is promoted
  (`Blackboard.promotable/1`). A contested theory has an unanswered refutation, and
  interrupting a human with a question the fleet has not settled is the noise this gate
  exists to stop.
  """

  @medium_hits 3
  @high_hits 5
  @window_days 7
  @seconds_per_day 86_400

  # How many theories one pass reads. The board answers one bucket scan, so the pass is
  # cheap, but the reply is not the point: the newest theories are the ones whose counts
  # moved, and a claim that has been quiet for a month does not become interesting by
  # being re-read.
  @default_scan 60

  require Logger

  alias BotArmyIntelligence.Blackboard

  @doc "Corroborations needed for Medium, the digest tier."
  @spec medium_hits() :: pos_integer()
  def medium_hits, do: @medium_hits

  @doc "Corroborations needed for High, the interrupt tier."
  @spec high_hits() :: pos_integer()
  def high_hits, do: @high_hits

  @doc "How far back a hit still counts."
  @spec window_days() :: pos_integer()
  def window_days, do: @window_days

  @doc """
  The level a hit count earns: `"low"`, `"medium"`, or `"high"`.
  """
  @spec tier(term()) :: String.t()
  def tier(hits) when is_integer(hits) and hits >= @high_hits, do: "high"
  def tier(hits) when is_integer(hits) and hits >= @medium_hits, do: "medium"
  def tier(_hits), do: "low"

  @doc "How high a level is, so a caller can tell a rise from a repeat."
  @spec rank(term()) :: 0..2
  def rank("high"), do: 2
  def rank("medium"), do: 1
  def rank(_tier), do: 0

  @doc """
  The ladder itself, for a surface that has to explain what would fill it.

  A quiet gate and a broken gate look identical from the outside, and a digest that
  prints an empty heading reads as the second. One reader of these numbers keeps a card
  and the gate from drifting apart.
  """
  def thresholds do
    %{"medium_hits" => @medium_hits, "high_hits" => @high_hits, "window_days" => @window_days}
  end

  @doc """
  True when `tier` is a level above `last`.

  Transitions, not thresholds: a claim that keeps being corroborated past five hits must
  not re-promote (and re-alert) on every row. One promotion per level, and the level
  below Medium buys nothing at all — that is the anti-fatigue half of the rule.
  """
  @spec rise?(term(), term()) :: boolean()
  def rise?(tier, last), do: rank(tier) > rank(last) and rank(tier) > 0

  @doc """
  Support rows inside the window.

  A row whose date cannot be read is not counted: "I cannot tell when this was observed"
  is not corroboration, and a gate that guesses is a gate that promotes on a typo.
  """
  @spec hits(term(), keyword()) :: non_neg_integer()
  def hits(evidence, opts \\ [])

  def hits(evidence, opts) when is_list(evidence) do
    cutoff = cutoff(opts)
    Enum.count(evidence, &(support?(&1) and inside?(&1["created_at"], cutoff)))
  end

  def hits(_evidence, _opts), do: 0

  @doc """
  The classification of one theory's evidence: `%{"tier", "hits", "window_days"}`.

  `:now` is injectable so the window is assertable without a clock.
  """
  @spec classify(term(), keyword()) :: %{String.t() => term()}
  def classify(evidence, opts \\ []) do
    hits = hits(evidence, opts)
    %{"tier" => tier(hits), "hits" => hits, "window_days" => @window_days}
  end

  @doc """
  True when this theory is a claim the gate may promote, i.e. it says how to prove it
  wrong. Buckets are not claims.
  """
  @spec claim?(term()) :: boolean()
  def claim?(%{} = theory) do
    falsifier(theory) not in [nil, ""]
  end

  def claim?(_theory), do: false

  @doc "The falsifier a theory states, top level or in metadata, or `nil`."
  @spec falsifier(term()) :: String.t() | nil
  def falsifier(%{} = theory) do
    theory["falsified_if"] || get_in(theory, ["metadata", "falsified_if"]) || nil
  end

  def falsifier(_theory), do: nil

  defp support?(%{"stance" => "support"}), do: true
  defp support?(_row), do: false

  defp inside?(created_at, cutoff) when is_binary(created_at) do
    case DateTime.from_iso8601(created_at) do
      {:ok, at, _offset} -> DateTime.compare(at, cutoff) != :lt
      _ -> false
    end
  end

  defp inside?(_created_at, _cutoff), do: false

  defp cutoff(opts) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    DateTime.add(now, -@window_days * @seconds_per_day, :second)
  end

  @doc """
  Classify the board and promote what has earned it. Returns the promotions written.

  One bucket scan for the candidates (`list_theories/1` decorates each theory with its own
  evidence and promotions), then one `promote/2` per claim whose level rose. A pass is
  idempotent: the promotion id is the theory and the level, so a second pass over the same
  rows writes nothing.

  Options: `:board` (default `Blackboard`), `:scan` (default `#{@default_scan}`), `:now`,
  plus whatever the store itself takes (`:conn`, `:kv`, …) — a gate is a client of the
  store, not a second place that knows how the store is reached.
  """
  @spec pass(keyword()) :: {:ok, [map()]} | {:error, term()}
  def pass(opts \\ []) do
    board = Keyword.get(opts, :board, Blackboard)
    store_opts = Keyword.drop(opts, [:board, :scan])

    with {:ok, theories} <-
           board.list_theories([limit: Keyword.get(opts, :scan, @default_scan)] ++ store_opts) do
      promotions =
        theories
        |> Enum.filter(&candidate?/1)
        |> Enum.map(&promote(board, &1, store_opts))
        |> Enum.reject(&is_nil/1)

      {:ok, promotions}
    end
  end

  # Closed theories have said their piece; a bucket asserts nothing to corroborate; and a
  # claim already at the level its rows earn has nothing to write.
  defp candidate?(theory) do
    claim?(theory) and theory["closed"] != true
  end

  defp promote(board, theory, opts) do
    sieve = classify(theory["evidence"], opts)

    if rise?(sieve["tier"], last_tier(theory)) do
      write(board, theory, sieve, opts)
    end
  rescue
    error ->
      Logger.warning("[Sieve] promotion of #{theory["id"]} raised: #{Exception.message(error)}")

      nil
  end

  defp write(board, theory, sieve, opts) do
    case board.promote(theory["id"], promotion_attrs(theory["id"], sieve), opts) do
      {:ok, promotion} ->
        Logger.info(
          "[Sieve] promoted #{theory["id"]} tier=#{sieve["tier"]} hits=#{sieve["hits"]} " <>
            "over #{sieve["window_days"]}d (recurrence, not severity)"
        )

        promotion

      {:error, reason} ->
        # Contested or refuted: the board's bar refuses, and that refusal is the gate
        # working. A human is not interrupted by a question the fleet has not settled.
        Logger.debug(
          "[Sieve] #{theory["id"]} classified #{sieve["tier"]} but not promoted: #{inspect(reason)}"
        )

        nil
    end
  end

  @doc "The highest level this theory already carries, or `nil` when it carries none."
  @spec last_tier(map()) :: String.t() | nil
  def last_tier(theory) when is_map(theory) do
    theory
    |> Map.get("promotions", [])
    |> Enum.map(& &1["tier"])
    |> Enum.max_by(&rank/1, fn -> nil end)
  end

  def last_tier(_theory), do: nil

  defp promotion_attrs(theory_id, sieve) do
    %{
      "id" => "sieve-#{theory_id}-#{sieve["tier"]}",
      "by" => "sieve",
      "scope" => ["fleet"],
      "tier" => sieve["tier"],
      "hits" => sieve["hits"],
      "reason" =>
        "#{sieve["hits"]} corroborating rows inside #{sieve["window_days"]} days: " <>
          "recurrence, not severity"
    }
  end
end
