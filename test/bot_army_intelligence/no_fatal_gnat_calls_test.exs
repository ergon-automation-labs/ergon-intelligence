defmodule BotArmyIntelligence.NoFatalGnatCallsTest do
  @moduledoc """
  A bare `Gnat.pub` can crash the connection process and take every caller in
  `GenServer.call/3` with it — the same defect the bridge bans. `Connection.publish/4` turns
  both the error and the exit into a returned value, and it refuses a frame over the
  connection's budget before the socket sees it.

  This is a source guard on purpose: the difference is *which function is called*, and a
  unit test with a fake connection cannot see the call site that would crash in production.
  """

  use ExUnit.Case, async: true

  @moduletag :core

  @lib Path.expand("../../lib", __DIR__)

  test "nothing calls Gnat directly" do
    offenders =
      @lib
      |> Path.join("**/*.ex")
      |> Path.wildcard()
      |> Enum.flat_map(fn path ->
        path
        |> File.read!()
        |> String.split("\n")
        |> Enum.with_index(1)
        |> Enum.filter(fn {line, _n} -> line =~ ~r/\bGnat\.(pub|sub|unsub)\(/ end)
        |> Enum.map(fn {line, n} -> "#{Path.relative_to_cwd(path)}:#{n}: #{String.trim(line)}" end)
      end)

    assert length(Path.wildcard(Path.join(@lib, "**/*.ex"))) > 5,
           "no sources read — this guard would be vacuous"

    assert offenders == [],
           """
           These call sites can crash the Gnat connection process and take every caller in
           GenServer.call/3 with them. Use Connection.publish / Connection.safe_sub /
           Connection.unsub instead:

           #{Enum.join(offenders, "\n")}
           """
  end

  test "an oversize reply becomes the same short refusal the bridge sends" do
    source = File.read!(Path.expand("../../lib/bot_army_intelligence/nats/consumer.ex", __DIR__))

    assert source =~ "{:error, {:payload_too_large, size, budget}} ->"
    assert source =~ "oversize_reply(size, budget)"
    assert source =~ "evidence_limit or since on theory.get, limit on a list"
  end
end
