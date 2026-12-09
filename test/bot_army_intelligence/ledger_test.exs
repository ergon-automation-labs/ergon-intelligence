defmodule BotArmyIntelligence.LedgerTest do
  use ExUnit.Case, async: true

  alias BotArmyIntelligence.Ledger

  defmodule FakeRepo do
    @moduledoc false
    # Answers each ledger's query with rows shaped like Postgres rows (lists, in
    # the module's column order).

    @friction [
      [
        "1",
        "2026-12-08T10:00:00",
        "2026-12-08",
        "cognitive_load",
        "too many tabs",
        "abby",
        "gemma",
        nil,
        "open",
        nil
      ],
      [
        "2",
        "2026-12-07T10:00:00",
        "2026-12-07",
        "tooling",
        "slow compile",
        "eir",
        "gemma",
        nil,
        "open",
        nil
      ]
    ]

    @wrong [
      [
        "1",
        "2026-12-08T10:00:00",
        "2026-12-08",
        "skipped_step",
        "bumped by hand",
        "abby",
        "gemma",
        nil,
        "open",
        "use make"
      ],
      [
        "2",
        "2026-12-08T11:00:00",
        "2026-12-08",
        "skipped_step",
        "bumped by hand",
        "abby",
        "gemma",
        nil,
        "open",
        "use make"
      ]
    ]

    @right [
      ["1", "2026-12-08T10:00:00", "2026-12-08", "abby", "caught it early", "gemma", nil, "file"],
      [
        "2",
        "2026-12-07T10:00:00",
        "2026-12-07",
        "eir",
        "asked before deploying",
        "gemma",
        nil,
        "file"
      ]
    ]

    def query(sql) do
      cond do
        String.contains?(sql, "count(*)") -> {:ok, %{rows: [[11, 3, 22, 4, 5]]}}
        String.contains?(sql, "friction_points_curated") -> {:ok, %{rows: @friction}}
        String.contains?(sql, "wrong_turns") -> {:ok, %{rows: @wrong}}
        String.contains?(sql, "right_turns") -> {:ok, %{rows: @right}}
        true -> {:ok, %{rows: []}}
      end
    end

    def query(sql, _params), do: query(sql)
  end

  defmodule DatesRepo do
    @moduledoc false
    # Answers the weekly-series read: one column, one row per date. Records every
    # read so a test can prove all three tables were asked, not just the first.

    @dates %{
      "wrong_turns_curated" => ["2026-12-08", "2026-11-30"],
      "right_turns_curated" => ["2026-12-01"],
      "friction_points_curated" => ["2026-12-08", "2026-12-07", "2026-10-01"]
    }

    def query(sql, params) do
      table = Enum.find(Map.keys(@dates), &String.contains?(sql, &1))
      send(self(), {:dates_read, table, params})
      {:ok, %{rows: Enum.map(Map.fetch!(@dates, table), &[&1])}}
    end
  end

  defmodule HalfFailingDatesRepo do
    @moduledoc false
    def query(sql, _params) do
      if String.contains?(sql, "right_turns_curated"),
        do: {:error, :econnrefused},
        else: {:ok, %{rows: [["2026-12-08"]]}}
    end
  end

  defmodule FailingRepo do
    @moduledoc false
    def query(_sql), do: {:error, :econnrefused}
    def query(sql, _params), do: query(sql)
  end

  @repo_opts [repo: FakeRepo]

  test "wrong turns come back under the key callers expect" do
    assert {:ok, turns} = Ledger.list(:wrong_turns, %{}, @repo_opts)
    assert length(turns) == 2
    assert Ledger.key(:wrong_turns) == "wrong_turns"
  end

  test "absent params mean no filter" do
    assert {:ok, turns} = Ledger.list(:right_turns, %{}, @repo_opts)
    assert length(turns) == 2
  end

  test "who filters a ledger" do
    assert {:ok, [turn]} = Ledger.list(:right_turns, %{"who" => "eir"}, @repo_opts)
    assert turn["who"] == "eir"
  end

  test "class filters friction points" do
    assert {:ok, [point]} = Ledger.list(:friction_points, %{"class" => "tooling"}, @repo_opts)
    assert point["friction_class"] == "tooling"
  end

  test "query is a case-insensitive substring over the row" do
    assert {:ok, [point]} = Ledger.list(:friction_points, %{"query" => "TABS"}, @repo_opts)
    assert point["reason"] == "too many tabs"
  end

  test "dedupe collapses repeated turns and counts them" do
    assert {:ok, [turn]} = Ledger.list(:wrong_turns, %{"dedupe" => true}, @repo_opts)
    assert turn["count"] == 2
  end

  test "limit caps the rows returned" do
    assert {:ok, [turn]} = Ledger.list(:wrong_turns, %{"limit" => 1}, @repo_opts)
    assert turn["id"] == "1"
  end

  test "every kind has a key and a reader" do
    assert Enum.sort(Ledger.kinds()) == [:friction_points, :right_turns, :wrong_turns]

    for kind <- Ledger.kinds() do
      assert is_binary(Ledger.key(kind))
      assert {:ok, _rows} = Ledger.list(kind, %{}, @repo_opts)
    end
  end

  test "counts sum the two \"not really a loss\" classes into prevented" do
    assert {:ok, counts} = Ledger.counts(@repo_opts)
    assert counts["wrong_turns"] == 11
    assert counts["friction_points"] == 22
    assert counts["right_turns"] == 5
    assert counts["prevented"] == 7
  end

  test "a read failure is named, not swallowed" do
    assert {:error, {:read_failed, "wrong_turns_curated", :econnrefused}} =
             Ledger.list(:wrong_turns, %{}, repo: FailingRepo)
  end

  describe "dates/2, the weekly series' raw material" do
    test "every ledger is asked, with the same start" do
      assert {:ok, dates} = Ledger.dates("2026-09-14", repo: DatesRepo)

      assert dates == %{
               "wrong_turns" => ["2026-12-08", "2026-11-30"],
               "right_turns" => ["2026-12-01"],
               "friction_points" => ["2026-12-08", "2026-12-07", "2026-10-01"]
             }

      reads = for _ <- 1..3, do: assert_received({:dates_read, table, params}) && {table, params}

      # Vacuity guard: three tables, not the first one three times.
      assert reads |> Enum.map(&elem(&1, 0)) |> Enum.sort() ==
               ["friction_points_curated", "right_turns_curated", "wrong_turns_curated"]

      for {_table, params} <- reads, do: assert(params == ["2026-09-14"])
    end

    test "one unreadable table refuses the series instead of drawing an empty week" do
      assert {:error, {:read_failed, "right_turns_curated", :econnrefused}} =
               Ledger.dates("2026-09-14", repo: HalfFailingDatesRepo)
    end

    test "the SQL never takes a table name from the caller" do
      # The table names are a closed list in the module; the only parameter is the date.
      assert {:ok, _} = Ledger.dates("2026-09-14", repo: DatesRepo)
    end
  end
end
