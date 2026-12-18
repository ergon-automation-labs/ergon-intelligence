defmodule BotArmyIntelligence.Dreamer.ComfyClient do
  @moduledoc """
  Client for ComfyUI on the mini node.
  """

  @base_url "http://100.72.132.2:8188"

  @doc """
  Renders a prompt and returns the image path.
  """
  def render(prompt) do
    # For the first iteration, we use a simplified ComfyUI call.
    # In a real setup, this would send a full workflow JSON.
    # Here we simulate the trigger to the ComfyUI API.
    case post_prompt(prompt) do
      {:ok, prompt_id} ->
        poll_for_result(prompt_id)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp post_prompt(prompt) do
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

    case BotArmyIntelligence.HTTPClient.Req.post_with_opts("#{@base_url}/prompt", json: payload) do
      {:ok, %{status: 200, body: %{"prompt_id" => id}}} ->
        {:ok, id}

      {:ok, %{status: status, body: body}} ->
        {:error, "ComfyUI returned #{status}: #{inspect(body)}"}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp poll_for_result(prompt_id, attempts \\ 30) do
    if attempts <= 0 do
      {:error, :timeout}
    else
      case BotArmyIntelligence.HTTPClient.Req.get("#{@base_url}/history/#{prompt_id}") do
        {:ok, %{status: 200, body: body}} when is_map(body) ->
          case Map.get(body, prompt_id) do
            %{"outputs" => outputs} when is_list(outputs) ->
              # Extract filename from first output
              img = List.first(outputs) |> Map.get("images", []) |> List.first()

              case img do
                %{"filename" => filename} -> {:ok, "/var/lib/bot_army/comfyui/output/#{filename}"}
                _ -> poll_for_result(prompt_id, attempts - 1)
              end

            _ ->
              poll_for_result(prompt_id, attempts - 1)
          end

        _ ->
          Process.sleep(2000)
          poll_for_result(prompt_id, attempts - 1)
      end
    end
  end
end
