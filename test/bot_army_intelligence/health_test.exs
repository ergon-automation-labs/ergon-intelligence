defmodule BotArmyIntelligence.HealthTest do
  use ExUnit.Case, async: true

  @moduletag :core

  alias BotArmyIntelligence.Health

  test "the door answers the subject the deploy gate knocks on" do
    # `make verify-bot-nats BOT=intelligence` asks `bot.intelligence.health` and treats
    # silence as a failed deploy. A rename here makes a clean deploy look broken.
    assert Health.bot_name() == "intelligence"
    assert "bot.#{Health.bot_name()}.health" == "bot.intelligence.health"
  end

  test "the answer reports the version this release was built from" do
    assert Health.opts()[:version] == Mix.Project.config()[:version]
    assert Health.opts()[:process_names] == [BotArmyIntelligence.NATS.Consumer]
  end

  test "the supervisor starts the door with the other children" do
    source = File.read!(Path.expand("../../lib/bot_army_intelligence/application.ex", __DIR__))

    assert source =~ "maybe_add_health(children)"
    assert source =~ "{BotArmyIntelligence.Health, []}"
  end
end
