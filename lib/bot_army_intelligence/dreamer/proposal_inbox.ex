defmodule BotArmyIntelligence.Dreamer.ProposalInbox do
  @moduledoc """
  Files a proposal where she reads it: the inbox.

  A publish to `intelligence.proposals` is a fact on the bus and nothing more. The
  operator surface is `bot_army_inbox` — `bridge.inbox.list` is what a screen reads, and
  `bridge.session.start_from_proposal` is what turns a row into work — so a dream is
  delivered when there is a row to open, not when the subject went out.

  The row carries the proposal itself under `payload`, so a consumer that has the
  `message_id` needs no second lookup and no knowledge of `intelligence.proposals`. The
  `message_id` is the `proposal_id`, and the same value is the idempotency key: a retried
  dream must not leave two copies of one proposal in her list.
  """

  require Logger

  alias BotArmyLibraryRuntime.NATS.Publisher

  @subject "inbox.message.create"
  @category "sovereign_proposal"
  @source_subject "intelligence.proposals"

  # The create door is a dets write behind one GenServer; eight seconds is already a
  # refusal by the time it answers.
  @timeout_ms 8_000

  @doc """
  Files `proposal` in the inbox. Returns `{:ok, message_id}` or `{:error, reason}`.

  `:request` is injectable for the same reason `LLM` takes one: the shape of the row is
  the part worth testing, and a test should not need a broker to check it.
  """
  def file(proposal, opts \\ []) when is_map(proposal) do
    request = Keyword.get(opts, :request, &Publisher.request/3)

    case request.(@subject, message(proposal), timeout_ms: @timeout_ms) do
      {:ok, %{"ok" => true, "data" => %{"message_id" => id}}} ->
        {:ok, id}

      {:ok, %{"ok" => false, "error" => error}} ->
        {:error, {:inbox_refused, error}}

      {:ok, body} ->
        {:error, {:unexpected_inbox_reply, body}}

      {:error, reason} ->
        {:error, {:inbox_unreachable, reason}}
    end
  end

  @doc """
  The row this module would create, exposed so a reader can see the shape without a broker.
  """
  def message(proposal) do
    %{
      "message_id" => proposal["proposal_id"],
      "idempotency_key" => proposal["proposal_id"],
      "tenant_id" => tenant_id(),
      "user_id" => user_id(),
      "category" => @category,
      "title" => proposal["title"],
      "text" => text(proposal),
      "priority" => proposal["priority"],
      "source_subject" => @source_subject,
      "payload" => proposal
    }
  end

  # One screen, in the order she would want it: what it is, what it would do, how we would
  # know it worked. The whole proposal rides under `payload` for whoever executes it.
  defp text(proposal) do
    [
      proposal["summary"],
      proposal["context"],
      "Proposed action: #{proposal["proposed_action"]}",
      "Verification: #{proposal["verification"]}"
    ]
    |> Enum.reject(&(is_nil(&1) or &1 == ""))
    |> Enum.join("\n\n")
  end

  # The same two identifiers `claude_bridge` uses to read the list back, and the same
  # environment names, so one configuration keeps the writer and the reader in agreement.
  defp tenant_id, do: System.get_env("BOT_ARMY_TENANT_ID", "00000000-0000-0000-0000-000000000001")

  defp user_id,
    do: System.get_env("BOT_ARMY_CLAUDE_USER_ID", "00000000-0000-0000-0000-000000000002")
end
