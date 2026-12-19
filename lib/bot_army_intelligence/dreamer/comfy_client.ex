defmodule BotArmyIntelligence.Dreamer.ComfyClient do
  @moduledoc """
  Client for ComfyUI on the mini node.
  """

  alias BotArmyIntelligence.HTTPClient

  @base_url "http://100.72.132.2:8188"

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

  defp post_prompt(http, prompt) do
    # Simplified ComfyUI prompt payload.
    # Real ComfyUI requires a graph; we assume a default 'text-to-image' graph exists.
    payload = %{
      "prompt" => %{
        "3" => %{"class_type" => "CLIPTextEncode", "inputs" => %{"text" => prompt}},
        "6" => %{
          "class_type" => "KSampler",
          "inputs" => %{
            "seed" => :rand,
            "steps" => 20,
            "cfg" => 8.0,
            "sampler_name" => "euler",
            "scheduler" => "normal",
            "denoise" => 1.0,
            "model" => ["4", 0],
            "positive" => ["3", 0],
            "negative" => ["5", 0],
            "latent_image" => ["7", 0]
          }
        },
        "4" => %{
          "class_type" => "CheckpointLoaderSimple",
          "inputs" => %{"ckpt_name" => "sdxl_base.safetensors"}
        },
        "5" => %{
          "class_type" => "CLIPTextEncode",
          "inputs" => %{"text" => "blur, low quality, distorted"}
        },
        "7" => %{
          "class_type" => "EmptyLatentImage",
          "inputs" => %{"width" => 1024, "height" => 1024, "batch_size" => 1}
        },
        "8" => %{
          "class_type" => "VAEDecode",
          "inputs" => %{"samples" => ["6", 0], "vae" => ["4", 2]}
        },
        "9" => %{"class_type" => "SaveImage", "inputs" => %{"filename_prefix" => "dream"}}
      },
      "client_id" => "dreamer"
    }

    case http.post.("#{@base_url}/prompt", json: payload) do
      {:ok, %{status: 200, body: %{"prompt_id" => id}}} ->
        {:ok, id}

      {:ok, %{status: status, body: body}} ->
        {:error, "ComfyUI returned #{status}: #{inspect(body)}"}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Renders take tens of seconds, so the history is asked once every two seconds.
  #
  # `outputs` is a map keyed by node id — `{"9": {"images": [{"filename": ...}]}}` — not a
  # list. The list clause never matched, so a finished render read as "not ready yet", and
  # because the not-ready branch did not sleep either, all thirty attempts were spent in
  # milliseconds and the dream reported `:timeout` for an image that was already on disk
  # (2026-12-19: `dream-2026121907_00001_.png` in mini's history).
  @poll_attempts 30
  @poll_interval_ms 2_000

  defp poll_for_result(http, prompt_id), do: poll_for_result(http, prompt_id, @poll_attempts)

  defp poll_for_result(_http, _prompt_id, 0), do: {:error, :timeout}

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
