defmodule BotArmyIntelligence.DreamTest do
  use ExUnit.Case, async: true

  @moduletag :core

  alias BotArmyIntelligence.Dreamer
  alias BotArmyIntelligence.Dreamer.{ImageQueue, ProposalInbox}
  alias BotArmyIntelligence.LLM

  # The shapes a dream reads from another process, and the ones it is read in. Each was read
  # wrong once, and each was read wrong *silently*: the gateway answered, the renderer
  # rendered, and the dream reported a different failure than the one that had happened.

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

  describe "ProposalInbox.file/2" do
    @proposal %{
      "proposal_id" => "dream-1797696000",
      "title" => "The Locus Ledger",
      "summary" => "Memory that cannot be refuted is not memory.",
      "priority" => "high",
      "context" => "right turns ... friction ...",
      "proposed_action" => "add a falsifier field to every claim",
      "verification" => "a claim without a falsifier is refused",
      "tags" => ["ledger"],
      "visual_prompt" => "a ledger of glass columns",
      "dream_image_job" => "dream-1797696000",
      "dream_image_state" => "queued",
      "dream_image_reason" => nil
    }

    test "the row is openable: her list filters on this category, and the id is the proposal's" do
      request = fn subject, payload, opts ->
        send(self(), {:asked, subject, payload, opts})
        {:ok, %{"ok" => true, "data" => %{"message_id" => "dream-1797696000"}}}
      end

      assert {:ok, "dream-1797696000"} = ProposalInbox.file(@proposal, request: request)
      assert_received {:asked, "inbox.message.create", row, opts}
      assert opts[:timeout_ms] == 8_000

      # `bridge.inbox.list` filters on exactly this, so the category is the contract.
      assert row["category"] == "sovereign_proposal"
      # A retried dream must not leave two copies of one proposal in her list.
      assert row["message_id"] == row["idempotency_key"]
      assert row["message_id"] == @proposal["proposal_id"]
      # Whoever executes it reads the proposal from the row, with no second lookup.
      assert row["payload"] == @proposal
      assert row["title"] == "The Locus Ledger"
      # One screen in the order she would want it.
      assert row["text"] =~ "Memory that cannot be refuted"
      assert row["text"] =~ "Proposed action: add a falsifier"
      assert row["text"] =~ "Verification: a claim without a falsifier"
    end

    test "a refusal by the inbox is named, and so is a broker that does not answer" do
      refused = fn _, _, _ -> {:ok, %{"ok" => false, "error" => "validation_error"}} end

      assert {:error, {:inbox_refused, "validation_error"}} =
               ProposalInbox.file(@proposal, request: refused)

      unreachable = fn _, _, _ -> {:error, :econnrefused} end

      assert {:error, {:inbox_unreachable, :econnrefused}} =
               ProposalInbox.file(@proposal, request: unreachable)

      surprising = fn _, _, _ -> {:ok, %{"status" => "queued"}} end

      assert {:error, {:unexpected_inbox_reply, %{"status" => "queued"}}} =
               ProposalInbox.file(@proposal, request: surprising)
    end
  end

  describe "Dreamer.deliver/2" do
    @delivered %{
      "proposal_id" => "dream-1797696000",
      "title" => "The Locus Ledger",
      "summary" => "Memory that cannot be refuted is not memory.",
      "dream_image_job" => "dream-1797696000",
      "dream_image_state" => "queued"
    }

    test "a filed dream answers with the id of the row she will open" do
      outcome = Dreamer.deliver(@delivered, file: fn _ -> {:ok, "dream-1797696000"} end)

      assert outcome["proposal_id"] == "dream-1797696000"
      # The picture is named, not delivered: the row says where it will come from.
      assert outcome["dream_image_job"] == "dream-1797696000"
      assert outcome["dream_image_state"] == "queued"

      assert outcome["inbox"] == %{
               "filed" => true,
               "message_id" => "dream-1797696000",
               "reason" => nil
             }

      # The answer is encoded as JSON for the caller, so every value must survive Jason.
      assert {:ok, _json} = Jason.encode(outcome)
    end

    # The dream is not lost when the inbox is: it goes back to the bus and the door says so.
    # A silent `{:ok, ...}` here would report a delivery that did not happen.
    test "a dream whose filing failed is still a dream, and the answer says it is unfiled" do
      outcome =
        Dreamer.deliver(@delivered, file: fn _ -> {:error, {:inbox_unreachable, :timeout}} end)

      assert outcome["title"] == "The Locus Ledger"
      assert %{"filed" => false, "message_id" => nil, "reason" => reason} = outcome["inbox"]
      assert reason =~ "inbox_unreachable"
      assert {:ok, _json} = Jason.encode(outcome)
    end
  end

  describe "ImageQueue.request/3" do
    @synthesis %{"visual_prompt" => "a city of glass towers joined by beams of light"}

    # The reply `spots.image.request` actually sends (`to_reply/1` plus `queued`), recorded from
    # the live door on 2026-12-20. A hand-built map here would let the test pass while the door
    # answered something else.
    @queued %{
      "ok" => true,
      "data" => %{
        "job_id" => "09493fe8-4cd1-43dd-9a5b-74b4dcb6cc9b",
        "job_key" => "dream-1797696000",
        "scope" => "dream",
        "status" => "pending",
        "queued" => true,
        "path" => nil,
        "bytes" => nil,
        "size" => 1024,
        "steps" => 28,
        "seed" => nil,
        "out_dir" => "staging"
      }
    }

    test "the request pins today's dream pixels, so the redirect changes none of them" do
      request = fn subject, payload, opts ->
        send(self(), {:asked, subject, payload, opts})
        {:ok, @queued}
      end

      assert {:ok, %{"job_key" => "dream-1797696000"}} =
               ImageQueue.request("dream-1797696000", @synthesis["visual_prompt"],
                 request: request
               )

      assert_received {:asked, "spots.image.request", payload, opts}
      assert opts[:timeout_ms] == 10_000

      # The numbers the inline renderer used: SDXL base, 1024, 28 steps, its negative prompt.
      assert payload["model"] == "sdxl"
      assert payload["size"] == 1024
      assert payload["steps"] == 28
      assert payload["negative"] =~ "deformed"
      # A dream image is an unnamed render, not a gallery entry: `manif` is where a picture a
      # person named goes, and `assets-sync` publishes only that folder.
      assert payload["out_dir"] == "staging"
      # One identity across two systems: the proposal id is the queue's key, so a retried
      # dream cannot queue the same picture twice and a reader needs no lookup table.
      assert payload["job_key"] == "dream-1797696000"
      assert payload["file_stem"] == "dream-1797696000"
      assert payload["scope"] == "dream"
      assert payload["metadata"]["dream_id"] == "dream-1797696000"
      assert payload["prompt"] == @synthesis["visual_prompt"]
    end

    test "a refusal by the queue is named, and so is a broker that does not answer" do
      refused = fn _, _, _ -> {:ok, %{"ok" => false, "error" => "validation_error"}} end

      assert {:error, {:queue_refused, "validation_error"}} =
               ImageQueue.request("dream-1", "x", request: refused)

      unreachable = fn _, _, _ -> {:error, :econnrefused} end

      assert {:error, {:queue_unreachable, :econnrefused}} =
               ImageQueue.request("dream-1", "x", request: unreachable)

      surprising = fn _, _, _ -> {:ok, %{"status" => "queued"}} end

      assert {:error, {:unexpected_queue_reply, %{"status" => "queued"}}} =
               ImageQueue.request("dream-1", "x", request: surprising)
    end

    test "an empty prompt is not sent: there is nothing to draw" do
      request = fn _, _, _ -> flunk("the queue should not be asked for an empty picture") end

      assert {:error, :nothing_to_render} = ImageQueue.request("dream-1", "", request: request)
    end
  end

  describe "Dreamer.request_render/3" do
    # A stub queue: the part worth testing is what the row says, not what spots does with it.
    defmodule Queued do
      def request(id, _prompt), do: {:ok, %{"job_key" => id}}
    end

    defmodule Refused do
      def request(_id, _prompt), do: {:error, {:queue_unreachable, :econnrefused}}
    end

    test "a queued picture is named by the job key, with no path claimed yet" do
      assert %{"job" => "dream-7", "state" => "queued", "reason" => nil} =
               Dreamer.request_render("dream-7", %{"visual_prompt" => "a lamp"}, Queued)
    end

    test "a refused queue does not fail the dream: the row says why there is no picture" do
      assert %{"job" => nil, "state" => "unavailable", "reason" => reason} =
               Dreamer.request_render("dream-7", %{"visual_prompt" => "a lamp"}, Refused)

      assert reason =~ "econnrefused"
    end

    # A prompt the model never wrote is not a failure of the queue, and asking it to draw
    # nothing would queue a blank render and call it a dream.
    test "a model that wrote no visual_prompt is not asked to draw one" do
      assert %{"job" => nil, "state" => "not_requested", "reason" => _} =
               Dreamer.request_render("dream-7", %{"title" => "no picture"}, Queued)
    end
  end

  describe "Dreamer.proposal/3" do
    test "carries the picture's state instead of a path that may not exist" do
      synthesis = %{
        "title" => "The Locus Ledger",
        "summary" => "Memory that cannot be refuted is not memory.",
        "priority" => "high",
        "context" => "right turns ... friction ...",
        "proposed_action" => "add a falsifier field to every claim",
        "verification" => "a claim without a falsifier is refused",
        "tags" => ["ledger"],
        "visual_prompt" => "a ledger of glass columns"
      }

      render = %{"job" => "dream-1797696000", "state" => "queued", "reason" => nil}
      proposal = Dreamer.proposal(synthesis, "dream-1797696000", render)

      assert proposal["proposal_id"] == "dream-1797696000"
      assert proposal["dream_image_job"] == "dream-1797696000"
      assert proposal["dream_image_state"] == "queued"
      assert proposal["visual_prompt"] == "a ledger of glass columns"
      refute Map.has_key?(proposal, "dream_image")
      assert {:ok, _json} = Jason.encode(proposal)
    end
  end
end
