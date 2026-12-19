defmodule BotArmyIntelligence.Dreamer.ComfyClient do
  @moduledoc """
  Client for ComfyUI on the mini node.
  """

  alias BotArmyIntelligence.HTTPClient

  @base_url "http://100.72.132.2:8188"

  # The one checkpoint installed on mini, and the negative prompt its successful renders
  # used. Both are facts about the box, not taste; keep them where a reader can see them.
  @checkpoint "sd_xl_base_1.0.safetensors"
  @negative_prompt "blurry, low quality, watermark, text, deformed"

  @doc """
  Renders a prompt and returns the image path.

  `opts`:
    * `:http` - `%{get: fun/1, post: fun/2}`, the two calls this client makes
      (default the fleet's `BotArmyIntelligence.HTTPClient.Req`)
  """
  def render(prompt, opts \\ []) do
    http = Keyword.get(opts, :http, default_http())

    with {:ok, prompt_id} <- post_prompt(http, prompt) do
      poll_for_result(http, prompt_id)
    end
  end

  defp default_http do
    %{
      get: &HTTPClient.Req.get/1,
      post: &HTTPClient.Req.post_with_opts/2
    }
  end

  # The graph mini actually runs, node ids and links included. It is copied from the
  # history of a successful render (`/history/<id>` keeps the submitted graph), because a
  # hand-written guess is not a workflow: the previous one named
  # `sdxl_base.safetensors` — the installed file is `sd_xl_base_1.0.safetensors` — wired
  # KSampler to a CLIP encode instead of the empty latent, and left SaveImage without
  # `images`, so ComfyUI answered 400 `Required input is missing: images` after the dream
  # had already paid for its model turn (2026-12-19).
  defp post_prompt(http, prompt) do
    payload = %{"prompt" => workflow(prompt), "client_id" => "dreamer"}

    case http.post.("#{@base_url}/prompt", json: payload) do
      {:ok, %{status: 200, body: %{"prompt_id" => id}}} ->
        {:ok, id}

      {:ok, %{status: status, body: body}} ->
        {:error, "ComfyUI returned #{status}: #{inspect(body)}"}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp workflow(prompt) do
    %{
      "3" => %{
        "class_type" => "KSampler",
        "inputs" => %{
          "cfg" => 7.5,
          "denoise" => 1.0,
          "latent_image" => ["5", 0],
          "model" => ["4", 0],
          "negative" => ["7", 0],
          "positive" => ["6", 0],
          "sampler_name" => "dpmpp_2m",
          "scheduler" => "karras",
          "seed" => :rand.uniform(2_147_483_647),
          "steps" => 28
        }
      },
      "4" => %{
        "class_type" => "CheckpointLoaderSimple",
        "inputs" => %{"ckpt_name" => @checkpoint}
      },
      "5" => %{
        "class_type" => "EmptyLatentImage",
        "inputs" => %{"batch_size" => 1, "height" => 1024, "width" => 1024}
      },
      "6" => %{
        "class_type" => "CLIPTextEncode",
        "inputs" => %{"clip" => ["4", 1], "text" => prompt}
      },
      "7" => %{
        "class_type" => "CLIPTextEncode",
        "inputs" => %{"clip" => ["4", 1], "text" => @negative_prompt}
      },
      "8" => %{
        "class_type" => "VAEDecode",
        "inputs" => %{"samples" => ["3", 0], "vae" => ["4", 2]}
      },
      "9" => %{
        "class_type" => "SaveImage",
        "inputs" => %{
          "filename_prefix" => "dream-#{Calendar.strftime(DateTime.utc_now(), "%Y%m%d%H%M")}",
          "images" => ["8", 0]
        }
      }
    }
  end

  # Renders take tens of seconds, so the history is asked once every two seconds.
  #
  # `outputs` is a map keyed by node id — `{"9": {"images": [{"filename": ...}]}}` — not a
  # list. The list clause never matched, so a finished render read as "not ready yet", and
  # because the not-ready branch did not sleep either, all thirty attempts were spent in
  # milliseconds and the dream reported `:timeout` for an image that was already on disk
  # (2026-12-19: `dream-2026121907_00001_.png` in mini's history).
  # Measured at ~70 s for the SDXL graph on mini against a warm checkpoint, and the dream
  # runs while the rest of the fleet is asking mini for model turns, so three minutes is
  # the budget rather than the fastest render anyone has seen. Running out says so by name:
  # `:timeout` alone could not be told apart from the llm request timing out (2026-12-19).
  @poll_attempts 90
  @poll_interval_ms 2_000

  defp poll_for_result(http, prompt_id), do: poll_for_result(http, prompt_id, @poll_attempts)

  defp poll_for_result(_http, _prompt_id, 0) do
    {:error, {:comfyui_timeout, @poll_attempts * @poll_interval_ms}}
  end

  defp poll_for_result(http, prompt_id, attempts) do
    case rendered_image(http, prompt_id) do
      {:ok, filename} ->
        {:ok, "/var/lib/bot_army/comfyui/output/#{filename}"}

      :pending ->
        Process.sleep(@poll_interval_ms)
        poll_for_result(http, prompt_id, attempts - 1)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp rendered_image(http, prompt_id) do
    case http.get.("#{@base_url}/history/#{prompt_id}") do
      {:ok, %{status: 200, body: body}} -> first_image(body, prompt_id)
      # A job can be queued and absent for a moment; a broker that is down will still be
      # down when the attempts run out, and saying so beats sixty seconds of silence.
      {:ok, %{status: _queued_or_not_yet}} -> :pending
      {:error, reason} -> {:error, {:comfyui_unreachable, reason}}
    end
  end

  defp first_image(body, prompt_id) when is_map(body) do
    case Map.get(body, prompt_id) do
      %{"outputs" => outputs} when is_map(outputs) and map_size(outputs) > 0 ->
        outputs
        |> Enum.sort_by(fn {node, _} -> node end)
        |> Enum.find_value(:pending, fn
          {_node, %{"images" => [%{"filename" => filename} | _]}} -> {:ok, filename}
          _ -> nil
        end)

      _ ->
        :pending
    end
  end

  defp first_image(_body, _prompt_id), do: :pending
end
