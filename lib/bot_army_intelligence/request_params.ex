defmodule BotArmyIntelligence.RequestParams do
  @moduledoc """
  Normalizes a decoded request body into the flat param map bridge handlers read.

  Two shapes arrive on the wire for the same subject:

    * flat params — `%{"title" => "Log incident: timeout in gtd", "priority" => "high"}`
    * the documented event envelope —
      `%{"event" => "bridge.task.create", "event_id" => "...", "payload" => %{"title" => ...}}`

  Handlers read flat params (`params["title"]`), but fleet callers
  (`bot_army_sre/incidents/coordinator.ex`, `bot_army_dispatcher` handlers) send
  envelopes, because that is the shape `BotArmyLibraryCore.NATS.Decoder` and the
  bridge contract describe. Before this module existed, an enveloped request
  reached the handler with no `"title"` at top level and died as
  `validation_error: "title is required"` — the incident was detected and then
  silently never filed.

  An envelope is detected by a **binary `"event"` plus a map `"payload"`**.
  Envelope metadata (`tenant_id`, `triggered_by`, `source`, …) is merged
  *underneath* the payload, so payload fields always win. Anything else — flat
  params, or a subject whose own params happen to include a `"payload"` field —
  passes through untouched.
  """

  @spec normalize(term()) :: term()
  def normalize(%{"event" => event, "payload" => payload} = envelope)
      when is_binary(event) and is_map(payload) do
    envelope
    |> Map.delete("payload")
    |> Map.merge(payload)
  end

  def normalize(body), do: body

  @doc """
  Decodes a raw request body and normalizes it in one step.

  This is the whole seam: `BotArmyIntelligence.NATS.Consumer.decode_params/1` must delegate here so
  that no call site can decode without normalizing. (2026-09-19: a call site
  that named `RequestParams.normalize/1` without the module being aliased
  compiled with a warning and then died at runtime on every param-reading
  subject — decoding and normalizing live together so a single name covers
  both.)

  Returns `{:ok, params}` or `{:error, "invalid JSON"}`.
  """
  @spec decode(iodata()) :: {:ok, map()} | {:error, String.t()}
  def decode(body) do
    case Jason.decode(body) do
      {:ok, params} when is_map(params) -> {:ok, normalize(params)}
      _ -> {:error, "invalid JSON"}
    end
  end
end
