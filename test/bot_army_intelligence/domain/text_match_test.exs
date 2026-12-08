defmodule BotArmyIntelligence.Domain.TextMatchTest do
  use ExUnit.Case, async: true

  @moduletag :core

  alias BotArmyIntelligence.Domain.TextMatch

  defp row(overrides \\ %{}) do
    Map.merge(
      %{
        "id" => "wt-1",
        "error_class" => "wrong_approach",
        "reason" => "A deploy built on the node's checkout and shipped the older version",
        "lesson" => "Name the commit a deploy ships."
      },
      overrides
    )
  end

  test "a sentence matches a row whose words it shares, in any order" do
    # This is the shape a worker arrives with: a question, not a phrase lifted
    # out of the ledger. The whole sentence is not a substring of the row.
    refute String.contains?(
             String.downcase(row()["reason"]),
             "why did the deploy ship older code"
           )

    assert TextMatch.matches?(row(), "why did the deploy ship older code")
  end

  test "one shared word is enough to be a candidate" do
    assert TextMatch.matches?(row(), "checkout")
    assert TextMatch.matches?(row(), "pizza and a deploy")
  end

  test "a row that shares no word is not a candidate" do
    refute TextMatch.matches?(row(), "pizza dough hydration")
  end

  test "matching is case-insensitive" do
    assert TextMatch.matches?(row(), "DEPLOY")
  end

  test "short tokens are not words, so a query of only them keeps the old substring match" do
    assert TextMatch.words("ok") == []
    assert TextMatch.matches?(row(%{"lesson" => "ok then"}), "ok")
    refute TextMatch.matches?(row(), "ok")
  end

  test "an empty or non-binary query keeps every row" do
    assert TextMatch.matches?(row(), "")
    assert TextMatch.matches?(row(), nil)
  end
end
