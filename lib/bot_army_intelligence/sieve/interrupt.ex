defmodule BotArmyIntelligence.Sieve.Interrupt do
  @moduledoc """
  The half of the ladder that does not wait to be asked: a **high** promotion pages.

  `Sieve.Digest` is a reader — it answers when someone opens a terminal. A claim that
  recurred five times in a week is not worth a card that waits for that. This module
  publishes `notification.route.request` with `urgency: "high"` for every high promotion
  on the board, which the notification router delivers over its one surface that reaches
  a human today (Discord `#alerts` via `bridge.discord.message.send`).

  ## The row is the message

  `tier` and `hits` are copied off the promotion row. Nothing here counts evidence or
  decides a level: the gate decided, and a second decider is how "high" starts meaning
  two things on the same morning (see `Sieve.Digest`).

  ## Sent once, and the store is what knows

  The promotion id (`sieve-<theory_id>-<tier>`) is the dedupe key. The outcome of an
  attempt is written as its own row through `Blackboard.record_interrupt/3`, so a sweep
  asks the store what has already been sent instead of keeping a cursor in memory. A
  restart therefore re-pages nothing, and a sweep after a failed publish tries again.

  If the store cannot be read, the sweep sends: a high that cannot be *confirmed* sent is
  not evidence that it was, and a page is worth more than the duplicate it might cost.

  ## `unavailable` is not `quiet`

  `sweep/1` reports `high` (how many high promotions the sweep looked at), `sent`,
  `already_sent` and `failed` (with the reason). Zero high promotions and a publish that
  failed are different answers. A loop that logged "no interrupts" for both would hide
  the second, which is the failure mode the whole ladder exists to prevent.
  """

  require Logger

  alias BotArmyIntelligence.Blackboard
  alias BotArmyLibraryRuntime.NATS.Publisher

  @subject "notification.route.request"
  @sovereign_signal "intelligence.signals.sovereign"

  def subject, do: @subject

  @doc """
  Deliver every high promotion not yet confirmed sent.

  Options: `:board` (default `#{inspect(Blackboard)}`), `:publish` (default the shared
  runtime publisher), `:subject`, `:limit`, plus anything the store takes (`:conn`,
  `:kv`, `:now`).
  """
  @spec sweep(keyword()) :: map()
  def sweep(opts \\ []) do
    board = Keyword.get(opts, :board, Blackboard)
    publish = Keyword.get(opts, :publish, &publish/2)

    query =
      Keyword.merge(
        [min_tier: "high"],
        Keyword.drop(opts, [:board, :publish, :subject])
      )

    case board.list_promotions(query) do
      {:ok, promotions} ->
        results = Enum.map(promotions, &deliver(&1, board, publish, opts))

        %{
          high: length(promotions),
          sent: for({:sent, row} <- results, do: row),
          already_sent: for({:already_sent, row} <- results, do: row),
          failed: for({:failed, row} <- results, do: row)
        }

      {:error, reason} ->
        # The board could not be read, so nothing was delivered — an unavailable answer,
        # not a quiet one.
        Logger.warning("[SieveInterrupt] could not read high promotions: #{inspect(reason)}")
        %{high: nil, sent: [], already_sent: [], failed: [], unavailable: inspect(reason)}
    end
  end

  @doc """
  The body published for one promotion.

  `title` is the promotion id: the notification router dedupes on
  `triggered_by:category:title`, so the page and the promotion are the same object to
  every layer downstream.
  """
  @spec body(map()) :: map()
  def body(promotion) when is_map(promotion) do
    %{
      "text" => text(promotion),
      "title" => promotion["id"],
      "urgency" => "high",
      "source" => "sieve",
      "category" => "intelligence",
      "triggered_by" => "sieve",
      "promotion" => %{
        "id" => promotion["id"],
        "tier" => promotion["tier"],
        "hits" => promotion["hits"],
        "theory_id" => promotion["theory_id"],
        "statement" => promotion["statement"]
      }
    }
  end

  @doc "One line a person can act on, carrying the row's own level and hit count."
  @spec text(map()) :: String.t()
  def text(promotion) do
    statement = promotion["statement"] || promotion["theory_id"] || promotion["id"] || "claim"

    "[sieve #{promotion["tier"]}] #{promotion["hits"]} hits in 7d — " <> trim(statement, 240)
  end

  defp deliver(promotion, board, publish, opts) do
    case sent?(board, promotion["id"], opts) do
      true ->
        {:already_sent, summary(promotion)}

      false ->
        send_page(promotion, board, publish, opts)
    end
  end

  defp sent?(board, promotion_id, opts) do
    case board.get_interrupt(promotion_id, opts) do
      {:ok, %{"status" => "sent"}} ->
        true

      {:ok, _failed_or_stale} ->
        false

      {:error, :not_found} ->
        false

      {:error, reason} ->
        Logger.warning(
          "[SieveInterrupt] delivery record for #{promotion_id} unreadable " <>
            "(#{inspect(reason)}); sending"
        )

        false
    end
  end

  defp send_page(promotion, board, publish, opts) do
    subject = Keyword.get(opts, :subject, @subject)

    case publish.(subject, body(promotion)) do
      {:ok, _} ->
        # Also signal the Summoner
        publish(@sovereign_signal, body(promotion))
        record(board, promotion, "sent", subject, nil, opts)
        {:sent, summary(promotion)}

      :ok ->
        # Also signal the Summoner
        publish(@sovereign_signal, body(promotion))
        record(board, promotion, "sent", subject, nil, opts)
        {:sent, summary(promotion)}

      {:error, reason} ->
        record(board, promotion, "failed", subject, inspect(reason), opts)

        Logger.warning("[SieveInterrupt] could not page #{promotion["id"]}: #{inspect(reason)}")

        {:failed, Map.put(summary(promotion), :reason, inspect(reason))}
    end
  end

  defp record(board, promotion, status, subject, detail, opts) do
    attrs = %{
      "status" => status,
      "subject" => subject,
      "tier" => promotion["tier"],
      "hits" => promotion["hits"],
      "detail" => detail
    }

    case board.record_interrupt(promotion["id"], attrs, opts) do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "[SieveInterrupt] could not record #{status} for #{promotion["id"]}: #{inspect(reason)}"
        )

        :ok
    end
  end

  defp summary(promotion) do
    %{id: promotion["id"], tier: promotion["tier"], hits: promotion["hits"]}
  end

  defp publish(subject, body), do: Publisher.publish(subject, body)

  defp trim(text, max) when is_binary(text) do
    if String.length(text) > max, do: String.slice(text, 0, max - 1) <> "…", else: text
  end

  defp trim(text, _max), do: to_string(text)
end
