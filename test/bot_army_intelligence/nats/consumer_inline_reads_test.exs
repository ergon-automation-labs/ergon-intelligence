defmodule BotArmyIntelligence.NATS.ConsumerInlineReadsTest do
  @moduledoc """
  A door that reads a store does not read it in the mailbox.

  The consumer has one mailbox for every door on this bot. A door that reads inline is a door
  that holds everyone else's answer for as long as its dependency takes — and if that
  dependency never answers, it holds every door forever. Measured twice: 2026-12-16 (two
  blackboard lists retried after 3.5 s behind one Postgres connect) and 2027-01-01 (ninety
  minutes of silence from one parked JetStream pager, which `run_door/3` would have confined
  to one abandoned task).

  `handle_board/2` and `handle_intelligence/2` were converted then; the remaining readers are
  pinned here so the next one cannot be added inline. This is a grep, deliberately: the rule
  is about where code runs, which no assertion on an answer can see.
  """

  use ExUnit.Case, async: true

  @moduletag :core

  @source "lib/bot_army_intelligence/nats/consumer.ex"

  # The modules whose calls can block on something outside this process.
  @stores ~w(Memory. Ledger. LedgerHarvest. SessionSubscription. Blackboard.)

  # Clauses that must never compute in the mailbox, with the reason they are exempt where
  # they are: `handle_falsify/2` runs a model in the falsifier's own two-lane supervisor.
  @exempt %{"handle_falsify" => "start_child"}

  defp clauses do
    @source
    |> File.read!()
    |> String.split(~r/\n  defp /)
    |> Enum.drop(1)
    |> Enum.map(fn chunk ->
      [header | _] = String.split(chunk, "(", parts: 2)
      {String.trim(header), chunk}
    end)
    |> Enum.reject(fn {name, _} -> name == "" end)
  end

  test "the parse finds the handlers, so a silent zero is not a pass" do
    names = Enum.map(clauses(), &elem(&1, 0))

    assert "handle_memory" in names
    assert "handle_ledger" in names
    assert length(names) > 5
  end

  test "no door handler reads a store inline; the read runs in a task" do
    offenders =
      for {name, body} <- clauses(),
          String.starts_with?(name, "handle_"),
          Enum.any?(@stores, &String.contains?(body, &1)),
          not String.contains?(body, "run_door("),
          not String.contains?(body, Map.get(@exempt, name, "run_door(")) do
        name
      end

    assert offenders == [],
           "these doors read a store in the consumer's mailbox: #{inspect(offenders)} — " <>
             "wrap the read in run_door/3 so a slow dependency costs one answer, not every door"
  end
end
