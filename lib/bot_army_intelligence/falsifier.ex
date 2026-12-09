defmodule BotArmyIntelligence.Falsifier do
  @moduledoc """
  The Sovereign Falsifier: a scheduled second opinion on a blackboard claim.

  Where the Analyst summarises a board, the Falsifier asks a light model to
  break one claim against the newest rows it could be broken by (for an insight,
  the parent board's rows) and posts the verdict back as evidence. Ported from
  `scripts/analyst_pass.py --falsify`. The model is named by class
  (`model_type`), never by model.
  """

  require Logger

  alias BotArmyIntelligence.{Decision}
  alias BotArmyIntelligence.Blackboard
  alias BotArmyLibraryRuntime.Timestamp

  @window 25
  @evidence_chars 300
  @max_reasoning 2_000
  @stances ~w(refute support nothing)
  @source "claude_bridge Falsifier"
  @observer "Sovereign Falsifier"
  @seed_source "seed_script"
  @feed_id ~r/^rss_[a-z0-9_]+_stream$/

  @doc "Rows a claim can be broken by: the parent's for an insight, else the theory's own, newest `n`, oldest first."
  @spec window(map(), map() | nil, pos_integer()) :: [map()]
  def window(theory, parent, n \\ @window) do
    source = parent || theory

    (source["evidence"] || [])
    |> Enum.filter(&is_map/1)
    |> Enum.sort_by(&{&1["observed_at"] || "", &1["created_at"] || ""}, :desc)
    |> Enum.take(n)
    |> Enum.reverse()
  end

  @doc "The falsification prompt, with every evidence row bounded to #{@evidence_chars} chars."
  @spec build_prompt(map(), map() | nil, pos_integer()) :: String.t()
  def build_prompt(theory, parent \\ nil, n \\ @window) do
    source = parent || theory
    total = length(source["evidence"] || [])
    rows = window(theory, parent, n)

    drawn_from =
      if parent do
        "The claim is a reading of the board `#{source["id"]}`, drawn from #{total} findings. " <>
          "The #{length(rows)} newest of them are below, oldest first."
      else
        "Findings attached: #{total} in all; the #{length(rows)} most recent are below, oldest first."
      end

    lines =
      rows
      |> Enum.with_index(1)
      |> Enum.map_join("\n", &row_line/1)

    """
    You are the Sovereign Falsifier. Your job is to try to break one claim on the intelligence blackboard, honestly.

    Claim: #{clip(theory["statement"], 900)}
    Id: #{theory["id"]}
    Lane/category: #{theory["category"] || "uncategorized"}
    #{drawn_from}
    #{if lines == "", do: "(no findings)", else: lines}

    Answer one question: is there a concrete contradiction?

    - "refute" — one of the numbered findings contradicts the claim as stated. Name it by its number
      and say what about it contradicts the claim. A claim too absolute for its evidence ("every",
      "always", "because") is refuted by the row that shows the exception.
    - "support" — one of the numbered findings independently corroborates the claim, and is not one of
      the rows that already counts as support. Name it by its number.
    - "nothing" — the evidence neither contradicts nor independently corroborates it. Thin, vague, or
      repetitive evidence is NOT a refutation: an unproven claim is already unsupported, and saying so
      again adds nothing. A claim whose only finding is a header or a stub is unsupported, not refuted.
      Silence is the expected answer and costs nothing.

    Never invent a finding, a source, a date or a number.

    Answer with one JSON object and nothing else — `verdict` is `refute`, `support` or `nothing`, and
    `row` is the number of the finding you are pointing at (null when the verdict is "nothing"):
    {"verdict": "refute", "row": 6, "reason": "one sentence naming what contradicts it", "confidence": 0.0}
    """
    |> String.trim_trailing()
  end

  defp row_line({ev, index}) do
    meta = if is_map(ev["metadata"]), do: ev["metadata"], else: %{}
    pointer = blank(ev["source_url"]) || blank(meta["url"])

    ["[#{index}]", "[#{ev["stance"] || "?"}]", clip(ev["summary"], @evidence_chars)]
    |> Kernel.++(if pointer, do: ["<#{pointer}>"], else: [])
    |> Kernel.++(if blank(ev["observed_at"]), do: ["at #{ev["observed_at"]}"], else: [])
    |> Enum.join(" ")
  end

  @doc "Parse a model answer (decoded map, or text that may be fenced or wrapped in prose). A refusal is named."
  @spec parse(term(), non_neg_integer() | nil) :: {:ok, map()} | {:error, String.t()}
  def parse(content, row_count \\ nil)

  def parse(content, row_count) when is_binary(content) do
    if String.trim(content) == "" do
      {:error, "empty answer"}
    else
      case Decision.decode_json(content) do
        {:ok, answer} -> parse(answer, row_count)
        {:error, reason} -> {:error, "not JSON (#{inspect(reason)})"}
      end
    end
  end

  def parse(answer, row_count) when is_map(answer) and map_size(answer) > 0 do
    with {:ok, verdict} <- parse_verdict(answer["verdict"]),
         {:ok, reason} <- parse_reason(verdict, answer["reason"]),
         {:ok, row} <- parse_row(verdict, answer["row"], row_count),
         {:ok, confidence} <- parse_confidence(answer["confidence"]) do
      {:ok, %{"verdict" => verdict, "row" => row, "reason" => reason, "confidence" => confidence}}
    end
  end

  def parse(answer, _row_count) when is_map(answer), do: {:error, "empty answer"}
  def parse(_other, _row_count), do: {:error, "answer is not a JSON object"}

  defp parse_verdict(value) when is_binary(value) do
    verdict = value |> String.trim() |> String.downcase()

    if verdict in @stances,
      do: {:ok, verdict},
      else: {:error, "verdict is not one of #{inspect(@stances)}: #{inspect(value)}"}
  end

  defp parse_verdict(value),
    do: {:error, "verdict is not one of #{inspect(@stances)}: #{inspect(value)}"}

  defp parse_reason("nothing", reason) when is_binary(reason),
    do: {:ok, reason |> String.trim() |> String.slice(0, @max_reasoning)}

  defp parse_reason("nothing", _reason), do: {:ok, ""}

  defp parse_reason(verdict, reason) do
    case is_binary(reason) && String.trim(reason) do
      trimmed when is_binary(trimmed) and trimmed != "" ->
        {:ok, String.slice(trimmed, 0, @max_reasoning)}

      _ ->
        {:error, "a #{verdict} with no reason is an opinion, not a finding"}
    end
  end

  defp parse_row("nothing", _row, _count), do: {:ok, nil}

  defp parse_row(verdict, row, _count) when not is_integer(row),
    do: {:error, "a #{verdict} must name the row it is pointing at (row: #{inspect(row)})"}

  defp parse_row(_verdict, row, count) when is_integer(count) and (row < 1 or row > count),
    do: {:error, "row #{row} is not one of the #{count} finding(s) shown"}

  defp parse_row(_verdict, row, _count), do: {:ok, row}

  defp parse_confidence(nil), do: {:ok, nil}

  defp parse_confidence(value) when is_number(value) and value >= 0 and value <= 1,
    do: {:ok, value / 1}

  defp parse_confidence(value) when is_number(value),
    do: {:error, "confidence out of range: #{inspect(value)}"}

  defp parse_confidence(value), do: {:error, "confidence is not a number: #{inspect(value)}"}

  @doc """
  The evidence attrs for a verdict. Keyed on the theory's current evidence count so a re-run over
  unchanged evidence rewrites its own row. A `nothing` verdict becomes a `context` marker.
  """
  @spec evidence_body(map(), map(), map(), map() | nil, [map()], keyword()) :: map()
  def evidence_body(theory, verdict, provenance, parent, rows, opts \\ []) do
    theory_id = to_string(theory["id"])
    count = length(theory["evidence"] || [])
    read = parent || theory
    read_count = length(read["evidence"] || [])
    now = Keyword.get(opts, :now, DateTime.utc_now())
    stance = if verdict["verdict"] == "nothing", do: "context", else: verdict["verdict"]

    summary =
      if verdict["verdict"] == "nothing" do
        "Falsifier found nothing to refute or support in rows 1–#{length(rows)} of #{read["id"]}"
      else
        verdict["reason"]
      end

    %{
      "id" => "falsify-#{theory_id}-#{count}",
      "stance" => stance,
      "summary" => summary,
      "source" => @source,
      "observed_by" => @observer,
      "observed_at" => Timestamp.utc_iso8601(now),
      "metadata" => %{
        "kind" => "falsification",
        "verdict" => verdict["verdict"],
        "model_used" => provenance["model_used"],
        "provider" => provenance["provider"],
        "model_type" => Keyword.get(opts, :model_type),
        "confidence" => verdict["confidence"],
        "evidence_count" => count,
        "read_theory_id" => to_string(read["id"]),
        "cited_evidence_id" => cited_id(rows, verdict["row"]),
        "read_count" => read_count,
        "evidence_window" => min(read_count, @window)
      }
    }
  end

  defp cited_id(rows, row) when is_integer(row) and row >= 1 and row <= length(rows),
    do: Enum.at(rows, row - 1)["id"]

  defp cited_id(_rows, _row), do: nil

  @doc """
  Judge one theory. Posting is off unless `:apply` is true (default from `FALSIFIER_APPLY`); a dry run returns `{:dry_run, body}`.
  Options: `:apply`, `:decision` (module with `query_with_provenance/2`), `:blackboard`
  (module with `get_theory/2` and `post_evidence/3`), `:now`, `:model_type`, `:provider`.

  Returns `{:ok, %{verdict:, evidence:, model_used:}}`, `{:dry_run, body}`, `{:skip, :no_evidence}` or `{:error, reason}`.
  """
  @spec falsify(String.t(), keyword()) ::
          {:ok, map()} | {:dry_run, map()} | {:skip, :no_evidence} | {:error, term()}
  def falsify(theory_id, opts \\ []) do
    board = Keyword.get(opts, :blackboard, Blackboard)

    with {:ok, theory} <- board.get_theory(theory_id, []),
         {:ok, parent} <- read_parent(board, theory) do
      judge(theory, parent, opts)
    end
  end

  defp read_parent(board, theory) do
    case get_in(theory, ["metadata", "parent_theory_id"]) do
      parent_id when is_binary(parent_id) and parent_id != "" ->
        case board.get_theory(parent_id, []) do
          {:ok, parent} -> {:ok, parent}
          {:error, reason} -> {:error, {:parent_unreadable, parent_id, reason}}
        end

      _ ->
        {:ok, nil}
    end
  end

  @doc "Judge an already-read theory (and its parent, for an insight)."
  @spec judge(map(), map() | nil, keyword()) ::
          {:ok, map()} | {:dry_run, map()} | {:skip, :no_evidence} | {:error, term()}
  def judge(theory, parent, opts \\ []) do
    case window(theory, parent) do
      [] -> {:skip, :no_evidence}
      rows -> ask_and_post(theory, parent, rows, opts)
    end
  end

  defp ask_and_post(theory, parent, rows, opts) do
    decision = Keyword.get(opts, :decision, Decision)
    board = Keyword.get(opts, :blackboard, Blackboard)

    model_type =
      Keyword.get_lazy(opts, :model_type, fn -> env("FALSIFIER_MODEL_TYPE", "light") end)

    provider = Keyword.get_lazy(opts, :provider, fn -> env("FALSIFIER_PROVIDER", "ollama") end)
    prompt = build_prompt(theory, parent)

    request =
      [model_type: model_type, provider: provider] ++
        Keyword.take(opts, [:timeout_ms])

    with {:ok, answer, provenance} <- decision.query_with_provenance(prompt, request),
         {:ok, verdict} <- parse_answer(answer, length(rows)) do
      body =
        evidence_body(theory, verdict, provenance, parent, rows,
          now: Keyword.get(opts, :now, DateTime.utc_now()),
          model_type: model_type
        )

      if apply?(opts) do
        post(board, theory, verdict, body, provenance)
      else
        log_dry_run(theory, verdict, provenance, provider)
        {:dry_run, Map.put(body, "judgment", verdict)}
      end
    end
  end

  defp post(board, theory, verdict, body, provenance) do
    case board.post_evidence(to_string(theory["id"]), body, []) do
      {:ok, _evidence} ->
        {:ok,
         %{
           theory_id: to_string(theory["id"]),
           verdict: verdict,
           evidence: body,
           model_used: provenance["model_used"]
         }}

      {:error, reason} ->
        {:error, {:post_failed, reason}}
    end
  end

  defp log_dry_run(theory, verdict, provenance, provider) do
    Logger.info(
      "[Falsifier] DRY RUN theory=#{theory["id"]} verdict=#{verdict["verdict"]} " <>
        "row=#{inspect(verdict["row"])} model_used=#{provenance["model_used"]} " <>
        "provider=#{provenance["provider"] || provider} reason=#{clip(verdict["reason"], 300)}"
    )
  end

  defp apply?(opts) do
    case Keyword.fetch(opts, :apply) do
      {:ok, value} -> value == true
      :error -> apply_env?(System.get_env("FALSIFIER_APPLY"))
    end
  end

  @doc "Only the literal `1` or `true` enables posting."
  @spec apply_env?(String.t() | nil) :: boolean()
  def apply_env?(value), do: value in ["1", "true"]

  defp parse_answer(answer, row_count) do
    case parse(answer, row_count) do
      {:ok, verdict} -> {:ok, verdict}
      {:error, reason} -> {:error, {:no_verdict, reason}}
    end
  end

  @doc """
  The next theory to judge: claims that name their refutation (`falsified_if`), then other
  non-seed theories, then insights, then seeds — newest first within a tier.
  Skips a theory whose newest evidence row is already a falsification, or that has no window.
  """
  @spec next_candidate([map()], lane()) :: {map(), map() | nil} | nil
  def next_candidate(theories, lane \\ :all) when is_list(theories) do
    by_id = Map.new(theories, &{&1["id"], &1})

    theories
    |> Enum.filter(&in_lane?(&1, lane))
    |> Enum.sort_by(&(&1["created_at"] || ""), :desc)
    |> Enum.sort_by(&tier/1)
    |> Enum.find_value(fn theory ->
      parent = by_id[get_in(theory, ["metadata", "parent_theory_id"])]

      if eligible?(theory, parent), do: {theory, parent}
    end)
  end

  @typedoc "`:claims` — theories and observations; `:feed` — RSS streams and the insights drawn from them."
  @type lane :: :all | :claims | :feed

  @doc "True for an RSS stream, or an insight synthesised from one."
  @spec feed?(map()) :: boolean()
  def feed?(theory) do
    feed_id?(theory["id"]) or feed_id?(get_in(theory, ["metadata", "parent_theory_id"]))
  end

  defp feed_id?(id) when is_binary(id), do: Regex.match?(@feed_id, id)
  defp feed_id?(_id), do: false

  defp in_lane?(_theory, :all), do: true
  defp in_lane?(theory, :feed), do: feed?(theory)
  defp in_lane?(theory, :claims), do: not feed?(theory)

  defp tier(theory) do
    cond do
      insight?(theory) -> 2
      seed?(theory) -> 3
      claim?(theory) -> 0
      true -> 1
    end
  end

  defp insight?(theory), do: is_binary(get_in(theory, ["metadata", "parent_theory_id"]))
  defp seed?(theory), do: get_in(theory, ["metadata", "source"]) == @seed_source
  defp claim?(theory), do: blank(get_in(theory, ["metadata", "falsified_if"])) != nil

  defp eligible?(theory, parent) do
    (not insight?(theory) or parent != nil) and window(theory, parent) != [] and
      not judged_since_last_evidence?(theory)
  end

  defp judged_since_last_evidence?(theory) do
    case theory["evidence"] |> List.wrap() |> Enum.filter(&is_map/1) do
      [] ->
        false

      rows ->
        newest = Enum.max_by(rows, &{&1["observed_at"] || "", &1["created_at"] || ""})
        get_in(newest, ["metadata", "kind"]) == "falsification"
    end
  end

  @doc """
  One pass: read the board, pick the next candidate in `:lane` (default `:all`), judge it.
  Options as `falsify/2`, plus `:timeout_ms` for the model's job budget.
  Returns the result of `judge/3`, or `{:skip, :no_candidate}`.
  """
  @spec run_next(keyword()) ::
          {:ok, map()} | {:dry_run, map()} | {:skip, atom()} | {:error, term()}
  def run_next(opts \\ []) do
    board = Keyword.get(opts, :blackboard, Blackboard)

    with {:ok, theories} <- board.list_theories(limit: 100, include_seed: true) do
      case next_candidate(theories, Keyword.get(opts, :lane, :all)) do
        nil -> {:skip, :no_candidate}
        {theory, parent} -> judge(theory, parent, opts)
      end
    end
  end

  defp env(name, default) do
    case System.get_env(name) do
      value when is_binary(value) and value != "" -> value
      _ -> default
    end
  end

  defp blank(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank(_value), do: nil

  defp clip(text, limit) do
    flat = text |> to_string() |> String.split() |> Enum.join(" ")
    if String.length(flat) <= limit, do: flat, else: String.slice(flat, 0, limit - 1) <> "…"
  end
end
