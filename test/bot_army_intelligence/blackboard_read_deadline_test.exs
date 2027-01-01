defmodule BotArmyIntelligence.Blackboard.ReadDeadlineTest do
  @moduledoc """
  A store read answers, or says it could not, inside a deadline.

  `Gnat.Jetstream.API.KV.contents/3` runs its pager's `receive` in the caller and that
  `receive` has no `after` clause. On 2027-01-01 a reply that never came parked
  `BotArmyIntelligence.NATS.Consumer` inside it for ninety minutes: every door on the bot
  silent, `:sys.get_state/2` unable to inspect the process, and every health light green.

  The guard is a process boundary: the read runs somewhere the board is willing to abandon,
  and the wait has a deadline. What is pinned here is both halves — the deadline arrives,
  and the caller lives to report it.
  """

  use ExUnit.Case, async: true

  @moduletag :core

  alias BotArmyIntelligence.Blackboard

  defmodule Silent do
    @moduledoc "A store whose reply never arrives: the shape that did the damage."
    def contents(_conn, _bucket, _opts) do
      Process.sleep(60_000)
      %{}
    end
  end

  defmodule Raising do
    @moduledoc "The other half of gnat's pager: `MatchError` when the ephemeral is reaped."
    def contents(_conn, _bucket, _opts), do: raise(MatchError, term: :ok)
  end

  defp read(opts) do
    Blackboard.list_promotions(Keyword.merge([conn: self()], opts))
  end

  test "a store read that never answers is abandoned, and the error names the deadline" do
    started = System.monotonic_time(:millisecond)
    assert {:error, {:store, :timeout}} = read(kv: Silent, read_deadline_ms: 50)
    waited = System.monotonic_time(:millisecond) - started

    assert waited < 5_000, "the read took #{waited} ms to give up; the deadline did not hold"
  end

  test "the caller survives a store that never answers" do
    assert {:error, {:store, :timeout}} = read(kv: Silent, read_deadline_ms: 50)
    # The point of the boundary: a hung dependency costs one answer, never this process.
    assert Process.alive?(self())
  end

  test "a store that raises is an error tuple, not a crashed caller" do
    assert {:error, {:store, {:raised, "MatchError"}}} = read(kv: Raising)
  end
end
