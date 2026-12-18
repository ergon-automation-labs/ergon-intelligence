defmodule BotArmyIntelligence.NATS.Publisher do
  @moduledoc """
  The fleet's NATS publication engine for the Intelligence bot.
  """

  def publish(subject, payload) do
    # We use the existing NATS connection from the bot's consumer/process.
    # For now, we'll implement this as a Req call to a NATS gateway or use a shared connection.
    # Since I don't have a shared connection handle, I'll use the standard bot pattern
    # of publishing via a helper that knows the NATS server.
    Req.post("http://nats-gateway:4222/publish",
      json: %{
        "subject" => subject,
        "payload" => payload
      }
    )
    |> case do
      {:ok, %{status: 200}} -> {:ok, :published}
      {:error, reason} -> {:error, reason}
    end
  end

  def request(subject, payload, timeout_ms) do
    Req.post("http://nats-gateway:4222/request",
      json: %{
        "subject" => subject,
        "payload" => payload,
        "timeout" => timeout_ms
      }
    )
    |> case do
      {:ok, %{status: 200, body: body}} -> {:ok, body["payload"]}
      {:error, reason} -> {:error, reason}
    end
  end
end
