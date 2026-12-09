defmodule BotArmyIntelligence.FalsifyDoorTest do
  use ExUnit.Case, async: false

  @moduletag :core

  alias BotArmyIntelligence.NATS.Consumer
  alias BotArmyIntelligence.FalsifyDoor

  @topic "bridge.nexus.intelligence.blackboard.falsify"

  defmodule FakeBoard do
    def get_theory("t", _opts) do
      rows =
        for n <- 1..3 do
          %{
            "id" => "e#{n}",
            "stance" => "support",
            "summary" => "finding #{n}",
            "observed_at" => "2026-11-01T00:00:0#{n}Z"
          }
        end

      {:ok,
       %{
         "id" => "t",
         "statement" => "claim",
         "category" => "ai",
         "metadata" => %{},
         "evidence" => rows
       }}
    end

    def get_theory(_id, _opts), do: {:error, :theory_not_found}

    def post_evidence(id, body, _opts) do
      send(:falsify_door_test, {:posted, id, body})
      {:ok, body}
    end
  end

  defmodule FakeDecision do
    def query_with_provenance(_prompt, _opts) do
      {:ok,
       %{"verdict" => "refute", "row" => 2, "reason" => "row 2 differs", "confidence" => 0.8},
       %{"model_used" => "gemma4:31b-cloud", "provider" => "ollama"}}
    end
  end

  setup do
    Process.register(self(), :falsify_door_test)
    start_supervised!({Task.Supervisor, name: BotArmyIntelligence.FalsifySupervisor})

    on_exit(fn ->
      Application.delete_env(:bot_army_intelligence, :falsify_door_opts)
      Application.delete_env(:bot_army_intelligence, :falsify_fn)
    end)

    :ok
  end

  defp real_falsifier do
    Application.put_env(:bot_army_intelligence, :falsify_door_opts,
      blackboard: FakeBoard,
      decision: FakeDecision,
      model_type: "light",
      provider: "ollama"
    )
  end

  test "a valid id answers the verdict, the cited row and the model, marked dry_run" do
    real_falsifier()

    assert {:ok, data} = FalsifyDoor.run(%{"theory_id" => "t"})

    assert data == %{
             "theory_id" => "t",
             "verdict" => "refute",
             "row" => 2,
             "reason" => "row 2 differs",
             "cited_evidence_id" => "e2",
             "model_used" => "gemma4:31b-cloud",
             "provider" => "ollama",
             "model_type" => "light",
             "confidence" => 0.8,
             "read_theory_id" => "t",
             "read_count" => 3,
             "dry_run" => true
           }

    refute_received {:posted, _, _}
  end

  test "apply:true in the payload still does not post" do
    real_falsifier()

    assert {:ok, %{"dry_run" => true}} =
             FalsifyDoor.run(%{"theory_id" => "t", "apply" => true})

    refute_received {:posted, _, _}
  end

  test "apply:true in the configured options still does not post" do
    Application.put_env(:bot_army_intelligence, :falsify_door_opts,
      blackboard: FakeBoard,
      decision: FakeDecision,
      apply: true
    )

    assert {:ok, %{"dry_run" => true}} = FalsifyDoor.run(%{"theory_id" => "t", "apply" => true})
    refute_received {:posted, _, _}
  end

  test "the consumer hands the door apply:false whatever the payload says" do
    test_pid = self()

    Application.put_env(:bot_army_intelligence, :falsify_fn, fn id, opts ->
      send(test_pid, {:falsify_called, id, opts})
      {:dry_run, %{"metadata" => %{"verdict" => "nothing"}}}
    end)

    assert {:noreply, _} =
             BotArmyIntelligence.NATS.Consumer.handle_info(
               {:msg, %{topic: @topic, body: ~s({"theory_id":"t","apply":true}), reply_to: nil}},
               %{conn: nil, subscriptions: [], opts: []}
             )

    assert_receive {:falsify_called, "t", opts}, 1_000
    assert opts[:apply] == false
  end

  test "a missing or blank id is refused without calling the model" do
    fun = fn _, _ -> flunk("falsifier must not run") end

    assert {:error, :invalid_theory_id} = FalsifyDoor.run(%{}, fun)
    assert {:error, :invalid_theory_id} = FalsifyDoor.run(%{"theory_id" => "  "}, fun)
    assert {:error, :invalid_theory_id} = FalsifyDoor.run(%{"theory_id" => 7}, fun)
  end

  test "no evidence and falsifier errors pass through for the consumer to map" do
    assert {:error, :no_evidence} =
             FalsifyDoor.run(%{"theory_id" => "t"}, fn _, _ -> {:skip, :no_evidence} end)

    assert {:error, {:no_verdict, "empty answer"}} =
             FalsifyDoor.run(%{"theory_id" => "t"}, fn _, _ ->
               {:error, {:no_verdict, "empty answer"}}
             end)

    assert {:error, :theory_not_found} =
             FalsifyDoor.run(%{"theory_id" => "x"}, fn _, _ -> {:error, :theory_not_found} end)
  end
end
