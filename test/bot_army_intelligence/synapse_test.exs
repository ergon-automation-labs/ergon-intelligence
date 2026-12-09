defmodule BotArmyIntelligence.SynapseTest do
  use ExUnit.Case, async: true
  @moduletag :core

  alias BotArmyIntelligence.Synapse

  defp synapse(overrides \\ %{}) do
    Map.merge(
      %{
        "name" => "trading.drawdown-to-gtd",
        "on" => %{
          "subject" => "trading.signal.*",
          "match" => %{"severity" => "critical"}
        },
        "then" => %{
          "subject" => "gtd.task.create",
          "payload" => %{
            "title" => "Review drawdown: $signal.payload.symbol",
            "priority" => "high"
          }
        }
      },
      overrides
    )
  end

  defp signal(overrides \\ %{}) do
    Map.merge(
      %{
        "subject" => "trading.signal.drawdown",
        "payload" => %{"severity" => "critical", "symbol" => "BTC/USD"}
      },
      overrides
    )
  end

  describe "plan/2" do
    test "matches a subject pattern and renders explicit signal templates" do
      assert {:ok, plan} = Synapse.plan(synapse(), signal())

      assert plan["matched"] == true
      assert plan["name"] == "trading.drawdown-to-gtd"
      assert plan["action"]["subject"] == "gtd.task.create"
      assert plan["action"]["payload"]["title"] == "Review drawdown: BTC/USD"
      assert plan["action"]["payload"]["priority"] == "high"
      assert plan["action"]["relay_allowed"] == true
    end

    test "a subject that does not match is a non-match, not an error" do
      assert {:ok, plan} = Synapse.plan(synapse(), signal(%{"subject" => "gtd.task.created"}))

      assert plan["matched"] == false
      assert plan["reason"] == "subject"
    end

    test "payload predicates can use a list of accepted values" do
      synapse =
        synapse(%{
          "on" => %{
            "subject" => "trading.signal.*",
            "match" => %{"severity" => ["critical", "warning"]}
          }
        })

      assert {:ok, %{"matched" => true}} =
               Synapse.plan(
                 synapse,
                 signal(%{"payload" => %{"severity" => "warning", "symbol" => "ETH"}})
               )
    end

    test "a payload predicate that is absent does not match" do
      assert {:ok, %{"matched" => false, "reason" => "payload"}} =
               Synapse.plan(synapse(), signal(%{"payload" => %{"symbol" => "BTC"}}))
    end

    test "a missing template path fails closed instead of rendering an empty string" do
      assert {:error, {:missing_signal_path, "payload.missing"}} =
               Synapse.plan(
                 synapse(%{
                   "then" => %{
                     "subject" => "gtd.task.create",
                     "payload" => %{"title" => "$signal.payload.missing"}
                   }
                 }),
                 signal()
               )
    end

    test "requires a name, signal subject, and action subject" do
      assert {:error, {:missing, "name"}} = Synapse.validate(%{"on" => %{}, "then" => %{}})

      assert {:error, {:missing, "subject"}} =
               Synapse.validate(%{"name" => "s", "on" => %{}, "then" => %{}})

      assert {:error, {:missing, "subject"}} =
               Synapse.validate(%{
                 "name" => "s",
                 "on" => %{"subject" => "a.*"},
                 "then" => %{}
               })
    end

    test "bounds the match map" do
      match = for i <- 1..9, into: %{}, do: {"k#{i}", i}

      assert {:error, {:too_many, :match, 8}} =
               Synapse.plan(synapse(%{"on" => %{"subject" => "a.*", "match" => match}}), signal())
    end
  end

  describe "fire/3" do
    test "sends the rendered action through Relay with the supplied approval" do
      parent = self()

      request = fn subject, payload, opts ->
        send(parent, {:relayed, subject, payload, opts[:timeout_ms]})
        {:ok, %{"ok" => true}}
      end

      approval = %{
        "by" => "operator",
        "scope" => ["gtd.task.create"],
        "expires_at" => "2099-01-01T00:00:00Z"
      }

      assert {:ok, %{"fired" => true, "relay" => relay}} =
               Synapse.fire(synapse(), signal(),
                 approval: approval,
                 request: request
               )

      assert relay["response"] == %{"ok" => true}
      assert relay["may_execute"] == true

      assert_received {:relayed, "gtd.task.create", %{"title" => "Review drawdown: BTC/USD"},
                       _timeout_ms}
    end

    test "a non-match does not call Relay" do
      parent = self()

      assert {:ok, %{"fired" => false, "matched" => false}} =
               Synapse.fire(synapse(), signal(%{"subject" => "other"}),
                 request: fn _, _, _ ->
                   send(parent, :relayed)
                   {:ok, %{}}
                 end
               )

      refute_received :relayed
    end

    test "Relay refusals are returned untouched" do
      request = fn _subject, _payload, _opts -> {:refused, :approval_required} end

      assert {:refused, :approval_required} =
               Synapse.fire(synapse(), signal(), request: request)
    end
  end
end
