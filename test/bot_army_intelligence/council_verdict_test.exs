defmodule BotArmyIntelligence.CouncilVerdictTest do
  use ExUnit.Case, async: true

  @moduletag :core

  alias BotArmyIntelligence.CouncilVerdict

  test "act requires quorum, every seat answered, and a completed synthesis" do
    report = report(answered: 3, failed: 0, synthesis: "ok")

    assert %{
             "verdict" => "act",
             "reason" => "3 seats answered and synthesis completed",
             "min_quorum" => 2,
             "answered" => 3,
             "failed" => 0,
             "synthesis" => "ok",
             "requires_agency" => true
           } = CouncilVerdict.verdict(report)
  end

  test "hold when fewer than the required seats answered" do
    report = report(answered: 1, failed: 0, synthesis: "ok")

    assert %{
             "verdict" => "hold",
             "reason" => "only 1 of 2 required seats answered",
             "requires_agency" => true
           } = CouncilVerdict.verdict(report)
  end

  test "review names a failed seat even when quorum was reached" do
    report = report(answered: 2, failed: 1, synthesis: "ok")

    assert %{
             "verdict" => "review",
             "reason" => "1 seat(s) failed",
             "failed" => 1
           } = CouncilVerdict.verdict(report)
  end

  test "review when synthesis did not complete" do
    report = report(answered: 3, failed: 0, synthesis: "failed")

    assert %{
             "verdict" => "review",
             "reason" => "synthesis did not complete",
             "synthesis" => "failed"
           } = CouncilVerdict.verdict(report)
  end

  test "a failed synthesis and a failed seat are both named" do
    report = report(answered: 2, failed: 1, synthesis: "failed")

    assert %{
             "verdict" => "review",
             "reason" => "1 seat(s) failed and synthesis did not complete"
           } = CouncilVerdict.verdict(report)
  end

  test "the quorum can be raised but stays bounded" do
    report = report(answered: 2, failed: 0, synthesis: "ok")

    assert %{"verdict" => "hold", "min_quorum" => 3} =
             CouncilVerdict.verdict(report, min_quorum: 3)

    assert %{"min_quorum" => 5} = CouncilVerdict.verdict(report, min_quorum: 99)
    assert %{"min_quorum" => 1} = CouncilVerdict.verdict(report, min_quorum: 0)
  end

  test "a non-map report is refused instead of guessed" do
    assert {:error, {:invalid, :report, "nope"}} = CouncilVerdict.verdict("nope")
  end

  defp report(opts) do
    answered = Keyword.fetch!(opts, :answered)
    failed = Keyword.fetch!(opts, :failed)
    synthesis = Keyword.fetch!(opts, :synthesis)

    responses =
      Enum.map(1..answered//1, &%{"role" => "seat_#{&1}", "status" => "ok"}) ++
        Enum.map(1..failed//1, &%{"role" => "failed_#{&1}", "status" => "failed"})

    %{
      "responses" => responses,
      "synthesis" => %{"status" => synthesis},
      "counts" => %{"answered" => answered, "failed" => failed}
    }
  end
end
