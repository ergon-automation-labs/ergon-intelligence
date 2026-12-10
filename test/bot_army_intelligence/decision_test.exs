defmodule BotArmyIntelligence.DecisionTest do
  use ExUnit.Case, async: true

  @moduletag :core

  alias BotArmyIntelligence.Decision

  @now ~U[2026-11-17 14:05:00Z]

  describe "query/2" do
    test "submits a chat job, polls it, and decodes the JSON answer" do
      submit = fn envelope, _opts ->
        assert envelope["event"] == "llm.request.chat"
        assert envelope["payload"]["temperature"] == 0.0
        assert envelope["payload"]["model"] == "test-model"
        {:ok, %{"job_id" => "job-1"}}
      end

      status = fn "job-1" ->
        {:ok,
         %{
           "ok" => true,
           "status" => "completed",
           "result" => %{"content" => "{\"decision\":\"KEEP\"}"}
         }}
      end

      assert {:ok, %{"decision" => "KEEP"}} =
               Decision.query("Should we keep the decree?",
                 model: "test-model",
                 submit: submit,
                 status: status,
                 now: @now
               )
    end

    test "accepts a synchronous answer without a job" do
      submit = fn _envelope, _opts ->
        {:ok, %{"content" => "```json\n{\"decision\":\"UPDATE\"}\n```"}}
      end

      assert {:ok, %{"decision" => "UPDATE"}} =
               Decision.query("question",
                 model: "test-model",
                 submit: submit,
                 status: fn _ -> :unused end
               )
    end

    test "a non-JSON answer is refused, not returned as a decision" do
      submit = fn _envelope, _opts -> {:ok, %{"content" => "KEEP"}} end

      assert {:error, {:invalid_json, _reason}} =
               Decision.query("question",
                 model: "test-model",
                 submit: submit,
                 status: fn _ -> :unused end
               )
    end

    test "a model refusal is a named refusal" do
      submit = fn _envelope, _opts -> {:ok, %{"ok" => false, "error" => "no model"}} end

      assert {:error, {:model_refused, "no model"}} =
               Decision.query("question",
                 model: "test-model",
                 submit: submit,
                 status: fn _ -> :unused end
               )
    end

    test "a submit failure is returned unchanged" do
      submit = fn _envelope, _opts -> {:error, :timeout} end

      assert {:error, :timeout} =
               Decision.query("question",
                 model: "test-model",
                 submit: submit,
                 status: fn _ -> :unused end
               )
    end

    test "a non-binary prompt is refused" do
      assert {:error, {:invalid, :prompt, nil}} = Decision.query(nil)
    end
  end

  describe "query_with_provenance/2" do
    test "reports the model that actually answered and its provider, from the job result" do
      submit = fn _envelope, _opts -> {:ok, %{"job_id" => "job-2"}} end

      status = fn "job-2" ->
        {:ok,
         %{
           "ok" => true,
           "status" => "completed",
           "result" => %{
             "content" => "{\"insight\":\"x\"}",
             "model_used" => "fallback-model",
             "provider" => "local_ollama"
           }
         }}
      end

      assert {:ok, %{"insight" => "x"}, provenance} =
               Decision.query_with_provenance("question",
                 model: "requested-model",
                 submit: submit,
                 status: status,
                 now: @now
               )

      assert provenance == %{"model_used" => "fallback-model", "provider" => "local_ollama"}
    end

    test "a reply that names no model gives empty provenance, never a guessed one" do
      submit = fn _envelope, _opts -> {:ok, %{"content" => "{\"insight\":\"y\"}"}} end

      assert {:ok, %{"insight" => "y"}, provenance} =
               Decision.query_with_provenance("question",
                 model: "test-model",
                 submit: submit,
                 status: fn _ -> :unused end
               )

      assert provenance == %{}
    end

    test "query/2 keeps its shape: the decision alone" do
      submit = fn _envelope, _opts ->
        {:ok, %{"content" => "{\"insight\":\"z\"}", "model_used" => "m", "provider" => "p"}}
      end

      assert {:ok, %{"insight" => "z"}} =
               Decision.query("question",
                 model: "test-model",
                 submit: submit,
                 status: fn _ -> :unused end
               )
    end

    # 2026-12-10 02:22: an Analyst pass logged one invalid_json per theory and then "Generated 0
    # insights", which is the line a quiet board produces. The reply carried `degraded: true`.
    test "a degraded reply is an outage, named as one, not a bad answer" do
      submit = fn _envelope, _opts -> {:ok, %{"job_id" => "job-3"}} end

      status = fn "job-3" ->
        {:ok,
         %{
           "ok" => true,
           "status" => "completed",
           "result" => %{
             "content" =>
               "LLM providers are temporarily unavailable. I can still return partial context " <>
                 "and deterministic checks, or you can retry in a few seconds for full " <>
                 "model-backed output.",
             "model_used" => "deterministic_fallback",
             "provider" => "local_fallback",
             "degraded" => true,
             "degrade_reason" => "{:queue_full, :anthropic}"
           }
         }}
      end

      assert {:error, {:degraded_provider, "{:queue_full, :anthropic}"}} =
               Decision.query_with_provenance("question",
                 model: "test-model",
                 submit: submit,
                 status: status,
                 now: @now
               )
    end

    test "the sentence alone is enough when a reply lost its degraded flag" do
      submit = fn _envelope, _opts ->
        {:ok,
         %{
           "content" =>
             "  LLM providers are temporarily unavailable. I can still return partial context"
         }}
      end

      assert {:error, {:degraded_provider, nil}} =
               Decision.query_with_provenance("question",
                 model: "test-model",
                 submit: submit,
                 status: fn _ -> :unused end
               )
    end
  end

  describe "decode_json/1" do
    test "finds an object inside prose and a fence" do
      assert {:ok, %{"decision" => "KEEP"}} =
               Decision.decode_json("Here is the answer:\n```json\n{\"decision\":\"KEEP\"}\n```")
    end

    test "refuses a JSON array" do
      assert {:error, {:invalid_json, ["KEEP"]}} = Decision.decode_json("[\"KEEP\"]")
    end

    test "refuses oversized content" do
      content = String.duplicate("a", 40_000)
      assert {:error, {:too_large, :content, 32_768}} = Decision.decode_json(content)
    end
  end

  describe "request_body/4 optional class and provider" do
    test "an existing caller's payload is unchanged" do
      body = Decision.request_body("p", "m", "rid", [])

      assert Map.keys(body) |> Enum.sort() ==
               ~w(context_id language locale max_tokens messages model request_id request_type system task_id temperature)

      assert body["model"] == "m"
      refute Map.has_key?(body, "model_type")
      refute Map.has_key?(body, "provider")
    end

    test "model_type and provider are included when given" do
      body = Decision.request_body("p", nil, "rid", model_type: "light", provider: "ollama")

      assert body["model_type"] == "light"
      assert body["provider"] == "ollama"
      assert body["temperature"] == 0.0
      refute Map.has_key?(body, "model")
    end

    test "a class-only query pins no model and needs no decision model configured" do
      submit = fn envelope, _opts ->
        refute Map.has_key?(envelope["payload"], "model")
        assert envelope["payload"]["model_type"] == "light"
        assert envelope["payload"]["provider"] == "ollama"

        {:ok,
         %{"content" => "{\"verdict\":\"nothing\"}", "model_used" => "m1", "provider" => "ollama"}}
      end

      assert {:ok, %{"verdict" => "nothing"}, %{"model_used" => "m1", "provider" => "ollama"}} =
               Decision.query_with_provenance("q",
                 model_type: "light",
                 provider: "ollama",
                 submit: submit
               )
    end
  end
end
