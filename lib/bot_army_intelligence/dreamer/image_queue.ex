defmodule BotArmyIntelligence.Dreamer.ImageQueue do
  @moduledoc """
  Asks the fleet's picture queue for the dream's picture, instead of drawing it here.

  This module used to be a ComfyUI client: one graph built in Elixir, one HTTP prompt, one poll
  loop waiting on the GPU, and a door held open for the whole render. Measured on
  mini (2026-12-19), that cost three separate things. A busy card turned a finished dream into
  `:comfyui_timeout` after ninety polls. The dream's own 147 s model turn shared one GPU with
  three other renderers, each holding its own copy of the checkpoint name and its own idea of
  what 1024×1024 meant. And the proposal could not be filed until a picture existed, so the
  reader waited on a decoration.

  A picture is not the dream. The queue is `spots.image.request` — the same door sre's memes and
  the gallery use — and it answers in milliseconds with a row a reader can poll, or a refusal
  this module reports rather than swallows.

  ## Why the knobs are sent explicitly

  `out_dir: "staging"` is the folder for an unnamed render: a dream image is not a gallery
  entry, and `manif` is where a picture a person has named goes. `size`/`steps`/`negative` are
  pinned to what the inline renderer used, so the redirect does not change a pixel — a knob left
  null would mean "spots' default", which today agrees and tomorrow may not.
  """

  alias BotArmyLibraryRuntime.NATS.Publisher

  @subject "spots.image.request"

  # The queue answers a row insert, not a render: a nudge to the worker and one Postgres write.
  # Ten seconds is already a refusal by the time it comes back.
  @timeout_ms 10_000

  # Today's dream pixels, named here so a change is a decision: SDXL base at 1024, 28 steps,
  # dpmpp_2m/karras with cfg 7.5 (spots' `sdxl` branch), and the negative prompt the inline
  # renderer sent.
  @model "sdxl"
  @size 1024
  @steps 28
  @negative "blurry, low quality, watermark, text, deformed"
  @out_dir "staging"

  @doc """
  Queues one picture for `dream_id`. Returns `{:ok, %{"job_key" => key}}` or `{:error, reason}`.

  The `job_key` is the dream's own id, so the proposal and the picture row carry one identity:
  a retried dream cannot queue the same picture twice, and a reader who has the proposal can
  poll the render without a lookup table.

  `:request` is injectable for the same reason `LLM` takes one — the payload is the contract,
  and a test should not need a broker to check it.
  """
  def request(dream_id, prompt, opts \\ [])

  def request(dream_id, prompt, opts)
      when is_binary(dream_id) and is_binary(prompt) and prompt != "" do
    request = Keyword.get(opts, :request, &Publisher.request/3)

    case request.(@subject, payload(dream_id, prompt), timeout_ms: @timeout_ms) do
      {:ok, %{"ok" => true, "data" => %{} = data}} ->
        {:ok, %{"job_key" => data["job_key"] || dream_id}}

      {:ok, %{"ok" => false, "error" => error}} ->
        {:error, {:queue_refused, error}}

      {:ok, body} ->
        {:error, {:unexpected_queue_reply, body}}

      {:error, reason} ->
        {:error, {:queue_unreachable, reason}}
    end
  end

  # An empty prompt is not a picture: spots requires one, and asking anyway would queue a blank
  # render that the dream would then call its illustration.
  def request(_dream_id, _prompt, _opts), do: {:error, :nothing_to_render}

  @doc """
  The request body this module sends, exposed so a reader can see the shape without a broker.
  """
  def payload(dream_id, prompt) do
    %{
      "job_key" => dream_id,
      "scope" => "dream",
      "prompt" => prompt,
      "model" => @model,
      "size" => @size,
      "steps" => @steps,
      "negative" => @negative,
      "out_dir" => @out_dir,
      "file_stem" => stem(dream_id),
      "metadata" => %{"source" => "intelligence.dreamer", "dream_id" => dream_id}
    }
  end

  # A file stem both the gallery and ComfyUI accept: the dream id carries a hyphen and nothing
  # else, but a caller that passes something else must not be able to name a path.
  defp stem(dream_id) do
    dream_id
    |> String.replace(~r/[^A-Za-z0-9._-]/, "_")
    |> String.slice(0, 120)
  end
end
