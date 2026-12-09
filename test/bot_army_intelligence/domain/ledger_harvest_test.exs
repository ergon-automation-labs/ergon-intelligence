defmodule BotArmyIntelligence.Domain.LedgerHarvestTest do
  use ExUnit.Case, async: true

  @moduletag :core

  alias BotArmyIntelligence.Domain.LedgerHarvest

  @today ~D[2026-11-17]

  defmodule FakeRepo do
    @wrong [
      [
        1,
        "2026-11-16T10:00:00Z",
        "2026-11-16",
        "contract_bypass",
        "skipped the make target",
        "healer",
        "deepseek",
        "task-1",
        "confirmed",
        "use make push"
      ],
      [
        2,
        "2026-11-15T10:00:00Z",
        "2026-11-15",
        "contract_bypass",
        "raw ssh again",
        "healer",
        "deepseek",
        "task-2",
        "confirmed",
        "use make push"
      ],
      [
        3,
        "2026-11-14T10:00:00Z",
        "2026-11-14",
        "stale_evidence",
        "read old log",
        "sre",
        "claude",
        "task-3",
        "confirmed",
        nil
      ],
      [
        4,
        "2026-09-01T10:00:00Z",
        "2026-09-01",
        "contract_bypass",
        "outside window",
        "healer",
        "deepseek",
        nil,
        "confirmed",
        "use make push"
      ],
      [
        5,
        "not-a-date",
        nil,
        "unclassified_reason",
        "undated row",
        "healer",
        "claude",
        nil,
        "confirmed",
        "date every row"
      ]
    ]

    @friction [
      [
        1,
        "2026-11-16T10:00:00Z",
        "2026-11-16",
        nil,
        "command timed out",
        "healer",
        "claude",
        nil,
        "confirmed",
        nil
      ],
      [
        2,
        "2026-11-15T10:00:00Z",
        "2026-11-15",
        "fragile_tooling",
        "salt timed out",
        "sre",
        "claude",
        nil,
        "confirmed",
        nil
      ]
    ]

    @right [
      [
        1,
        "2026-11-16T10:00:00Z",
        "2026-11-16",
        "Together",
        "the watch detector shipped",
        "claude",
        nil,
        "manual"
      ],
      [
        2,
        "2026-11-15T10:00:00Z",
        "2026-11-15",
        "abby",
        "a clean deploy",
        "deepseek",
        nil,
        "manual"
      ]
    ]

    def query(sql) do
      cond do
        String.contains?(sql, "wrong_turns_curated") -> {:ok, %{rows: @wrong}}
        String.contains?(sql, "friction_points_curated") -> {:ok, %{rows: @friction}}
        String.contains?(sql, "right_turns_curated") -> {:ok, %{rows: @right}}
        true -> {:error, :unknown_table}
      end
    end
  end

  defmodule UnparsedRepo do
    # The shape the pre-fix plugin wrote: a ts, no reason, status="unparsed" once
    # the 2026-12-09 tombstone ran. It must be visible and must not be friction.
    @friction [
      [
        1,
        "2026-11-16T10:00:00Z",
        "2026-11-16",
        nil,
        nil,
        "unattributed",
        "unknown",
        nil,
        "unparsed",
        nil
      ]
    ]

    def query(sql) do
      cond do
        String.contains?(sql, "wrong_turns_curated") -> {:ok, %{rows: []}}
        String.contains?(sql, "friction_points_curated") -> {:ok, %{rows: @friction}}
        String.contains?(sql, "right_turns_curated") -> {:ok, %{rows: []}}
        true -> {:error, :unknown_table}
      end
    end
  end

  defmodule MonthBoundaryRepo do
    # Date structs compare by term order, not the calendar: 2026-11-02 sorts
    # before 2026-10-30. A live harvest reported that reversal.
    @wrong [
      [
        1,
        "2026-11-02T10:00:00Z",
        "2026-11-02",
        "contract_bypass",
        "later",
        "healer",
        "deepseek",
        nil,
        "confirmed",
        "use make push"
      ],
      [
        2,
        "2026-10-30T10:00:00Z",
        "2026-10-30",
        "contract_bypass",
        "earlier",
        "healer",
        "deepseek",
        nil,
        "confirmed",
        "use make push"
      ]
    ]

    def query(sql) do
      cond do
        String.contains?(sql, "wrong_turns_curated") -> {:ok, %{rows: @wrong}}
        String.contains?(sql, "friction_points_curated") -> {:ok, %{rows: []}}
        String.contains?(sql, "right_turns_curated") -> {:ok, %{rows: []}}
        true -> {:error, :unknown_table}
      end
    end
  end

  defmodule BrokenRepo do
    def query(_sql), do: {:error, :connection_refused}
  end

  describe "payload/1" do
    test "reads a 30-day window and keeps undated rows out of the counts" do
      assert {:ok, report} = LedgerHarvest.payload(today: @today, repo: FakeRepo)

      assert report["window"] == %{"start" => "2026-10-19", "end" => "2026-11-17"}
      assert report["window_days"] == 30
      assert report["totals"] == %{"wrong_turns" => 3, "right_turns" => 2, "friction" => 2}

      assert report["coverage"]["wrong_turns"]["rows_scanned"] == 5
      assert report["coverage"]["wrong_turns"]["rows_in_window"] == 3
      assert report["coverage"]["wrong_turns"]["undated"] == 1
      assert report["coverage"]["wrong_turns"]["earliest"] == "2026-11-14"
      assert report["coverage"]["wrong_turns"]["latest"] == "2026-11-16"
    end

    test "groups failure modes over the whole window, not just the recent preview" do
      assert {:ok, report} = LedgerHarvest.payload(today: @today, repo: FakeRepo)

      [mode | _] = report["common_failure_modes"]
      assert mode["source"] == "wrong_turns"
      assert mode["class"] == "contract_bypass"
      assert mode["count"] == 2
      assert mode["last_seen"] == "2026-11-16"
      assert mode["recurring_lesson"] == "use make push"
    end

    test "returns only lessons that actually repeat" do
      assert {:ok, report} = LedgerHarvest.payload(today: @today, repo: FakeRepo)

      lessons = report["wrong_turns"]["recurring_lessons"]
      assert [%{"lesson" => "use make push", "count" => 2}] = lessons

      assert report["wrong_turns"]["by_class"] == [
               %{"value" => "contract_bypass", "count" => 2, "last_seen" => "2026-11-16"},
               %{"value" => "stale_evidence", "count" => 1, "last_seen" => "2026-11-14"}
             ]
    end

    test "names every data-quality gap it can see" do
      assert {:ok, report} = LedgerHarvest.payload(today: @today, repo: FakeRepo)

      assert report["signals"]["wrong_turns_without_lesson"] == 1
      assert report["signals"]["unclassified_friction"] == 1
      assert report["signals"]["unparsed_friction"] == 0
      assert report["signals"]["undated_rows"] == 1

      assert Enum.any?(report["attention"], &String.contains?(&1, "no class"))
      assert Enum.any?(report["attention"], &String.contains?(&1, "no usable date"))
    end

    test "an unparsed row is scanned but never counted as friction" do
      assert {:ok, report} = LedgerHarvest.payload(today: @today, repo: UnparsedRepo)

      # It is in the table and inside the window — the harvest saw it (coverage),
      # and did not let it move the rate.
      assert report["coverage"]["friction"]["rows_scanned"] == 1
      assert report["totals"]["friction"] == 0
      assert report["signals"]["friction_per_day"] == 0.0
      assert report["signals"]["unparsed_friction"] == 1

      assert Enum.any?(report["attention"], &String.contains?(&1, "marked unparsed"))
    end

    test "coverage orders dates chronologically, not by struct term order" do
      assert {:ok, report} = LedgerHarvest.payload(today: @today, repo: MonthBoundaryRepo)

      assert report["coverage"]["wrong_turns"]["earliest"] == "2026-10-30"
      assert report["coverage"]["wrong_turns"]["latest"] == "2026-11-02"
    end

    test "refuses the harvest when any ledger cannot be read" do
      assert {:error, {:read_failed, "wrong_turns_curated", :connection_refused}} =
               LedgerHarvest.payload(today: @today, repo: BrokenRepo)
    end

    test "an empty window is a fact, not an invented calm" do
      report =
        LedgerHarvest.build(
          %{
            "wrong_turns" => %{"rows" => [], "scanned" => 0, "truncated" => false},
            "friction" => %{"rows" => [], "scanned" => 0, "truncated" => false},
            "right_turns" => %{"rows" => [], "scanned" => 0, "truncated" => false}
          },
          %{today: @today, days: 30, start: ~D[2026-10-19]}
        )

      assert report["headline"] ==
               "No wrong turns or friction points were logged in 2026-10-19..2026-11-17."

      assert report["common_failure_modes"] == []
    end
  end

  describe "build/2" do
    test "accepts raw rows and derives their dates from the timestamp" do
      raw = %{
        "wrong_turns" => %{
          "rows" => [
            %{
              "id" => "w1",
              "ts" => "2026-11-16T10:00:00Z",
              "date" => nil,
              "error_class" => "contract_bypass",
              "reason" => "skipped make",
              "lesson" => "use make push"
            }
          ],
          "scanned" => 1,
          "truncated" => false
        },
        "friction" => %{"rows" => [], "scanned" => 0, "truncated" => false},
        "right_turns" => %{"rows" => [], "scanned" => 0, "truncated" => false}
      }

      report = LedgerHarvest.build(raw, %{today: @today, days: 30, start: ~D[2026-10-19]})

      assert report["totals"]["wrong_turns"] == 1
      assert hd(report["wrong_turns"]["recent"])["date"] == "2026-11-16"
    end
  end
end
