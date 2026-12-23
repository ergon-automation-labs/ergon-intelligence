defmodule BotArmyIntelligence.BoardAskTest.FakeKV do
  @moduledoc false
  def contents(conn, _bucket, _opts), do: {:ok, Agent.get(conn, & &1)}
end

defmodule BotArmyIntelligence.BoardAskTest.DownKV do
  @moduledoc false
  def contents(_conn, _bucket, _opts), do: {:error, :down}
end

defmodule BotArmyIntelligence.BoardAskTest do
  use ExUnit.Case, async: true

  @moduletag :core

  alias BotArmyIntelligence.BoardAsk
  alias BotArmyIntelligence.BoardAskTest.{DownKV, FakeKV}

  # Rows in the shape the live board holds them (captured 2026-12-02): a stream whose statement
  # is boilerplate, evidence with the article in metadata, an analyst insight, an agent claim.
  defp theory(id, category, statement, extra \\ %{}) do
    Map.merge(
      %{
        "kind" => "theory",
        "id" => id,
        "category" => category,
        "statement" => statement,
        "standing" => "open",
        "created_at" => "2026-12-02T08:00:00Z",
        "metadata" => %{}
      },
      extra
    )
  end

  defp evidence(theory_id, id, title, url, score, extra \\ %{}) do
    Map.merge(
      %{
        "kind" => "evidence",
        "id" => id,
        "theory_id" => theory_id,
        "stance" => "support",
        "summary" => "High-signal RSS item: #{title}",
        "source_url" => url,
        "observed_at" => "2026-12-02T08:00:00Z",
        "metadata" => %{"title" => title, "url" => url, "score" => score}
      },
      extra
    )
  end

  defp board(theories, evidence) do
    {:ok, kv} = Agent.start_link(fn -> %{} end)

    for t <- theories,
        do: Agent.update(kv, &Map.put(&1, "theories." <> t["id"], Jason.encode!(t)))

    for e <- evidence,
        do:
          Agent.update(
            kv,
            &Map.put(&1, "evidence.#{e["theory_id"]}.#{e["id"]}", Jason.encode!(e))
          )

    [conn: kv, kv: FakeKV]
  end

  defp fixture do
    board(
      [
        theory(
          "rss_engineering_stream",
          "engineering",
          "RSS findings for rss_engineering_stream"
        ),
        theory("rss_ai_stream", "ai", "RSS findings for rss_ai_stream"),
        theory("insight-rss_ai_stream-9", "ai", "Agents are converging on sandboxed tool use.", %{
          "metadata" => %{"reasoning" => "Many items describe external sandboxes for agent code."}
        }),
        theory("claim-1", "fleet", "A deploy builds the node's checkout, not the caller's tree.")
      ],
      [
        evidence(
          "rss_engineering_stream",
          "e1",
          "Implementing 128-bit atomics in Cranelift",
          "https://trifectatech.org/a",
          10
        ),
        evidence(
          "rss_engineering_stream",
          "e2",
          "Implementing 128-bit atomics in Cranelift",
          "https://trifectatech.org/a",
          6
        ),
        evidence(
          "rss_engineering_stream",
          "e3",
          "Introduction to Contract Programming",
          "https://hillelwayne.com/c",
          9
        ),
        evidence("rss_ai_stream", "e4", "A sandbox for agent code", "https://example.test/s", 7),
        evidence(
          "rss_engineering_stream",
          "e5",
          "Cranelift refuted",
          "https://example.test/r",
          9,
          %{"stance" => "refute"}
        ),
        evidence(
          "rss_engineering_stream",
          "e6",
          "Cranelift unsafe link",
          "javascript:alert(1)",
          9
        )
      ]
    )
  end

  defp ask(opts, params), do: BoardAsk.ask(params, opts)

  test "a match is found by a word in an article's title, with its link and score" do
    {:ok, a} = ask(fixture(), %{"question" => "what about Cranelift"})

    assert [
             %{
               "kind" => "article",
               "url" => "https://trifectatech.org/a",
               "score" => 10,
               "matched" => ["cranelift"]
             }
           ] =
             a["hits"]

    assert a["note"] == nil
  end

  test "an article posted twice is one hit, at its best score" do
    {:ok, a} = ask(fixture(), %{"question" => "atomics"})

    assert [%{"score" => 10}] = a["hits"]
    assert a["matched"]["articles"] == 1
  end

  test "only supporting evidence with an http(s) link answers" do
    {:ok, a} = ask(fixture(), %{"question" => "cranelift"})

    assert Enum.map(a["hits"], & &1["url"]) == ["https://trifectatech.org/a"]
  end

  test "a stream's boilerplate statement is never a hit" do
    {:ok, a} = ask(fixture(), %{"question" => "findings rss stream"})

    assert a["hits"] == []
  end

  test "a conclusion is matched on its reasoning too, and ranks before an article on a tie" do
    {:ok, a} = ask(fixture(), %{"question" => "sandbox"})

    assert [
             %{"kind" => "conclusion", "theory_id" => "insight-rss_ai_stream-9"},
             %{"kind" => "article"}
           ] =
             a["hits"]
  end

  test "an agent claim is a claim" do
    {:ok, a} = ask(fixture(), %{"question" => "deploy checkout"})

    assert [%{"kind" => "claim", "theory_id" => "claim-1", "matched" => ["deploy", "checkout"]}] =
             a["hits"]
  end

  test "more matched words rank higher" do
    {:ok, a} = ask(fixture(), %{"question" => "contract programming cranelift"})

    assert [%{"title" => "Introduction to Contract Programming"}, %{"matched" => ["cranelift"]}] =
             a["hits"]
  end

  test "a trailing s is ignored, so a plural finds the singular" do
    {:ok, a} = ask(fixture(), %{"question" => "contracts"})

    assert [%{"title" => "Introduction to Contract Programming"}] = a["hits"]
  end

  test "words that only frame a question are not matched" do
    {:ok, a} = ask(fixture(), %{"question" => "what has been written about cranelift"})

    assert a["words"] == ["cranelift"]
    assert [%{"matched" => ["cranelift"]}] = a["hits"]
  end

  test "a word few rows contain outweighs one most rows contain" do
    common =
      for n <- 1..6,
          do:
            evidence(
              "rss_engineering_stream",
              "c#{n}",
              "Rust tooling note #{n}",
              "https://e.test/c#{n}",
              9
            )

    rare = evidence("rss_engineering_stream", "r1", "Zephyr kernel notes", "https://e.test/r1", 1)

    opts =
      board(
        [
          theory(
            "rss_engineering_stream",
            "engineering",
            "RSS findings for rss_engineering_stream"
          )
        ],
        [rare | common]
      )

    {:ok, a} = ask(opts, %{"question" => "rust zephyr"})

    assert %{"title" => "Zephyr kernel notes"} = hd(a["hits"])
  end

  test "a short word that matters is kept" do
    {:ok, a} = ask(board([theory("t", "ai", "AI everywhere")], []), %{"question" => "AI"})

    assert [%{"matched" => ["ai"]}] = a["hits"]
  end

  test "a category limits what is scanned" do
    {:ok, a} = ask(fixture(), %{"question" => "cranelift sandbox", "category" => "ai"})

    assert Enum.map(a["hits"], & &1["theory_id"]) |> Enum.sort() == [
             "insight-rss_ai_stream-9",
             "rss_ai_stream"
           ]

    assert a["category"] == "ai"
  end

  test "nothing matched says the words did not match, not that the board is empty" do
    {:ok, a} = ask(fixture(), %{"question" => "compilers"})

    assert a["hits"] == []
    assert a["note"] =~ "No titles, conclusions or claims contain these words"
    assert a["scanned"]["articles"] == 3
  end

  test "an empty board says it has nothing to search" do
    {:ok, a} = ask(board([], []), %{"question" => "anything"})

    assert a["note"] =~ "no articles, conclusions or claims"
  end

  test "a question with no usable words says so" do
    {:ok, a} = ask(fixture(), %{"question" => "the and of"})

    assert a["note"] =~ "No words in the question"
  end

  test "the limit caps the hits and the total still says how many matched" do
    items =
      for n <- 1..30,
          do:
            evidence(
              "rss_engineering_stream",
              "x#{n}",
              "Rust item #{n}",
              "https://e.test/#{n}",
              5
            )

    opts =
      board(
        [
          theory(
            "rss_engineering_stream",
            "engineering",
            "RSS findings for rss_engineering_stream"
          )
        ],
        items
      )

    {:ok, a} = ask(opts, %{"question" => "rust", "limit" => 3})

    assert length(a["hits"]) == 3

    assert a["matched"] == %{
             "total" => 30,
             "shown" => 3,
             "articles" => 30,
             "conclusions" => 0,
             "claims" => 0
           }
  end

  test "the board being unreadable is an error, not an empty answer" do
    assert {:error, {:store, :down}} =
             BoardAsk.ask(%{"question" => "cranelift"}, conn: self(), kv: DownKV)
  end

  test "a missing or blank question is refused" do
    assert {:error, {:invalid, :question}} = ask(fixture(), %{})
    assert {:error, {:invalid, :question}} = ask(fixture(), %{"question" => "   "})

    assert {:error, {:too_large, :question, 500}} =
             ask(fixture(), %{"question" => String.duplicate("a", 501)})
  end

  test "seeded theories stay hidden unless asked for" do
    seeded =
      theory("seed-1", "ai", "A seeded demo claim about cranelift", %{
        "metadata" => %{"source" => "seed_script"}
      })

    opts = board([seeded], [])

    {:ok, hidden} = ask(opts, %{"question" => "cranelift"})
    {:ok, shown} = BoardAsk.ask(%{"question" => "cranelift"}, [include_seed: true] ++ opts)

    assert hidden["hits"] == []
    assert [%{"theory_id" => "seed-1"}] = shown["hits"]
  end

  test "a closed theory is not an answer" do
    open = theory("t-open", "fleet", "the watcher pages twice on the same lease")

    closed =
      theory("t-closed", "fleet", "the watcher pages twice on the same lease", %{
        "closed" => %{
          "at" => "2026-12-02T15:00:00Z",
          "by" => "agent:pi",
          "reason" => "written, never tested",
          "standing_at_close" => "open"
        }
      })

    {:ok, answer} = ask(board([open, closed], []), %{"question" => "watcher lease pages"})

    assert Enum.map(answer["hits"], & &1["theory_id"]) == ["t-open"]
  end

  test "ask says when a claim was last tested" do
    opts =
      board(
        [theory("claim-9", "fleet", "Deploys copy the checkout.")],
        [evidence("claim-9", "e1", "Deploy check", "https://example.com/d", 5)]
      )

    assert {:ok, answer} = BoardAsk.ask(%{"question" => "deploys checkout"}, opts)
    hit = Enum.find(answer["hits"], &(&1["kind"] == "claim"))

    assert hit["last_checked_at"] == "2026-12-02T08:00:00Z"
    assert is_integer(hit["check_age_days"])
  end

  test "an equal match checked recently ranks above one checked long ago" do
    now = DateTime.utc_now() |> DateTime.to_iso8601()

    opts =
      board(
        [
          theory("claim-old", "fleet", "Widgets drift.", %{"created_at" => "2026-01-01T00:00:00Z"}),
          theory("claim-new", "fleet", "Widgets drift.", %{"created_at" => now})
        ],
        []
      )

    assert {:ok, answer} = BoardAsk.ask(%{"question" => "widgets drift"}, opts)
    assert [%{"theory_id" => "claim-new"}, %{"theory_id" => "claim-old"}] = answer["hits"]
  end
end
