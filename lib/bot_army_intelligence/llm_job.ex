defmodule BotArmyIntelligence.LLMJob do
  @moduledoc """
  The `llm.request.chat` / `llm.job.status` handshake, from the asking side.

  Three things a caller needs and nothing else: how long a submission receipt may
  take, what one status poll looks like on the wire, and what a status reply means
  to someone still waiting. `BotArmyClaudeBridge.NATS.ChatResponder` owns the
  answering side of the same protocol for `bridge.chat.*`; everything here is the
  part that travels with the caller.

  Copied from `ChatResponder` when `Decision` and `CognitiveRedundancy` moved into
  this bot. It is a **second implementation of one wire contract**, which is a
  smell: the honest home is a client library for `llm.*`, filed as a follow-up
  rather than grown here. Until then the two copies must agree, and the tests on
  each side pin the vocabulary.
  """

  @doc """
  How long to wait for a submission receipt, in milliseconds.

  It is a promise about another bot's acceptance latency, and it must stay well
  clear of the healthy cost (1-11 ms measured on an idle fleet, 2026-10-01).
  """
  @spec llm_submit_timeout_ms() :: pos_integer()
  def llm_submit_timeout_ms, do: 30_000

  @doc "How often a waiting caller asks again."
  @spec llm_poll_interval_ms() :: pos_integer()
  def llm_poll_interval_ms, do: 2_000

  @doc """
  The body of one `llm.job.status` poll.

  The llm bot validates the fleet envelope on every request and logs
  `Envelope validation failed` for a bare body — fine once, a flood from a loop
  that asks every two seconds. A poll is a request like any other here.

  The envelope names the sender as this bot: `source`/`source_node` follow the
  process that sends, not the one that used to.
  """
  @spec status_request(String.t()) :: map()
  def status_request(job_id) do
    request_id = UUID.uuid4()

    %{
      "event_id" => request_id,
      "event" => "llm.job.status",
      "schema_version" => "1.0",
      "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "source" => "intelligence_bot",
      "source_node" => "intelligence",
      "triggered_by" => "intelligence.job",
      "payload" => %{"job_id" => job_id, "request_id" => request_id},
      "job_id" => job_id,
      "request_id" => request_id
    }
  end

  @doc """
  What a `llm.job.status` reply means to a caller that is waiting.

  The two bots name the same state differently — the llm bot says `pending`, the
  bridge says `processing` — and on 2026-10-01 06:02 a reading taken against the
  wrong vocabulary logged a running job as an error, once a second, until the
  reflection gave up on work that was being done. Both words mean "wait" here.

  Returns `{:done, result}`, `{:failed, reason}`, `{:wait, ms}` or `{:error, reason}`.
  """
  @spec interpret_job_status(map(), integer(), integer()) ::
          {:done, map()} | {:failed, term()} | {:wait, pos_integer()} | {:error, term()}
  def interpret_job_status(reply, now_ms, deadline_ms)

  def interpret_job_status(
        %{"ok" => true, "status" => "completed", "result" => result},
        _now,
        _dl
      )
      when is_map(result),
      do: {:done, result}

  def interpret_job_status(%{"ok" => true, "status" => "completed"}, _now, _dl),
    do: {:error, :completed_without_result}

  def interpret_job_status(%{"ok" => true, "status" => "failed"} = reply, _now, _dl),
    do: {:failed, Map.get(reply, "error") || "failed"}

  def interpret_job_status(%{"ok" => true, "status" => status}, now, deadline)
      when status in ["pending", "processing", "accepted"] do
    if now < deadline, do: {:wait, llm_poll_interval_ms()}, else: {:error, :llm_job_timeout}
  end

  def interpret_job_status(%{"ok" => false} = reply, _now, _dl),
    do: {:error, {:job_status_error, Map.get(reply, "error", "unknown")}}

  def interpret_job_status(_other, _now, _dl), do: {:error, :unexpected_status_reply}
end
