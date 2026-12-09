defmodule BotArmyIntelligence.Ledger.FrictionPointWriter do
  @moduledoc """
  Consumes friction-point events from NATS and writes them to Postgres.

  Moved here from `BotArmyClaudeBridge.NATS.FrictionPointLogger` (2026-12-09):
  the ledger is this bot's table now, and a table with its writer in another
  repository is a schema that drifts under the reader. The subject names did not
  move — this subscribes to `system.friction_points.log` and
  `system.friction_points.classify`, exactly as the bridge did — so every
  producer (the monorepo's `scripts/friction_point.py`, the opencode plugin)
  keeps publishing where it always has.

  Two producers publish to two subjects, and both land in
  `friction_points_curated`. `model` is captured per entry so we can observe
  whether the acting model changes outcomes.

  ## Two dialects, one row

  `scripts/friction_point.py` speaks the **curated** dialect (`ts`, `date`,
  `friction_class`, `reason`, `who`, ...). The opencode plugin
  (`opencode-settings/plugins/friction-tracker.ts`) speaks the **plugin** dialect
  (`timestamp`, `model`, `pattern`, `description`, `tool`, ...). Until bridge
  0.5.28 this read only the curated keys, so every plugin row was inserted with
  a null `reason` and `who: "healer"` — a valid-looking blank row. That is where
  the 2,653 unclassified friction rows came from (measured 2026-12-08).
  `build_fields/1` reads both dialects and warns when it recognises neither, so
  the next producer mismatch is loud instead of silently blank for five months.

  ## A blank row is `unparsed`, never `confirmed`

  Recognising a payload is not the same as reading it: a producer can name a
  known dialect and still send no reason text. Until 2026-12-09 that row was
  stored `status="confirmed"` with a null reason — indistinguishable from a
  measured friction point, and 4,981 such rows (written 2026-08…12 by the
  pre-fix plugin) padded every count taken from this table. A friction row with
  no reason cannot be placed on either axis of the map, so it is stored
  `status="unparsed"`: kept as evidence that a publisher is mis-shaped, and
  counted separately rather than as friction. An explicit non-`confirmed` status
  from the producer is left alone — `not_wrong` is a decision, not a parse miss.
  """

  use GenServer
  require Logger

  alias BotArmyLibraryRuntime.NATS.Connection

  @table "friction_points_curated"
  @unparsed "unparsed"

  # A payload is from a known dialect when it carries any of these keys. The
  # key itself is the claim; the shape of its value is the producer's business.
  @curated_dialect ~w(ts reason date friction_class who status candidate_id trigger lesson task_id)
  @plugin_dialect ~w(timestamp pattern description tool command repo_name repo_url file)

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(opts) do
    :ok =
      Connection.subscribe([
        "system.friction_points.log",
        "system.friction_points.classify"
      ])

    Logger.info(
      "[FrictionPointWriter] Subscribed to system.friction_points.log, system.friction_points.classify"
    )

    {:ok, %{repo: Keyword.get(opts, :repo, BotArmyIntelligence.Repo)}}
  end

  @impl true
  def handle_info({:msg, msg}, state) do
    case msg.topic do
      "system.friction_points.log" -> handle_log_event(msg.body, state.repo)
      "system.friction_points.classify" -> handle_classify_event(msg.body, state.repo)
      _ -> :ok
    end

    {:noreply, state}
  end

  defp handle_log_event(payload, repo) do
    case Jason.decode(payload) do
      {:ok, decoded} when is_map(decoded) ->
        insert_curated(decoded, repo)

      {:ok, _} ->
        Logger.warning("[FrictionPointWriter] Non-map payload, skipping")

      {:error, reason} ->
        Logger.warning("[FrictionPointWriter] Failed to decode JSON payload: #{inspect(reason)}")
    end
  end

  defp handle_classify_event(payload, repo) do
    case Jason.decode(payload) do
      {:ok, decoded} when is_map(decoded) ->
        insert_curated(decoded, repo)

      {:ok, _} ->
        Logger.warning("[FrictionPointWriter] Non-map payload on classify, skipping")

      {:error, reason} ->
        Logger.warning(
          "[FrictionPointWriter] Failed to decode JSON payload on classify: #{inspect(reason)}"
        )
    end
  end

  @doc false
  def build_fields(data) do
    ts = get_string(data, "ts") || get_string(data, "timestamp") || default_iso()

    reason =
      get_string(data, "reason") || get_string(data, "description") ||
        get_string(data, "pattern")

    status = get_string(data, "status") || "confirmed"

    fields = [
      ts: ts,
      # LedgerSeries counts `date IS NOT NULL`, so a plugin row without a date is
      # missing from the weekly graph even when its ts is correct.
      date: get_string(data, "date") || date_part(ts),
      friction_class: get_string(data, "friction_class"),
      reason: reason,
      # "healer" was a person's name standing in for "nobody said". An
      # unattributed row should say so, not credit a human who was not there.
      who: get_string(data, "who") || "unattributed",
      model: get_string(data, "model"),
      task_id: get_string(data, "task_id"),
      status: status_for(reason, status),
      candidate_id: get_string(data, "candidate_id"),
      trigger: get_string(data, "trigger"),
      lesson: get_string(data, "lesson"),
      inserted_at: DateTime.utc_now()
    ]

    warn_if_unreadable(data, fields)
    fields
  end

  # A reason-less row is evidence that a publisher is mis-shaped, not a friction
  # point. Keep it, mark it, count it apart. The producer's own verdict wins when
  # it is not `confirmed` — a dismissal is not a parse failure.
  defp status_for(reason, status) do
    if blank?(reason) and status == "confirmed", do: @unparsed, else: status
  end

  defp blank?(nil), do: true
  defp blank?(value) when is_binary(value), do: String.trim(value) == ""

  defp insert_curated(data, repo) do
    # Repo.insert_all RAISES on connection errors — an unrescued DB blip would
    # crash this GenServer and drop the in-flight NATS message (the pattern that
    # ate the right-turn backfill on 2026-09-04). Log-and-continue.
    try do
      {count, _} = repo.insert_all(@table, [build_fields(data)])

      if count == 0 do
        Logger.warning("[FrictionPointWriter] Insert returned 0 rows")
      end

      :ok
    rescue
      e ->
        Logger.error("[FrictionPointWriter] Postgres write failed: #{Exception.message(e)}")
    catch
      kind, reason ->
        Logger.error("[FrictionPointWriter] Postgres write failed (#{kind}): #{inspect(reason)}")
    end
  end

  defp warn_if_unreadable(data, fields) do
    if fields[:status] == @unparsed do
      verdict =
        if known_dialect?(data) do
          "a known dialect with no reason/description/pattern"
        else
          "neither dialect — no #{Enum.join(@curated_dialect, "/")} and no " <>
            "#{Enum.join(@plugin_dialect, "/")}"
        end

      Logger.warning(
        "[FrictionPointWriter] payload is #{verdict}; stored status=unparsed " <>
          "(counted apart, not as friction). keys=#{inspect(data |> Map.keys() |> Enum.sort())}"
      )
    end

    :ok
  end

  @doc false
  def known_dialect?(data) when is_map(data) do
    Enum.any?(@curated_dialect ++ @plugin_dialect, &Map.has_key?(data, &1))
  end

  def known_dialect?(_), do: false

  defp date_part(value) when is_binary(value) do
    case value |> String.slice(0, 10) |> Date.from_iso8601() do
      {:ok, date} -> Date.to_iso8601(date)
      _ -> nil
    end
  end

  defp date_part(_), do: nil

  defp get_string(map, key) do
    case Map.get(map, key) do
      nil -> nil
      # Curated tables use varchar(255) — overlong text raises 22001 and
      # drops the row (2026-09-07 sync probe). Cap defensively.
      v when is_binary(v) -> cap(v)
      v when is_atom(v) -> v |> Atom.to_string() |> cap()
      v -> v |> Jason.encode!() |> cap()
    end
  end

  defp cap(s), do: String.slice(s, 0, 255)

  defp default_iso do
    DateTime.utc_now() |> DateTime.to_iso8601()
  end
end
