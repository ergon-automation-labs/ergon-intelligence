defmodule BotArmyIntelligence.Decree do
  @moduledoc """
  The decree the army was already operating under, used when the store is empty.

  A fresh deployment has no active decree for the first few seconds: the Sovereign
  loop seeds the store at boot. Until it does, the store read answers "nothing",
  and a door that turned that into "no decree" would say the army had no priority
  when it had one.

  This is data, not a decision. `BotArmyClaudeBridge.Nexus.Decree` renders the card
  (`bridge.nexus.decree`) and reads the *effective* decree through the
  `bridge.nexus.intelligence.decree.state` door, so the two never disagree about
  what the army is working on.
  """

  @doc "The baseline decree, byte-identical to the one the bridge seeded before the move."
  @spec baseline() :: map()
  def baseline do
    %{
      "id" => "prove-the-wire",
      "number" => 1,
      "title" => title(),
      "statement" => statement(),
      "next_action" => next_action(),
      "proposed_on" => Date.to_iso8601(~D[2026-11-17]),
      "review_on" => Date.to_iso8601(Date.add(~D[2026-11-17], 30)),
      "status" => "proposed",
      "gates" => gates()
    }
  end

  defp title, do: "Prove the wire, not the fixture."

  defp statement,
    do:
      "A change is not complete until the deployed system has answered the real request. A unit test is a hypothesis; a live probe is the evidence."

  defp next_action do
    """
    Add a `Live proof:` line to every task that opens a NATS door, publishes a
    release, or changes a deployment. Name the subject or command, the exact
    request, the response keys, the target host, and the version. If the probe
    cannot run, leave the task blocked instead of done.
    """
  end

  defp gates do
    [
      %{
        "id" => "live-proof-line",
        "title" => "Every wire task carries a live proof",
        "check" =>
          "The task has a `Live proof:` line naming the subject or command, the exact request, the response keys, the host, and the version.",
        "state" => "partial"
      },
      %{
        "id" => "captured-fixture",
        "title" => "Door tests use a captured live body",
        "check" =>
          "A NATS door test's fixture is a body captured from the deployed bot, not a map the test invented.",
        "state" => "open"
      },
      %{
        "id" => "no-probe-no-done",
        "title" => "No probe, no completion",
        "check" => "If the live probe cannot run, the task stays blocked rather than completed.",
        "state" => "open"
      },
      %{
        "id" => "thirty-day-scorecard",
        "title" => "Track the next thirty days",
        "check" =>
          "The scorecard counts wrong_approach rows, fixture-mismatch incidents, and wrong turns without a lesson.",
        "state" => "open"
      }
    ]
  end
end
