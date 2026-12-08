defmodule BotArmyIntelligence.Ledger do
  @moduledoc """
  One read surface for the three operator ledgers.

  Wrong turns, right turns and friction points are rows in Postgres. They
  record what happened; they are not claims waiting to be weighed, so they are
  not on the board. They live here because collective memory reads them and
  posts what it learned to the board this bot owns.

  The bridge still answers `bridge.wrong_turns.list`, `bridge.right_turns.list`
  and `bridge.friction_points.list` and forwards here, so every caller keeps
  the same subject and the same reply envelope. These three subjects are the
  only readers of those tables — the bridge used to have a second, in-process
  one, and two readers of a ledger is how a page and a prompt disagree about
  what was recorded.
  """

  alias BotArmyIntelligence.Domain.{Friction, RightTurns, WrongTurns}

  @type kind :: :wrong_turns | :right_turns | :friction_points
  @type params :: %{optional(String.t()) => term()}

  @kinds [:wrong_turns, :right_turns, :friction_points]

  @doc "The ledger kinds this module reads."
  @spec kinds() :: [kind()]
  def kinds, do: @kinds

  @doc """
  Reads one ledger, newest first.

  `params` are the JSON keys the subjects already speak: `limit`, `query`,
  `who`, `model`, `class`, `task_id`, and `dedupe`. A missing key means "no
  filter" — deliberately not splatted into keywords, so an absent key cannot
  turn into a `nil` that a reader interprets as an empty match.

  `opts` carries `:repo` so tests read a fake instead of Postgres.
  """
  @spec list(kind(), params(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def list(kind, params, opts \\ [])

  def list(:wrong_turns, params, opts) do
    WrongTurns.recent_strict(
      read_opts(params, opts) ++ [dedupe: Map.get(params, "dedupe", false)]
    )
  end

  def list(:right_turns, params, opts) do
    RightTurns.recent_strict(read_opts(params, opts))
  end

  def list(:friction_points, params, opts) do
    Friction.recent_strict(read_opts(params, opts))
  end

  @doc "The JSON key a ledger's rows are returned under."
  @spec key(kind()) :: String.t()
  def key(:wrong_turns), do: "wrong_turns"
  def key(:right_turns), do: "right_turns"
  def key(:friction_points), do: "friction_points"

  @counts_sql """
  SELECT
    (SELECT count(*) FROM wrong_turns_curated) AS wrong_turns,
    (SELECT count(*) FROM wrong_turns_curated WHERE error_class = 'near_miss') AS wrong_near_miss,
    (SELECT count(*) FROM friction_points_curated) AS friction_points,
    (SELECT count(*) FROM friction_points_curated WHERE status = 'not_wrong') AS friction_not_wrong,
    (SELECT count(*) FROM right_turns_curated) AS right_turns
  """

  @doc """
  One row of counts across the three ledgers.

  `prevented` is the sum of the two "this was not really a loss" classes, so a
  caller never has to remember that definition — the ledger's owner does.
  """
  @spec counts(keyword()) :: {:ok, map()} | {:error, term()}
  def counts(opts \\ []) do
    repo = Keyword.get(opts, :repo) || BotArmyIntelligence.Repo

    case repo.query(@counts_sql) do
      {:ok, %{rows: [[wrong, near_miss, friction, not_wrong, right]]}} ->
        {:ok,
         %{
           "wrong_turns" => wrong,
           "wrong_turns_near_miss" => near_miss,
           "friction_points" => friction,
           "friction_points_not_wrong" => not_wrong,
           "right_turns" => right,
           "prevented" => near_miss + not_wrong
         }}

      {:ok, other} ->
        {:error, {:read_failed, "ledger counts", {:unexpected_result, other}}}

      {:error, reason} ->
        {:error, {:read_failed, "ledger counts", reason}}
    end
  rescue
    error -> {:error, {:read_failed, "ledger counts", Exception.message(error)}}
  end

  defp read_opts(params, opts) do
    [
      limit: params["limit"],
      query: params["query"],
      who: params["who"],
      model: params["model"],
      class: params["class"],
      task_id: params["task_id"]
    ]
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Keyword.merge(opts)
  end
end
