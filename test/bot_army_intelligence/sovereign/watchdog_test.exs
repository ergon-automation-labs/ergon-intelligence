defmodule BotArmyIntelligence.Sovereign.WatchdogTest do
  use ExUnit.Case, async: true

  alias BotArmyIntelligence.Sovereign.Watchdog

  # The watchdog watches `events.gtd.task.completed`, not the `bridge.task.complete`
  # door: a door is one caller and one reply, and subscribing to it made this
  # process a second "responder" on air's broker (cid 92812) for anyone reading
  # /subsz. These tests pin the event shape it now reads.

  @event_body Jason.encode!(%{
                "event" => "gtd.task.completed",
                "task_id" => "13637f68-973f-4916-909d-19da4a05f466",
                "payload" => %{
                  "task" => %{
                    "id" => "13637f68-973f-4916-909d-19da4a05f466",
                    "title" => "EXP-3: try a 90 minute block",
                    "description" => "run it, then write the outcome down",
                    "status" => "completed"
                  }
                }
              })

  test "reads the finished task out of the event, without a bridge.task.get round trip" do
    assert {:ok, task} = Watchdog.completed_task(@event_body)
    assert task["id"] == "13637f68-973f-4916-909d-19da4a05f466"
    assert task["title"] =~ "EXP-"
  end

  test "a body with no task and no id is :error, not an exception" do
    assert :error = Watchdog.completed_task(Jason.encode!(%{"event" => "gtd.task.completed"}))
    assert :error = Watchdog.completed_task("not json")
    assert :error = Watchdog.completed_task(nil)
  end
end
