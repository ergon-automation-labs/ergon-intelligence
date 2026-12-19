defmodule BotArmyIntelligence.DreamTest do
  use ExUnit.Case, async: true

  @moduletag :core

  alias BotArmyIntelligence.Dreamer.ComfyClient
  alias BotArmyIntelligence.LLM

  # The two shapes a dream reads from another process. Both were read wrong on 2026-12-19,
  # and both were read wrong *silently*: the gateway answered, the renderer rendered, and
  # the dream reported a different failure than the one that had happened.

  # Copied from mini's `/history/<id>`: `outputs` is keyed by node id, not a list.
  @outputs %{
    "9" => %{
      "images" => [%{"filename" => "dream_00001_.png", "subfolder" => "", "type" => "output"}]
    }
  }

  describe "LLM.request_chat/3" do
    test "reads the body the gateway sends, not the envelope it does not" do
      request = fn "llm.request.chat", _payload, _opts ->
        {:ok, %{"content" => ~s({"ok":true})}}
      end

      assert {:ok, ~s({"ok":true})} =
               LLM.request_chat("qwen4:35b-a3b-q4_K_M", "dream", request: request)
    end

    test "still reads a bridge envelope, so both transports answer one caller" do
      request = fn _, _, _ -> {:ok, %{"ok" => true, "data" => %{"content" => "hi"}}} end

      assert {:ok, "hi"} = LLM.request_chat("m", "p", request: request)
    end

    test "a degraded answer is an error, not content" do
      body = %{
        "content" => "providers are down",
        "degraded" => true,
        "degrade_reason" => ":no_providers_available"
      }

      request = fn _, _, _ -> {:ok, body} end

      assert {:error, {:llm_degraded, ":no_providers_available"}} =
               LLM.request_chat("m", "p", request: request)
    end

    test "an unknown reply is named, not read as an empty answer" do
      request = fn _, _, _ -> {:ok, %{"unexpected" => 1}} end

      assert {:error, {:unexpected_llm_reply, %{"unexpected" => 1}}} =
               LLM.request_chat("m", "p", request: request)
    end

    test "the node travels with the model name, and only when it is given" do
      request = fn _, payload, _opts ->
        send(self(), {:payload, payload})
        {:ok, %{"content" => "x"}}
      end

      LLM.request_chat("qwen4:35b-a3b-q4_K_M", "p", request: request, ollama_node: "mini")
      assert_received {:payload, %{"ollama_node" => "mini"}}

      LLM.request_chat("gemma3:1b", "p", request: request, ollama_node: nil)
      assert_received {:payload, payload}
      refute Map.has_key?(payload, "ollama_node")
    end
  end

  describe "LLM.decode_object/1" do
    test "a fenced object is read, which is what qwen4 actually answers" do
      fenced = "```json\n{\"title\": \"a dream\", \"tags\": [\"x\"]}\n```"

      assert {:ok, %{"title" => "a dream"}} = LLM.decode_object(fenced)
    end

    test "an object with prose around it is read" do
      assert {:ok, %{"title" => "t"}} =
               LLM.decode_object("Here is the dream you asked for:\n{\"title\": \"t\"}\nEnjoy.")
    end

    test "a bare object and an already-decoded map both pass through" do
      assert {:ok, %{"a" => 1}} = LLM.decode_object(~s({"a":1}))
      assert {:ok, %{"a" => 1}} = LLM.decode_object(%{"a" => 1})
    end

    test "prose with no object is named, not turned into an empty dream" do
      assert {:error, {:not_json_object, "I cannot help with that."}} =
               LLM.decode_object("I cannot help with that.")
    end

    test "a JSON array is not an object" do
      assert {:error, {:not_json_object, [1, 2]}} = LLM.decode_object("[1,2]")
    end
  end
  describe "ComfyClient.render/2" do
    test "the graph it submits is one ComfyUI can run" do
      test_pid = self()

      http = %{
        post: fn _url, opts ->
          send(test_pid, {:posted, opts[:json]})
          {:ok, %{status: 200, body: %{"prompt_id" => "p1"}}}
        end,
        get: fn _url -> {:ok, %{status: 200, body: %{"p1" => %{"outputs" => @outputs}}}} end
      }

      assert {:ok, _path} = ComfyClient.render("a dream", http: http)
      assert_received {:posted, %{"prompt" => graph}}

      # Every `["node", slot]` link names a node in the same graph. The graph that shipped
      # before this test named a checkpoint mini does not have and left SaveImage without
      # its `images` input, so ComfyUI refused the whole prompt after the dream had already
      # paid for its model turn.
      for {node, %{"inputs" => inputs}} <- graph,
          {input, [linked, _slot]} <- inputs do
        assert Map.has_key?(graph, linked),
               "node #{node}.#{input} links to #{inspect(linked)}, which is not in the graph"
      end

      assert graph["9"]["inputs"]["images"] == ["8", 0]
      assert graph["9"]["class_type"] == "SaveImage"
      assert String.ends_with?(graph["4"]["inputs"]["ckpt_name"], ".safetensors")
      assert is_integer(graph["3"]["inputs"]["seed"])
    end

    test "finds the image in a node-keyed outputs map" do
      http = %{
        post: fn _url, _opts -> {:ok, %{status: 200, body: %{"prompt_id" => "p1"}}} end,
        get: fn _url -> {:ok, %{status: 200, body: %{"p1" => %{"outputs" => @outputs}}}} end
      }

      assert {:ok, "/var/lib/bot_army/comfyui/output/dream_00001_.png"} =
               ComfyClient.render("a dream", http: http)
    end

    test "a render missing from the history is waited for, not declared done" do
      test_pid = self()

      http = %{
        post: fn _url, _opts -> {:ok, %{status: 200, body: %{"prompt_id" => "p1"}}} end,
        get: fn _url ->
          send(test_pid, :polled)
          {:ok, %{status: 200, body: %{}}}
        end
      }

      # The real wait is sixty seconds of two-second polls; this asserts the first poll
      # happens and that its answer is not mistaken for an image.
      task = Task.async(fn -> ComfyClient.render("a dream", http: http) end)
      assert_receive :polled, 1_000
      refute Task.yield(task, 100)
      Task.shutdown(task, :brutal_kill)
    end

    test "a broker that cannot be reached is named instead of polled to exhaustion" do
      http = %{
        post: fn _url, _opts -> {:ok, %{status: 200, body: %{"prompt_id" => "p1"}}} end,
        get: fn _url -> {:error, :econnrefused} end
      }

      assert {:error, {:comfyui_unreachable, :econnrefused}} =
               ComfyClient.render("a dream", http: http)
    end
  end
end
