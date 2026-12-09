defmodule BotArmyIntelligence.Surprise do
  @moduledoc """
  Wakes the Analyst when evidence *surprises* a theory, instead of waiting for the
  six-hour timer.

  `Analyst.Loop` has one clock: `init/1` arms `:analyze` six hours out and every
  pass re-arms it. So a theory that gains a refuting row at 15:22 waits until
  21:22 — and if each pass keeps skipping, the row waits forever. This module
  supplies the missing wake: when evidence lands, ask the same cheap gate a
  *different* question — "does this row contradict the theory?" — and when the
  answer clears a higher bar, synthesize an insight for that one theory.

  The first version of this module blamed only the clock. The live gate had a
  second, quieter problem: the wake's question was phrased so that it scored
  everything low, which made the bar unreachable. Both causes are documented
  below, because fixing the clock alone left the board just as quiet.

  ## Deliberately unlike the writer gate

  * **Fail-closed on wake.** `Analyst.gate/2` treats `:gate_unavailable` as `:go`
    because a silent lane is worse than an extra paragraph. Here the opposite
    holds: a wake is a cost, and an unreachable gate is no evidence of surprise.
    Nothing wakes; the reason is logged at `:warning`.
  * **A higher bar.** 0.5 means "worth a paragraph"; 0.7 means "this changes what
    we think". A wrong wake spends a writer call and publishes an insight nobody
    asked for.
  * **Debounced per theory.** A burst of 200 RSS rows must not become 200 wakes.
    The first row that clears the bar buys that theory an hour of quiet.
  * **A cast, never a call.** `evidence.post` is a write door and must not wait on
    an LLM round trip; the caller's reply is about the row, not the wake.

  The pass that a wake runs is `Analyst.synthesize_insight/2` — one theory, its own
  gate, its own writer. It is the same code the six-hour pass runs, so a wake
  cannot produce anything a scheduled pass could not.

  ## The question is a comparison, not a sentence to be believed

  Two `noul` phrasings were tried and measured against the live gate: prose ("the new
  evidence contradicts, overturns, or forces a change … context that merely
  illustrates does not count") scored a blatant contradiction at 0.227, and a
  declarative sentence ("This evidence contradicts the theory's statement as
  written.") lifted that same state to 0.94. The second looked like the fix, and
  0.4.343/0.4.344 shipped it.

  It was not a fix, it was a scale that moved: the same verbatim-duplicate state
  scored 0.63, then 0.93, then 0.42 in three batches minutes apart. A bar on a
  drifting scale is a coin flip with a decimal point, and here a coin flip is
  silence (a wake fails closed) or a wasted writer call.

  `Gate` now asks a `choice` — "does this evidence say what the theory already
  says, or does it change what the theory says?" — and thresholds `p(changes)`.
  The corpus in `Gate`'s moduledoc measures 0.97–0.98 for a contradiction or a real
  refutation, 0.02–0.03 for a duplicate, and 0.19 for an illustration, identical
  across batches. The 0.7 bar sits in that gap on purpose: a wake is a cost.
  """

  use GenServer
  require Logger

  alias BotArmyIntelligence.{Analyst, Gate}
  alias BotArmyIntelligence.Blackboard
  alias BotArmyLibraryRuntime.NATS.Connection

  # The write door that used to cast into this process now answers in the bot that owns
  # the board, so it publishes here instead. A subject, not a shared module: the wake's
  # question is the bridge's (it needs the Analyst and the gate), the row is the board's.
  @wake_subject "bridge.nexus.intelligence.surprise.consider"

  # Higher than the writer gate's 0.5: a wake is a cost, not a rescue.
  @default_threshold 0.7
  @default_debounce_ms :timer.hours(1)
  @max_summary_chars 400

  @doc """
  Start the wake decider. One per node: the debounce map is the state that
  matters, and two of them would each believe a theory was quiet.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Consider a new evidence row for a theory. Returns `:ok` immediately.
  Options (all optional, and all exist for tests first):
  `:pair` / `:request` (the gate, as `Gate.worth_writing?/2`), `:threshold`,
  `:debounce_ms`, `:now` (milliseconds, for the debounce clock), `:theory` (skip
  the blackboard read), and `:wake` (`(theory) -> any`, replacing the synthesis).
  """
  @spec consider(String.t(), keyword()) :: :ok
  def consider(theory_id, opts \\ []) when is_binary(theory_id) do
    GenServer.cast(__MODULE__, {:consider, theory_id, now_ms(opts), opts})
  end

  @doc """
  The decision for one decorated theory, without the debounce.

  `{:wake, probability}` clears the surprise bar; `{:quiet, probability}` did not;
  `{:quiet, :no_new_evidence}` has nothing to read; `{:gate_unavailable, reason}`
  could not ask, and a wake without an answer is not a wake.
  """
  @spec judge(map(), keyword()) ::
          {:wake, float()}
          | {:quiet, float()}
          | {:quiet, :no_new_evidence}
          | {:gate_unavailable, term()}
  def judge(theory, opts \\ []) when is_map(theory) do
    case newest_row(theory) do
      nil ->
        {:quiet, :no_new_evidence}

      row ->
        # The question is `Gate`'s: one `choice` over "already says it" vs "changes
        # it". The 0.7 bar is higher than the writer's 0.5 because a wake is a cost:
        # measured on the live corpus, a real refutation scores 0.97 and an
        # illustration 0.19, so the bar sits in the gap, not on a slope.
        case Gate.worth_writing?(
               gate_state(theory, row),
               Keyword.take(opts, [:pair, :request, :timeout_ms])
             ) do
          {:go, probability} ->
            if probability >= threshold(opts),
              do: {:wake, probability},
              else: {:quiet, probability}

          {:skip, probability} ->
            {:quiet, probability}

          {:gate_unavailable, reason} ->
            {:gate_unavailable, reason}
        end
    end
  end

  @doc "What the gate reads: the claim, then the row that just arrived."
  @spec gate_state(map(), map()) :: String.t()
  def gate_state(theory, row) do
    summary = row["summary"] |> to_string() |> String.slice(0, @max_summary_chars)
    "Theory: #{theory["statement"]}\nNew evidence: [#{row["stance"]}] #{summary}"
  end

  @doc "The question this gate is asked — `Gate`'s single phrasing, for every caller."
  @spec instructions() :: String.t()
  def instructions, do: Gate.instructions()

  @impl true
  def init(opts) do
    unless Keyword.get(opts, :subscribe, true) == false do
      Connection.subscribe_to_status()
      # Durable: the declaration lives in the runtime's Registry, so the wake keeps
      # arriving after the link is replaced.
      Connection.subscribe([@wake_subject])
      Logger.info("[Surprise] Subscribed to #{@wake_subject}")
    end

    {:ok, %{last_wake: %{}, debounce_ms: Keyword.get(opts, :debounce_ms, @default_debounce_ms)}}
  end

  @impl true
  def handle_info({:msg, %{topic: @wake_subject, body: body}}, state) do
    with {:ok, params} <- Jason.decode(body),
         theory_id when is_binary(theory_id) and theory_id != "" <- params["theory_id"] do
      handle_cast({:consider, theory_id, now_ms([]), []}, state)
    else
      _ -> {:noreply, state}
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  @impl true
  def handle_cast({:consider, theory_id, now, opts}, state) do
    debounce = Keyword.get(opts, :debounce_ms, state.debounce_ms)

    case Map.get(state.last_wake, theory_id) do
      last when is_integer(last) and now - last < debounce ->
        Logger.debug("[Surprise] #{theory_id} woke #{div(now - last, 1000)}s ago; staying quiet")

        {:noreply, state}

      _ ->
        decide(theory_id, opts, now, state)
    end
  end

  defp decide(theory_id, opts, now, state) do
    with {:ok, theory} <- fetch_theory(theory_id, opts) do
      case judge(theory, opts) do
        {:wake, probability} ->
          Logger.info(
            "[Surprise] #{theory_id} woke the Analyst: p(changes)=#{Float.round(probability, 2)} " <>
              "over the #{threshold(opts)} bar"
          )

          wake(theory, opts)
          {:noreply, put_in(state.last_wake[theory_id], now)}

        {:quiet, :no_new_evidence} ->
          Logger.debug("[Surprise] #{theory_id} has no evidence to judge; quiet")
          {:noreply, state}

        {:quiet, probability} ->
          Logger.debug(
            "[Surprise] #{theory_id} is not surprised: p(changes)=#{Float.round(probability, 2)}"
          )

          {:noreply, state}

        {:gate_unavailable, reason} ->
          Logger.warning(
            "[Surprise] gate unavailable (#{inspect(reason)}); not waking #{theory_id}. " <>
              "An unreachable gate is not evidence of surprise — the timer still runs."
          )

          {:noreply, state}
      end
    else
      {:error, reason} ->
        Logger.debug("[Surprise] cannot read #{theory_id}: #{inspect(reason)}")
        {:noreply, state}
    end
  end

  defp fetch_theory(theory_id, opts) do
    case Keyword.fetch(opts, :theory) do
      {:ok, %{} = theory} -> {:ok, theory}
      {:ok, other} -> {:error, {:invalid_theory_option, other}}
      :error -> Blackboard.get_theory(theory_id)
    end
  end

  defp wake(theory, opts) do
    case Keyword.get(opts, :wake, &default_wake/1) do
      fun when is_function(fun, 1) -> fun.(theory)
      other -> Logger.error("[Surprise] invalid wake callback: #{inspect(other)}")
    end
  end

  # Off the caller's process: the writer takes seconds, and the evidence post
  # that woke us has already been answered.
  defp default_wake(theory) do
    Task.start(fn ->
      try do
        Analyst.synthesize_insight(theory)
      rescue
        e ->
          Logger.error(
            "[Surprise] wake for #{theory["id"]} raised: #{Exception.message(e)} — " <>
              "the six-hour pass is unaffected"
          )
      end
    end)
  end

  defp newest_row(theory) do
    case theory["evidence"] do
      [_ | _] = rows -> List.last(rows)
      _ -> nil
    end
  end

  defp threshold(opts) do
    case Keyword.get(opts, :threshold, @default_threshold) do
      value when is_number(value) -> value * 1.0
      _ -> @default_threshold
    end
  end

  defp now_ms(opts) do
    case Keyword.get(opts, :now) do
      value when is_integer(value) -> value
      _ -> System.monotonic_time(:millisecond)
    end
  end
end
