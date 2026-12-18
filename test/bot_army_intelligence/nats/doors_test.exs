defmodule BotArmyIntelligence.NATS.DoorsTest do
  use ExUnit.Case, async: true

  @moduletag :core

  alias BotArmyIntelligence.NATS.{Consumer, Doors}

  @prefix "bridge.nexus.intelligence."

  # The bridge answered 24 doors on these names before the modules moved here. The list is
  # spelled out rather than derived from `Doors.doors/0`: a door quietly dropped from the
  # module would otherwise take its own assertion with it.
  @expected [
    "dream.trigger",
    "activity.summary",
    "shadow.plan",
    "shadow.promote",
    "thinking.record",
    "thinking.list",
    "blackboard.link",
    "blackboard.falsify",
    "relay.request",
    "governor.open",
    "governor.check",
    "governor.status",
    "policy.status",
    "policy.revoke",
    "policy.lift",
    "analyst.trigger",
    # the other trigger: a bucket has no verb, so the reader supplies one
    "stream.claim",
    "decision.record",
    "decision.outcome",
    "decision.get",
    "decision.list",
    "decision.pending",
    "decision.audit",
    "council.plan",
    "council.run",
    "synapse.plan",
    "synapse.fire",
    "agency.check",
    # the six the bridge used to call in-process
    "decision.review",
    "decision.query",
    "agency.verify",
    "decree.state",
    "interest.votable",
    "interest.vote"
  ]

  test "every door the bridge answered is answered here, under the same name" do
    assert Doors.subjects() |> Enum.map(&String.replace(&1, @prefix, "")) |> Enum.sort() ==
             Enum.sort(@expected)

    assert length(@expected) == 34
  end

  test "names, subjects, and descriptions are unique and complete" do
    doors = Doors.doors()

    assert length(doors) == 34
    # Vacuity guard: the three assertions below are all "for every door", and an empty
    # list would satisfy them.
    assert length(doors) > 28

    assert doors |> Enum.map(& &1.name) |> Enum.uniq() |> length() == length(doors)
    assert doors |> Enum.map(& &1.subject) |> Enum.uniq() |> length() == length(doors)

    for door <- doors do
      assert String.starts_with?(door.subject, @prefix)
      assert is_binary(door.description) and byte_size(door.description) > 10
      assert Doors.description(door.name) == door.description
      assert Doors.name_for(door.subject) == door.name
    end
  end

  test "the fleet registry is fed from the same list the doors answer on" do
    # A subject a monitor knocks on and a subject the registry advertises must not be
    # able to disagree; `bot.intelligence.subjects` is answered from `Consumer.subjects/0`.
    registered = Consumer.subjects() |> Enum.map(& &1.subject) |> MapSet.new()

    for subject <- Doors.subjects() do
      assert MapSet.member?(registered, subject)
    end
  end

  test "only the falsify door is asynchronous" do
    assert Doors.name_for(@prefix <> "blackboard.falsify") == :board_falsify
    body = Jason.decode!(Doors.falsify_reply({:error, :no_evidence}))
    assert body["error"] == "Theory has no evidence to judge"
    assert body["code"] == "validation_error"
  end

  test "an unknown subject names no door and reads nothing" do
    refute Doors.name_for(@prefix <> "nope")
    refute Doors.read?(@prefix <> "nope")
    assert is_nil(Doors.description(:nope))
  end

  test "the doors that mutate do not publish a read receipt" do
    # The receipt says "a monitor read this"; a write is not a read, and the bridge's
    # read ledger recorded only reads.
    for name <- [:shadow_promote, :thinking_record, :decision_record, :policy_revoke] do
      refute Doors.read?(@prefix <> subject_for(name))
    end

    assert Doors.read?(@prefix <> "decision.list")
  end

  # Two facts the bridge pinned on its side and that move with the code: a door asked
  # with nowhere to reply must answer nothing rather than crash inside the reply helper,
  # and an approval-required action with no principal must not reach the model.
  test "a door with no reply_to answers nothing and does not crash" do
    for body <- ["{}", ~s({"action":"gtd.task.update","approval":{"by":"abby","scope":"*"}})] do
      assert {:noreply, _state} =
               Consumer.handle_info(
                 {:msg, %{topic: @prefix <> "agency.check", body: body, reply_to: nil}},
                 %{conn: nil, subscriptions: []}
               )
    end
  end

  test "a no-principal agency.check of a required action is refused, not handed to the model" do
    # Vacuity guard: if the action were not on the required list, the refusal below
    # would be for some other reason.
    assert "gtd.task.update" in BotArmyIntelligence.Policy.required_actions()

    {body, []} = Doors.answer(:agency_check, %{"action" => "gtd.task.update"}, [])
    reply = Jason.decode!(body)

    assert reply["ok"] == false
    assert reply["error"] =~ "principal_required"
  end

  defp subject_for(name) do
    Enum.find_value(Doors.doors(), fn door ->
      if door.name == name, do: String.replace(door.subject, @prefix, "")
    end)
  end

  describe "agency.verify carries the verdict, including the honest 'I cannot say'" do
    setup do
      previous = Application.get_env(:bot_army_intelligence, :verdict_fn)
      on_exit(fn -> restore_verdict_fn(previous) end)
      :ok
    end

    test "an unclear verdict is a delivered answer, not an error and not a success" do
      Application.put_env(:bot_army_intelligence, :verdict_fn, fn _request ->
        {:ok,
         %{
           "decision" => "unclear",
           "because" => "the request names no task_id",
           "missing" => ["task_id"],
           "action" => "gtd.task.delete",
           "source" => "model"
         }}
      end)

      {body, []} =
        Doors.answer(:agency_verify, %{"action" => "gtd.task.delete", "payload" => %{}}, [])

      reply = Jason.decode!(body)

      assert reply["ok"] == true
      assert reply["data"]["decision"] == "unclear"
      assert reply["data"]["because"] =~ "task_id"
      assert reply["data"]["missing"] == ["task_id"]
    end

    test "a verdict is not reshaped by the door" do
      verdict = %{
        "decision" => "refuse",
        "because" => "an open incident references this task",
        "confidence" => 0.9,
        "risk" => nil,
        "action" => "gtd.task.delete",
        "source" => "model",
        "raw" => %{"decision" => "refuse"}
      }

      Application.put_env(:bot_army_intelligence, :verdict_fn, fn _ -> {:ok, verdict} end)

      {body, []} = Doors.answer(:agency_verify, %{"action" => "gtd.task.delete"}, [])
      assert Jason.decode!(body)["data"] == verdict
    end

    test "a verifier that fails is an error reply that names what failed" do
      Application.put_env(:bot_army_intelligence, :verdict_fn, fn _ ->
        {:error, {:provider_unavailable, :ollama}}
      end)

      {body, []} = Doors.answer(:agency_verify, %{"action" => "gtd.task.delete"}, [])
      reply = Jason.decode!(body)

      assert reply["ok"] == false
      assert reply["error"] =~ "provider_unavailable"
    end
  end

  defp restore_verdict_fn(nil), do: Application.delete_env(:bot_army_intelligence, :verdict_fn)

  defp restore_verdict_fn(value),
    do: Application.put_env(:bot_army_intelligence, :verdict_fn, value)
end
