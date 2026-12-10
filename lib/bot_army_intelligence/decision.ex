defmodule BotArmyIntelligence.Decision do
  @moduledoc """
  One transport for a strategic decision: ask the LLM bot, wait for the job,
  and return the decoded decision object.

  A decision is not a chat turn. It is a targeted question with a JSON answer,
  so this module keeps the request deterministic (`temperature: 0.0`) and
  refuses a reply that is not a JSON object. **The writer is named, never
  defaulted**: `:model` in tests, otherwise `chat_partner` from the
  `DecisionPair` knob (`DECISION_PAIR`, or `DECISION_MODEL` on a plist that has
  not been re-rendered). With neither configured the call refuses by name — the
  fleet's `clef:27b-cloud` default pointed at a Clef decision model that cannot
  answer `/api/chat`, and every refusal was counted as an `:ollama` outage until
  the provider breaker opened for everyone (2026-11-27). The wire subject stays
  `llm.request.chat` because that is the only door the LLM bot serves.

  The submit and status functions are injectable so the contract can be
  asserted without a broker. `:submit` receives `(envelope, opts)` and returns
  the LLM bot's reply; `:status` receives `(job_id)` and returns one
  `llm.job.status` body.

  A model call that never answers is a named error, not a crash. The caller
  (`Sovereign`, `Analyst`) decides whether that is a refusal or a retry.
  """

  require Logger

  alias BotArmyIntelligence.Gate
  alias BotArmyIntelligence.LLMJob
  alias BotArmyLibraryRuntime.NATS.Publisher
  alias BotArmyLibraryRuntime.Timestamp

  @submit_timeout_ms 10_000
  @status_timeout_ms 30_000
  @job_budget_ms 120_000
  @max_content_bytes 32_768

  @doc """
  Request a strategic decision from the decision model.

  Options:

    * `:model` — model name; defaults to `chat_partner` from the `DecisionPair` knob
    * `:model_type` / `:provider` — optional, sent only when given. `:model_type` (light, medium,
      heavy, uncensored) without `:model` names a class and pins no model
    * `:timeout_ms` — total job budget, default `#{@job_budget_ms}`
    * `:request_id` — a caller-chosen id (tests and trace joins)
    * `:submit` / `:status` — transport functions, for tests
    * `:now` — a `DateTime` used for the envelope timestamp (tests)

  Returns `{:ok, decision_map}` or `{:error, reason}`. A non-JSON answer is
  `{:error, {:invalid_json, content}}`; it is never returned as a decision.
  """
  @spec query(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def query(prompt, opts \\ []) do
    case query_with_provenance(prompt, opts) do
      {:ok, decision, _provenance} -> {:ok, decision}
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Like `query/2`, and also returns who answered: `%{"model_used" => ..., "provider" => ...}`
  as the LLM bot reported them. `model_used` is the model that actually produced the answer,
  which can differ from the one requested (the provider chain may fall back). A reply that
  carries neither is returned with an empty provenance map, never with a guessed one.
  """
  @spec query_with_provenance(String.t(), keyword()) ::
          {:ok, map(), map()} | {:error, term()}
  def query_with_provenance(prompt, opts \\ [])

  def query_with_provenance(prompt, opts) when is_binary(prompt) and is_list(opts) do
    request_id = Keyword.get(opts, :request_id, UUID.uuid4())

    with {:ok, model} <- resolve_model(opts) do
      do_query(prompt, model, request_id, opts)
    end
  end

  def query_with_provenance(prompt, _opts), do: {:error, {:invalid, :prompt, prompt}}

  # A caller that names a class (`:model_type`) and no `:model` lets the llm proxy choose the
  # model; nothing is pinned here.
  defp resolve_model(opts) do
    case Keyword.fetch(opts, :model) do
      {:ok, model} when is_binary(model) and model != "" -> {:ok, model}
      {:ok, other} -> {:error, {:invalid, :model, other}}
      :error -> if class_only?(opts), do: {:ok, nil}, else: get_decision_model()
    end
  end

  defp class_only?(opts), do: present?(Keyword.get(opts, :model_type))

  defp present?(value), do: is_binary(value) and value != ""

  defp do_query(prompt, model, request_id, opts) do
    envelope = envelope(prompt, model, request_id, opts)
    submit = Keyword.get(opts, :submit, &submit/2)

    case submit.(envelope, opts) do
      {:ok, %{"job_id" => job_id}} when is_binary(job_id) ->
        await_job(job_id, opts)

      {:ok, %{"content" => _} = result} ->
        decode_result(result)

      {:ok, %{"ok" => true, "data" => data}} when is_map(data) ->
        {:ok, data, %{}}

      {:ok, %{"ok" => false, "error" => error}} ->
        {:error, {:model_refused, error}}

      {:ok, other} ->
        {:error, {:unexpected_reply, other}}

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    error ->
      Logger.error("[Decision] Exception during query: #{inspect(error)}")
      {:error, {:exception, Exception.message(error)}}
  catch
    kind, reason ->
      Logger.error("[Decision] #{kind} during query: #{inspect(reason)}")
      {:error, {kind, reason}}
  end

  @doc "The body of the decision request, exposed so the wire shape is assertable."
  @spec request_body(String.t(), String.t(), String.t(), keyword()) :: map()
  def request_body(prompt, model, request_id, opts \\ []) do
    base = %{
      "request_id" => request_id,
      "request_type" => "chat",
      "system" => Keyword.get(opts, :system, system_prompt()),
      "messages" => [%{"role" => "user", "content" => prompt}],
      "context_id" => "decision:#{request_id}",
      "task_id" => Keyword.get(opts, :task_id, "non-task-probe"),
      "language" => "en",
      "locale" => "en_US",
      "temperature" => 0.0,
      "max_tokens" => Keyword.get(opts, :max_tokens, 1_000)
    }

    base
    |> put_present("model", model)
    |> put_present("model_type", Keyword.get(opts, :model_type))
    |> put_present("provider", Keyword.get(opts, :provider))
  end

  defp put_present(map, key, value) do
    if present?(value), do: Map.put(map, key, value), else: map
  end

  defp envelope(prompt, model, request_id, opts) do
    payload = request_body(prompt, model, request_id, opts)

    payload
    |> Map.put("event_id", request_id)
    |> Map.put("event", "llm.request.chat")
    |> Map.put("schema_version", "1.0")
    |> Map.put("timestamp", timestamp(opts))
    |> Map.put("source", "claude_bridge")
    |> Map.put("source_node", "bridge")
    |> Map.put("triggered_by", "intelligence.decision")
    |> Map.put("payload", payload)
    |> Map.put("async", true)
  end

  defp timestamp(opts) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    Timestamp.utc_iso8601(now)
  end

  defp submit(envelope, opts) do
    timeout = Keyword.get(opts, :submit_timeout_ms, @submit_timeout_ms)
    Publisher.request("llm.request.chat", envelope, timeout_ms: timeout)
  end

  defp await_job(job_id, opts) do
    deadline =
      System.monotonic_time(:millisecond) + Keyword.get(opts, :timeout_ms, @job_budget_ms)

    poll(job_id, deadline, opts)
  end

  defp poll(job_id, deadline, opts) do
    status = Keyword.get(opts, :status, &read_status/1)

    case status.(job_id) do
      {:ok, body} ->
        case LLMJob.interpret_job_status(
               body,
               System.monotonic_time(:millisecond),
               deadline
             ) do
          {:done, result} ->
            decode_result(result)

          {:wait, ms} ->
            Process.sleep(ms)
            poll(job_id, deadline, opts)

          {:failed, reason} ->
            {:error, {:llm_job_failed, reason}}

          {:error, reason} ->
            {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp read_status(job_id) do
    Publisher.request("llm.job.status", LLMJob.status_request(job_id),
      timeout_ms: @status_timeout_ms
    )
  end

  # An llm outage is answered, not failed. When the providers are down the llm bot returns a
  # reply marked `degraded: true` whose `content` is a human sentence, not JSON:
  #
  #     "LLM providers are temporarily unavailable. I can still return partial context and
  #      deterministic checks, or you can retry in a few seconds for full model-backed output."
  #
  # Decoded, that becomes `{:invalid_json, %Jason.DecodeError{data: "LLM providers…"}}`, which
  # every caller logs as a bad answer. Measured 2026-12-10 02:22: a whole Analyst pass failed
  # this way, candidate after candidate, and reported "Generated 0 insights" — the same line a
  # genuinely quiet board produces. `scripts/analyst_pass.py` already refuses on the same
  # condition; here the decoder names it, so a caller can stop instead of spending 30 s per
  # remaining theory to learn the same thing.
  @degraded_marker "LLM providers are temporarily unavailable"

  defp decode_result(%{"content" => content} = result) when is_binary(content) do
    if degraded_reply?(result, content) do
      {:error, {:degraded_provider, result["degrade_reason"]}}
    else
      case decode_json(content) do
        {:ok, decision} -> {:ok, decision, provenance(result)}
        {:error, _reason} = error -> error
      end
    end
  end

  defp decode_result(%{"content" => content} = result) when is_map(content) do
    {:ok, content, provenance(result)}
  end

  defp decode_result(other), do: {:error, {:unexpected_reply, other}}

  # The flag is the signal; the sentence is the fallback for a reply that lost its flag.
  defp degraded_reply?(result, content) do
    result["degraded"] == true or String.starts_with?(String.trim(content), @degraded_marker)
  end

  defp provenance(result) do
    %{
      "model_used" => blank_to_nil(result["model_used"]),
      "provider" => blank_to_nil(result["provider"])
    }
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)
    |> Map.new()
  end

  defp blank_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(_value), do: nil

  @doc "Decode a model answer that may be fenced or surrounded by prose."
  @spec decode_json(String.t()) :: {:ok, map()} | {:error, term()}
  def decode_json(content) when is_binary(content) do
    if byte_size(content) > @max_content_bytes do
      {:error, {:too_large, :content, @max_content_bytes}}
    else
      content
      |> unwrap()
      |> Jason.decode()
      |> case do
        {:ok, map} when is_map(map) -> {:ok, map}
        {:ok, other} -> {:error, {:invalid_json, other}}
        {:error, reason} -> {:error, {:invalid_json, reason}}
      end
    end
  end

  defp unwrap(content) do
    trimmed = String.trim(content)

    trimmed =
      if String.starts_with?(trimmed, "```") do
        trimmed
        |> String.split("\n", parts: 2)
        |> List.last()
        |> String.replace_suffix("```", "")
        |> String.trim()
      else
        trimmed
      end

    first = :binary.match(trimmed, "{")
    last = List.last(:binary.matches(trimmed, "}"))

    case {first, last} do
      {{start, 1}, {finish, 1}} when finish > start ->
        String.slice(trimmed, start, finish - start + 1)

      _ ->
        trimmed
    end
  end

  defp system_prompt do
    "You are a deterministic decision engine. Answer with one JSON object only."
  end

  defp get_decision_model do
    case Gate.partner_model() do
      partner when is_binary(partner) and partner != "" -> {:ok, partner}
      _ -> {:error, :no_decision_model_configured}
    end
  end
end
