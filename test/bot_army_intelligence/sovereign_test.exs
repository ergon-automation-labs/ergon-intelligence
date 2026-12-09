defmodule BotArmyIntelligence.SovereignTest do
  use ExUnit.Case, async: true

  @moduletag :core

  alias BotArmyIntelligence.Sovereign

  defmodule FakeStore do
    def get_decree, do: Process.get(:sovereign_decree, {:error, :not_found})

    def set_decree(decree) do
      Process.put(:sovereign_decree, {:ok, decree})
      :ok
    end
  end

  defmodule FailingStore do
    def get_decree, do: {:ok, %{"title" => "old"}}
    def set_decree(_decree), do: {:error, :kv_down}
  end

  defmodule FakeDecision do
    def query(_prompt) do
      Process.put(:decision_calls, Process.get(:decision_calls, 0) + 1)
      Process.get(:decision_reply, {:error, :no_reply})
    end
  end

  defmodule FakeLedger do
    def record(attrs) do
      Process.put(:recorded_decision, attrs)
      {:ok, %{"id" => "decision-1"}}
    end
  end

  setup do
    Process.delete(:sovereign_decree)
    Process.delete(:decision_reply)
    Process.delete(:decision_calls)
    Process.delete(:recorded_decision)
    :ok
  end

  @gate_pair %{gate: "local", threshold: 0.5, partner: "test-writer"}

  defp gate_answer(probability) do
    fn _body, _timeout ->
      {:ok,
       %{
         "payload" => %{
           "ok" => true,
           "answers" => %{
             "worth_writing" => %{
               "probabilities" => %{"already" => 1.0 - probability, "changes" => probability}
             }
           }
         }
       }}
    end
  end

  test "the gate's input is the decree and its top signals" do
    current = %{"title" => "T", "statement" => "S", "next_action" => "N"}
    insights = [%{"statement" => "signal", "confidence" => 0.8}]

    state = Sovereign.gate_state(current, insights)

    assert state =~ "Decree: T — S"
    assert state =~ "Next action: N"
    assert state =~ "[Conf: 0.8] signal"
  end

  test "a gate skip keeps the decree and never calls the writer" do
    current = %{"id" => "current", "title" => "old", "statement" => "s", "next_action" => "n"}
    Process.put(:sovereign_decree, {:ok, current})

    assert {:keep, ^current} =
             Sovereign.evaluate(opts(pair: @gate_pair, request: gate_answer(0.1)))

    assert Process.get(:decision_calls) == nil
  end

  test "a gate go asks the writer as before" do
    current = %{"id" => "current", "title" => "old", "statement" => "s", "next_action" => "n"}
    Process.put(:sovereign_decree, {:ok, current})
    Process.put(:decision_reply, {:ok, %{"decision" => "KEEP"}})

    assert {:keep, ^current} =
             Sovereign.evaluate(opts(pair: @gate_pair, request: gate_answer(0.9)))

    assert Process.get(:decision_calls) == 1
  end

  test "a broken gate fails open: the writer still runs" do
    current = %{"id" => "current", "title" => "old", "statement" => "s", "next_action" => "n"}
    Process.put(:sovereign_decree, {:ok, current})
    Process.put(:decision_reply, {:ok, %{"decision" => "KEEP"}})

    refusing = fn _body, _timeout -> {:error, :timeout} end

    assert {:keep, ^current} =
             Sovereign.evaluate(opts(pair: @gate_pair, request: refusing))

    assert Process.get(:decision_calls) == 1
  end

  test "a missing decree is seeded once with the baseline" do
    assert {:update, baseline} =
             Sovereign.evaluate(opts())

    assert baseline["id"] == "prove-the-wire"
    assert {:ok, stored} = Process.get(:sovereign_decree)
    assert stored["title"] == baseline["title"]
    assert Process.get(:recorded_decision)["statement"] == baseline["statement"]
  end

  test "a still-valid decree is kept" do
    current = %{"id" => "current", "title" => "old", "statement" => "s", "next_action" => "n"}
    Process.put(:sovereign_decree, {:ok, current})
    Process.put(:decision_reply, {:ok, %{"decision" => "KEEP"}})

    assert {:keep, ^current} =
             Sovereign.evaluate(opts())
  end

  test "an update is persisted before it is returned" do
    current = %{"id" => "current", "title" => "old", "statement" => "s", "next_action" => "n"}
    new = %{"id" => "new", "title" => "new", "statement" => "s2", "next_action" => "n2"}
    Process.put(:sovereign_decree, {:ok, current})
    Process.put(:decision_reply, {:ok, %{"decision" => "UPDATE", "new_decree" => new}})

    assert {:update, ^new} =
             Sovereign.evaluate(opts())

    assert {:ok, ^new} = Process.get(:sovereign_decree)
    recorded = Process.get(:recorded_decision)
    assert recorded["statement"] == "s2"
    assert recorded["rationale"] =~ "old"
  end

  test "a failed write is not reported as an update" do
    Process.put(:decision_reply, {:ok, %{"decision" => "UPDATE", "new_decree" => %{}}})

    assert {:error, {:decree_write_failed, :kv_down}} =
             Sovereign.evaluate(opts(store: FailingStore))

    assert Process.get(:recorded_decision) == nil
  end

  test "an unexpected decision shape is refused" do
    current = %{"id" => "current", "title" => "old", "statement" => "s", "next_action" => "n"}
    Process.put(:sovereign_decree, {:ok, current})
    Process.put(:decision_reply, {:ok, %{"decision" => "MAYBE"}})

    assert {:error, :unexpected_format} =
             Sovereign.evaluate(opts())
  end

  defp opts(extra \\ []) do
    Keyword.merge(
      [store: FakeStore, decision: FakeDecision, insights: [], ledger: FakeLedger],
      extra
    )
  end
end
