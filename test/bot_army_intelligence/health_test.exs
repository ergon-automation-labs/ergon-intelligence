defmodule BotArmyIntelligence.HealthTest do
  use ExUnit.Case, async: true

  @moduletag :core

  alias BotArmyIntelligence.Health
  alias BotArmyIntelligence.NATS.Consumer

  test "the door answers the subject the deploy gate knocks on" do
    # `make verify-bot-nats BOT=intelligence` asks `bot.intelligence.health` and treats
    # silence as a failed deploy. A rename here makes a clean deploy look broken.
    assert Health.bot_name() == "intelligence"
    assert "bot.#{Health.bot_name()}.health" == "bot.intelligence.health"
  end

  test "the answer reports the version this release was built from" do
    assert Health.opts()[:version] == Mix.Project.config()[:version]

    assert Health.opts()[:process_names] == [
             BotArmyIntelligence.NATS.Consumer,
             BotArmyIntelligence.SessionSubscription
           ]
  end

  test "the supervisor starts the door with the other children" do
    # Asserted against the deployed list, not against the source text: a test that greps
    # for a line passes when the line exists in a function nobody calls.
    children = BotArmyIntelligence.Application.children()

    assert {BotArmyIntelligence.Health, []} in children
    assert length(children) > 10
  end

  describe "the subjects door" do
    # `bot.intelligence.subjects` answered `{"data":[],"ok":true}` on 2026-12-08: the
    # responder holds the list only if somebody hands it one, and nobody did. A registry
    # door that always says "nothing" is one monitors learn to ignore, so the list is the
    # consumer's own — the same one the fleet registry gets.

    test "the consumer publishes the list it registers" do
      subjects = Consumer.subjects()

      # Vacuity guard: a list of zero (or three) subjects would pass every assertion below.
      assert length(subjects) > 10
      assert Enum.all?(subjects, &(is_binary(&1.subject) and &1.subject != ""))
      assert Enum.all?(subjects, &(&1.type in [:request_reply, :publish]))
      assert Enum.all?(subjects, &(is_binary(&1.description) and &1.description != ""))

      names = Enum.map(subjects, & &1.subject)
      assert "bridge.nexus.intelligence.ledger.counts" in names
      assert "bridge.nexus.intelligence.blackboard.theories.list" in names
      assert "bridge.nexus.intelligence.memory.recall" in names
    end

    test "starting the door hands that list to the responder" do
      # Not executed here: the responder connects to NATS in its init. The wiring is the
      # fact under test — a door started without a list answers nothing.
      source = File.read!(Path.expand("../../lib/bot_army_intelligence/health.ex", __DIR__))

      assert source =~ "Responder.register_subjects(Consumer.subjects())"
    end
  end
end
