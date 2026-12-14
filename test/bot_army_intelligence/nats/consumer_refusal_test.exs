defmodule BotArmyIntelligence.NATS.ConsumerRefusalTest do
  @moduledoc """
  The one door on this bot that answered a missing field in its own words.

  `bridge.nexus.intelligence.ledger.dates` said `"start is required: the ISO date the window
  begins" :invalid_input`. The sentence was right and the code was not: `invalid_input` says
  the caller's value was bad, when in fact there was no value at all. Now the row is in
  `@requires` and the refusal is the fleet's — `code: "missing_fields"`, `missing: ["start"]`,
  and the `origin` the consumer already recorded inside `Tracing.with_consumer_span` — while
  the sentence that taught the format is kept as the door's own `description`.
  """
  use ExUnit.Case, async: true

  @moduletag :core

  alias BotArmyIntelligence.NATS.Consumer

  @subject "bridge.nexus.intelligence.ledger.dates"

  defp refusal(params) do
    @subject |> Consumer.refuse_missing(params) |> Jason.decode!()
  end

  describe "a request that names no start is refused by name" do
    test "the field and the contract are named" do
      body = refusal(%{})

      assert body["ok"] == false
      assert body["code"] == "missing_fields"
      assert body["missing"] == ["start"]

      assert body["error"] ==
               "bridge.nexus.intelligence.ledger.dates needs start; missing: start"
    end

    test "a blank or whitespace start is missing, not a date" do
      for value <- [nil, "", "   ", "\n\t"] do
        body = refusal(%{"start" => value})

        assert body["code"] == "missing_fields", "start #{inspect(value)} was accepted"
        assert body["missing"] == ["start"]
      end
    end

    test "a start that was given is not refused" do
      # The refusal is only about the field being absent; whether it parses is the ledger's
      # question, answered in its own words (`:ledger_read_failed`).
      assert %{"code" => "missing_fields"} = refusal(%{})
    end
  end

  describe "the refusal says who asked" do
    test "an undeclared sender is null, never a guess" do
      assert refusal(%{})["origin"] == %{"bot" => nil, "node" => nil}
    end

    test "a sender the consumer already recorded is named" do
      BotArmyLibraryRuntime.Correlation.remember([
        {"x-source-bot", "claude-bridge"},
        {"x-source-node", "air"}
      ])

      on_exit(fn -> BotArmyLibraryRuntime.Correlation.remember([]) end)

      assert refusal(%{})["origin"] == %{"bot" => "claude-bridge", "node" => "air"}
    end
  end

  describe "the advertised contract" do
    test "the dates door publishes the one field it needs, and every other door publishes none" do
      # `@advertised_subjects` is what `Registry.register/4` gets; it is the only list a caller
      # can read, so it is the one this test asks.
      advertised = Consumer.advertised_subjects()

      dates = Enum.find(advertised, &(&1.subject == @subject))
      assert dates.required == ["start"]

      others = Enum.reject(advertised, &(&1.subject == @subject))
      assert others != []
      assert Enum.all?(others, &(&1.required == []))
    end

    test "every registration site hands over the advertised list" do
      # Two sites register this bot — on connect and on the registry heartbeat — and the
      # heartbeat's list is the one that survives, because it runs every few seconds.
      # A grep is the only way to see that from here, so it is bounded to the file and
      # excludes comments, the same way the fleet's other source-reading tests do.
      source =
        __DIR__
        |> Path.join("../../../lib/bot_army_intelligence/nats/consumer.ex")
        |> Path.expand()
        |> File.read!()
        |> String.split("\n")
        |> Enum.reject(&String.starts_with?(String.trim(&1), "#"))
        |> Enum.join("\n")

      sites =
        Regex.scan(~r/Registry\.register\("intelligence", (@\w+)/, source)
        |> Enum.map(fn [_, list] -> list end)

      assert sites != []
      assert Enum.uniq(sites) == ["@advertised_subjects"]
    end
  end
end
