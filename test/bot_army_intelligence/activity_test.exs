defmodule BotArmyIntelligence.ActivityTest.Repo do
  @moduledoc """
  A repo that answers from the process dictionary, so these tests stay `async: true`.

  The queries this module runs are the contract (`ON CONFLICT` keeps `first_at`, the window
  is `last_at >= $1`), so a test asserts on the SQL it sent as well as on the answer it got
  back. A fake that only counts calls would let the rollup stop being a rollup.
  """

  def query(sql, params) do
    calls = Process.get(:activity_calls, [])
    Process.put(:activity_calls, [{sql, params} | calls])

    case Process.get(:activity_responses, []) do
      [next | rest] ->
        Process.put(:activity_responses, rest)
        next

      [] ->
        {:ok, %{columns: [], rows: []}}
    end
  end

  def calls, do: Enum.reverse(Process.get(:activity_calls, []))

  def respond(responses), do: Process.put(:activity_responses, responses)
end

defmodule BotArmyIntelligence.ActivityTest do
  use ExUnit.Case, async: true

  @moduletag :core

  alias BotArmyIntelligence.Activity
  alias BotArmyIntelligence.ActivityTest.Repo

  @at "2026-12-15T04:10:00Z"

  defp event(overrides \\ %{}) do
    Map.merge(
      %{
        "bot_name" => "chore",
        "category" => "task",
        "metric_name" => "chore_completed",
        "value" => 1,
        "recorded_at" => @at
      },
      overrides
    )
  end

  test "one event writes one row for its bot, category, metric and day" do
    Repo.respond([{:ok, %{columns: ["id"], rows: [["row-1"]]}}])

    assert {:ok, ~D[2026-12-15]} = Activity.record(event(), repo: Repo)

    assert [{sql, params}] = Repo.calls()
    assert sql =~ "INSERT INTO outcome_activity"
    assert sql =~ "ON CONFLICT (bot_name, category, metric_name, day)"
    assert Enum.slice(params, 0, 4) == ["chore", "task", "chore_completed", ~D[2026-12-15]]
    # A success is not a failure: the failure column is the one that separates "acted" from
    # "acted and everything it did failed".
    assert Enum.at(params, 4) == 0
  end

  test "a zero or false value is a failed outcome, anything else is not" do
    for {value, expected} <- [{0, 1}, {false, 1}, {1, 0}, {0.5, 0}, {nil, 0}] do
      Repo.respond([{:ok, %{columns: [], rows: []}}])
      {:ok, _} = Activity.record(event(%{"value" => value}), repo: Repo)
      {_sql, params} = List.last(Repo.calls())
      assert Enum.at(params, 4) == expected, "value #{inspect(value)} counted wrong"
    end
  end

  test "a refused request is not a failure of the bot's own work" do
    # The fleet spells both with `value: 0`, so only the name can separate them. This is
    # the bug that made the fleet read as broken on its best day: 22 callers sent no
    # `workout_type`, every one was refused, and the census called it 22 failures.
    for metric <- ["workout_log_invalid", "chore_create_invalid", "terrain.review.rejected"] do
      Repo.respond([{:ok, %{columns: [], rows: []}}])
      {:ok, _} = Activity.record(event(%{"metric_name" => metric, "value" => 0}), repo: Repo)
      {_sql, params} = List.last(Repo.calls())
      assert Enum.at(params, 4) == 0, "#{metric} was counted as a failure"
      assert Enum.at(params, 5) == 1, "#{metric} was not counted as a refusal"
    end

    # The bot's own failures stay failures.
    for metric <- ["workout_log_failed", "session_end_failed", "chore_create_error"] do
      Repo.respond([{:ok, %{columns: [], rows: []}}])
      {:ok, _} = Activity.record(event(%{"metric_name" => metric, "value" => 0}), repo: Repo)
      {_sql, params} = List.last(Repo.calls())
      assert Enum.at(params, 4) == 1, "#{metric} was not counted as a failure"
      assert Enum.at(params, 5) == 0
    end
  end

  test "the refusal rule is one function, and it reads the name" do
    assert Activity.refusal?("workout_log_invalid")
    assert Activity.refusal?("chore_create_invalid")
    assert Activity.refusal?("terrain.review.rejected")
    assert Activity.refusal?("bridge.thing.denied")
    refute Activity.refusal?("workout_log_failed")
    refute Activity.refusal?("session_start_failed")
    refute Activity.refusal?("chore_created")
    refute Activity.refusal?(nil)
  end

  test "a re-emit counts on the same row and never restamps first_at" do
    Repo.respond([{:ok, %{columns: [], rows: []}}])
    {:ok, _} = Activity.record(event(), repo: Repo)

    [{sql, _params}] = Repo.calls()

    # The update half of the upsert. `events + 1` is the count; `first_at` must appear only
    # in the insert, because a counter that rewrites its own beginning cannot be read as a
    # window (the same rule the blackboard learned about `created_at`).
    update = sql |> String.split("DO UPDATE SET") |> List.last()

    assert update =~ "events = outcome_activity.events + 1"
    assert update =~ "failures = outcome_activity.failures + EXCLUDED.failures"
    assert update =~ "last_at = GREATEST"
    refute update =~ "first_at"
  end

  test "an event naming no bot is unattributable and writes nothing" do
    Repo.respond([])

    assert {:error, :unattributable} =
             Activity.record(event(%{"bot_name" => nil}), repo: Repo)

    assert {:error, :unattributable} =
             Activity.record(event(%{"metric_name" => ""}), repo: Repo)

    assert {:error, :unattributable} = Activity.record("not a map", repo: Repo)
    assert Repo.calls() == []
  end

  test "an event without a usable timestamp is recorded when it arrived" do
    Repo.respond([{:ok, %{columns: [], rows: []}}])

    assert {:ok, day} = Activity.record(event(%{"recorded_at" => "not a time"}), repo: Repo)
    assert day == Date.utc_today()

    [{_sql, params}] = Repo.calls()
    assert Enum.at(params, 3) == Date.utc_today()
  end

  test "the window answers what happened, and known answers whether it ever did" do
    Repo.respond([
      {:ok,
       %{
         columns: ["bot_name", "events", "failures", "refusals", "categories", "last_at"],
         rows: [
           ["chore", 9, 2, 0, 2, ~N[2026-12-15 03:00:00]],
           ["fitness", 4, 0, 3, 1, ~N[2026-12-14 18:00:00]]
         ]
       }},
      {:ok,
       %{
         columns: ["bot_name", "events", "refusals", "first_at", "last_at"],
         rows: [
           ["chore", 40, 0, ~N[2026-11-20 10:00:00], ~N[2026-12-15 03:00:00]],
           # Recorded once, six weeks ago, and never again: in `known` and not in the
           # window is the sentence "it used to work".
           ["advocacy", 3, 2, ~N[2026-11-01 10:00:00], ~N[2026-11-01 11:00:00]]
         ]
       }}
    ])

    assert {:ok, report} = Activity.summary(hours: 168, repo: Repo)

    assert report["window_hours"] == 168
    assert report["totals"] == %{"events" => 13, "failures" => 2, "refusals" => 3, "bots" => 2}
    assert Enum.map(report["bots"], & &1["name"]) == ["chore", "fitness"]
    assert hd(report["bots"])["failures"] == 2
    # A refusal is not a failure: `fitness` was asked four times and refused three, which
    # is a fact about the callers and not about fitness's day.
    assert Enum.at(report["bots"], 1)["refusals"] == 3
    assert Enum.at(report["bots"], 1)["failures"] == 0
    assert Enum.at(report["known"], 1)["refusals"] == 2
    assert hd(report["bots"])["last_at"] == "2026-12-15T03:00:00Z"
    assert Enum.map(report["known"], & &1["name"]) == ["chore", "advocacy"]
    # When the record begins. `nil` here is a fact about the listener (it has never stored
    # an outcome), not about the fleet, which is why the census clamps its window to it.
    assert report["recorder_since"] == "2026-11-01T10:00:00Z"

    [{window_sql, [since]} | _] = Repo.calls()
    assert window_sql =~ "WHERE last_at >= $1"

    # The boundary is read once, inside the call. Comparing the parameter against a *second*
    # reading of the wall clock fails whenever the two land either side of a second
    # boundary — one run in sixty, and `make push` aborts on a failing test, so a flake here
    # is a release that stops for no reason (2026-12-19). Compare the query to the boundary
    # the call itself reports, and allow the second that truncation can put between them.
    assert {:ok, since_reported, _offset} = DateTime.from_iso8601(report["since"])
    assert DateTime.compare(since, since_reported) == :eq
    assert DateTime.diff(DateTime.utc_now(), since_reported, :second) in (168 * 3600)..(168 * 3600 + 1)
  end

  test "a read failure is named, not reported as a fleet that did nothing" do
    Repo.respond([{:error, :econnrefused}])

    assert {:error, :econnrefused} = Activity.summary(repo: Repo)
  end

  test "the window defaults to a week and cannot be widened past ninety days" do
    assert Activity.window_hours(nil) == 168
    assert Activity.window_hours(2) == 2
    assert Activity.window_hours(10_000) == 24 * 90
    assert Activity.window_hours(0) == 168
    assert Activity.window_hours(-5) == 168
    assert Activity.window_hours("week") == 168
  end
end

defmodule ActivityRecorderPayloadTest do
  use ExUnit.Case, async: true

  alias BotArmyIntelligence.ActivityRecorder

  @topic "outcomes.synapse.decision"

  # `Outcomes.emit/5` — the publisher nine bots use — puts this on the wire. The schema
  # decoder demanded an envelope it does not have, so every outcome event in the fleet was
  # logged as `Undecodable` and the rollup stayed empty while the recorder reported
  # `subscribed: true`. The payload shape below is copied from the wire, not invented.
  defp flat_payload do
    Jason.encode!(%{
      "metric_name" => "rule_skipped_cooldown",
      "value" => 1,
      "bot_name" => "synapse",
      "source" => "synapse",
      "category" => "decision",
      "trend_pct" => 0,
      "metadata" => %{"rule" => "gtd_due"},
      "recorded_at" => "2026-12-15T04:55:00Z"
    })
  end

  test "the flat payload Outcomes.emit/5 publishes is readable" do
    assert {:ok, event} = ActivityRecorder.normalize(@topic, flat_payload())
    assert event["bot_name"] == "synapse"
    assert event["category"] == "decision"
    assert event["metric_name"] == "rule_skipped_cooldown"
  end

  test "an enveloped event is unwrapped, not rejected" do
    body =
      Jason.encode!(%{
        "event_id" => "e1",
        "schema_version" => "1.0",
        "source_node" => "air",
        "payload" => %{
          "bot_name" => "chore",
          "category" => "chores",
          "metric_name" => "chore_completed"
        }
      })

    assert {:ok, event} = ActivityRecorder.normalize("outcomes.chore.chores", body)
    assert event["bot_name"] == "chore"
    assert event["metric_name"] == "chore_completed"
  end

  test "the topic names the bot when the payload forgets to" do
    body = Jason.encode!(%{"metric_name" => "chore_completed"})
    assert {:ok, event} = ActivityRecorder.normalize("outcomes.chore.chores", body)
    assert event["bot_name"] == "chore"
    assert event["category"] == "chores"
  end

  test "a payload that contradicts its topic keeps its own word" do
    body = Jason.encode!(%{"bot_name" => "fitness", "category" => "workouts"})
    assert {:ok, event} = ActivityRecorder.normalize("outcomes.chore.chores", body)
    assert event["bot_name"] == "fitness"
  end

  test "a subject with no outcome prefix borrows nothing" do
    body = Jason.encode!(%{"metric_name" => "x"})
    assert {:ok, event} = ActivityRecorder.normalize("some.other.subject", body)
    refute Map.has_key?(event, "bot_name")
  end

  test "a body that is not JSON is an error, not an event" do
    assert {:error, _reason} = ActivityRecorder.normalize(@topic, "not json")
    assert {:error, _reason} = ActivityRecorder.normalize(@topic, "[1,2]")
    assert {:error, _reason} = ActivityRecorder.normalize(@topic, ~s("a string"))
  end
end

defmodule ActivityRecorderTest do
  use ExUnit.Case, async: true

  alias BotArmyIntelligence.ActivityRecorder

  # The state transitions, not the subscription: `Connection` is a live GenServer and a unit
  # test that reached it would be asking the broker what the recorder's state should be.
  defp fresh, do: %{conn: nil, sub: nil, subscribed_at: nil, reconnects: 0}

  describe "mark_subscribed/3" do
    test "stamps when the record began" do
      state = fresh() |> ActivityRecorder.mark_subscribed(:conn, :sub)

      assert state.sub == :sub
      assert state.conn == :conn
      assert {:ok, _at, 0} = DateTime.from_iso8601(state.subscribed_at)
    end

    test "a reconnect keeps the first stamp" do
      # A restamped `subscribed_at` would claim the listener had only been watching since
      # the last blip, and the scorecard clamps its window to exactly this instant -- a
      # reconnect would then read as "the fleet went quiet at 09:41".
      first = fresh() |> ActivityRecorder.mark_subscribed(:conn, :sub)

      again =
        first
        |> ActivityRecorder.mark_disconnected()
        |> ActivityRecorder.mark_subscribed(:conn, :sub)

      assert again.subscribed_at == first.subscribed_at
      assert again.reconnects == 1
    end
  end

  describe "mark_disconnected/1" do
    test "clears the subscription and counts the gap" do
      state =
        fresh()
        |> ActivityRecorder.mark_subscribed(:conn, :sub)
        |> ActivityRecorder.mark_disconnected()

      assert state.sub == nil
      assert state.conn == nil
      assert state.reconnects == 1
    end
  end

  describe "status/1" do
    test "a recorder that is not running says so rather than reporting silence" do
      dead = spawn(fn -> :ok end)
      ref = Process.monitor(dead)
      assert_receive {:DOWN, ^ref, :process, ^dead, _}

      assert %{"subscribed" => false, "error" => message} = ActivityRecorder.status(dead)
      assert message =~ "not running"
    end
  end
end
