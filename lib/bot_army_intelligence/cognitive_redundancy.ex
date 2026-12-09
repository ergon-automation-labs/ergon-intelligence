defmodule BotArmyIntelligence.CognitiveRedundancy do
  @moduledoc """
  A council of models for high-stakes questions.

  One model can be confidently wrong. The council pattern makes that less likely
  without pretending the bridge is an oracle:

    * three seats answer the same question from different angles — strategy,
      implementation, and a skeptic looking for failure modes;
    * each seat asks the LLM bot for a different `model_type` (`heavy`,
      `medium`, `light`) rather than naming a vendor model, because the fleet's
      provider chain owns which model is available;
    * each seat carries a `lane` and the budget that lane earns: cloud answers
      get a short deadline, local uncensored work gets a long one;
    * a fourth, synthesis-only seat compares the answers and names agreements,
      disagreements, and blind spots;
    * the report keeps every seat's answer and every failure. A missing seat is
      named, never silently dropped.

  This module is *not* an execution path. It synthesizes; it does not act. The
  caller still decides what to do, and any action still goes through `Agency`
  and `Relay`.

  `run/2` accepts an injectable `:ask` function, so the council's coordination
  is testable without a provider. The default `llm_ask/2` submits an async
  `llm.request.chat` job and polls `llm.job.status`; it is the only place this
  module touches the wire.
  """

  alias BotArmyIntelligence.{CouncilVerdict, ExecutionLane}
  alias BotArmyIntelligence.LLMJob
  alias BotArmyLibraryRuntime.NATS.Publisher
  alias BotArmyLibraryRuntime.Timestamp

  @schema_version "1.0"
  @kind "intelligence.cognitive_redundancy"
  @default_seat_timeout_ms 130_000
  @max_seat_timeout_ms 300_000
  @default_job_timeout_ms 120_000
  @max_question_bytes 8_192
  @max_context_bytes 16_384
  @max_content_bytes 8_192
  @max_seats 5

  @default_seats [
    %{
      "role" => "strategy",
      "model_type" => "heavy",
      "lane" => "cloud",
      "brief" =>
        "Argue the strategic shape: what outcome matters, what constraints bind, and what you would refuse to trade away."
    },
    %{
      "role" => "implementation",
      "model_type" => "medium",
      "brief" =>
        "Name the concrete implementation: the smallest working change, the seam it belongs behind, and the first test."
    },
    %{
      "role" => "skeptic",
      "model_type" => "light",
      "brief" =>
        "Find failure modes, hidden assumptions, and blind spots. Say what would make this advice wrong."
    }
  ]

  @doc """
  Build a council plan without calling a model.

  `attrs` is a map with a required `"question"`, optional `"context"` (string or
  map), `"task_id"`, and `"stakes"`. Options: `:seats` to replace the default
  panel (max #{@max_seats}), `:now` for tests.
  """
  @spec plan(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def plan(attrs, opts \\ [])

  def plan(attrs, opts) when is_map(attrs) do
    with {:ok, question} <- question(attrs),
         {:ok, context} <- context(attrs),
         {:ok, seats} <- seats(opts) do
      plan_id = UUID.uuid4()

      {:ok,
       %{
         "schema_version" => @schema_version,
         "kind" => @kind,
         "plan_id" => plan_id,
         "as_of" => Timestamp.utc_iso8601(now(opts)),
         "question" => question,
         "context" => context,
         "task_id" => blank_to_nil(Map.get(attrs, "task_id")),
         "stakes" => blank_to_nil(Map.get(attrs, "stakes")) || "high",
         "seats" => Enum.map(seats, &seat_plan(&1, question, context)),
         "synthesis" => synthesis_plan(question, context),
         "limits" => [
           "Synthesis is advisory. Any execution still goes through Agency and Relay.",
           "At most #{@max_seats} seats; seat content is truncated to #{@max_content_bytes} bytes.",
           "A failed seat is reported by name; it is never replaced by a silent default.",
           "Cloud seats get #{ExecutionLane.timeout_ms("cloud")} ms; local seats are capped at #{@max_seat_timeout_ms} ms."
         ]
       }}
    end
  end

  def plan(_attrs, _opts), do: {:error, {:invalid, :attrs}}

  @doc """
  Run the council and return every answer plus a synthesis.

  Options:

    * `:ask` — 2-arity function `(seat, prompt) -> {:ok, content} | {:error, reason}`
      (default: `llm_ask/2`)
    * `:seat_timeout_ms` — default #{@default_seat_timeout_ms}
    * `:max_concurrency` — default 3
    * `:now` — injectable clock
  """
  @spec run(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def run(attrs, opts \\ [])

  def run(attrs, opts) when is_map(attrs) do
    with {:ok, plan} <- plan(attrs, opts),
         {:ok, ask} <- ask_fun(opts) do
      started_at = now(opts)
      timeout = seat_timeout(plan, opts)

      responses =
        plan["seats"]
        |> Task.async_stream(&ask_seat(ask, &1, plan),
          max_concurrency: max_concurrency(opts),
          timeout: timeout + 1_000,
          on_timeout: :kill_task,
          ordered: true
        )
        |> Enum.zip(plan["seats"])
        |> Enum.map(fn {result, seat} -> response(seat, result) end)

      if Enum.all?(responses, &(&1["status"] == "failed")) do
        {:error, {:council_failed, responses}}
      else
        synthesis_prompt = synthesis_prompt(plan, responses)

        synthesis =
          case ask_prompt(ask, synthesis_prompt) do
            {:ok, %{"content" => content} = answer} ->
              %{
                "status" => "ok",
                "content" => content,
                "lane" => answer["execution"] || "unknown",
                "execution" => answer["execution"],
                "model_used" => answer["model_used"],
                "provider" => answer["provider"],
                "duration_ms" => answer["duration_ms"]
              }

            {:ok, other} ->
              %{"status" => "failed", "reason" => inspect({:unexpected_answer, other})}

            {:error, reason} ->
              %{"status" => "failed", "reason" => inspect(reason)}
          end

        report = %{
          "schema_version" => @schema_version,
          "kind" => @kind,
          "plan_id" => plan["plan_id"],
          "as_of" => Timestamp.utc_iso8601(started_at),
          "question" => plan["question"],
          "stakes" => plan["stakes"],
          "task_id" => plan["task_id"],
          "responses" => responses,
          "synthesis" => synthesis,
          "blind_spots" => blind_spots(responses, synthesis),
          "counts" => %{
            "seats" => length(responses),
            "answered" => Enum.count(responses, &(&1["status"] == "ok")),
            "failed" => Enum.count(responses, &(&1["status"] == "failed"))
          },
          "limits" => plan["limits"]
        }

        {:ok, Map.put(report, "act_rule", CouncilVerdict.verdict(report))}
      end
    end
  end

  def run(_attrs, _opts), do: {:error, {:invalid, :attrs}}

  @doc """
  The default seat transport: one async `llm.request.chat` job, then
  `llm.job.status` until it finishes or the job budget expires.

  Public so a live probe can call the same path the council uses.
  """
  @spec llm_ask(map(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def llm_ask(seat, prompt, opts \\ []) when is_map(seat) and is_map(prompt) do
    request_id = UUID.uuid4()
    timeout_ms = job_timeout(prompt, opts)

    payload = %{
      "request_id" => request_id,
      "request_type" => "chat",
      "model_type" => seat["model_type"],
      "system" => prompt["system"],
      "messages" => [%{"role" => "user", "content" => prompt["user"]}],
      "context_id" => "council:#{request_id}",
      "task_id" => Map.get(prompt, "task_id") || "non-task-probe",
      "language" => "en",
      "locale" => "en_US"
    }

    envelope =
      payload
      |> Map.put("event_id", request_id)
      |> Map.put("event", "llm.request.chat")
      |> Map.put("schema_version", "1.0")
      |> Map.put("timestamp", Timestamp.utc_iso8601(DateTime.utc_now()))
      |> Map.put("source", "claude_bridge")
      |> Map.put("source_node", "bridge")
      |> Map.put("triggered_by", "bridge.nexus.intelligence.council.run")
      |> Map.put("payload", payload)
      |> Map.put("async", true)

    case Publisher.request("llm.request.chat", envelope,
           timeout_ms: LLMJob.llm_submit_timeout_ms()
         ) do
      {:ok, %{"job_id" => job_id}} ->
        with {:ok, result} <- await_job(job_id, timeout_ms) do
          {:ok, llm_answer(seat, result)}
        end

      {:ok, %{"content" => _} = result} ->
        {:ok, llm_answer(seat, result)}

      {:ok, other} ->
        {:error, {:unexpected_llm_reply, other}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "The default council panel. Exposed so docs and tests share one list."
  def default_seats, do: @default_seats

  defp await_job(job_id, timeout_ms) do
    await_job_until(job_id, System.monotonic_time(:millisecond) + timeout_ms)
  end

  defp await_job_until(job_id, deadline) do
    now = System.monotonic_time(:millisecond)

    case Publisher.request("llm.job.status", LLMJob.status_request(job_id), timeout_ms: 30_000) do
      {:ok, body} ->
        case LLMJob.interpret_job_status(body, now, deadline) do
          {:done, result} ->
            {:ok, result}

          {:wait, ms} ->
            Process.sleep(ms)
            await_job_until(job_id, deadline)

          {:failed, reason} ->
            {:error, {:llm_job_failed, reason}}

          {:error, reason} ->
            {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp llm_answer(seat, result) when is_map(result) do
    content = Map.get(result, "content") || inspect(result)

    %{
      "content" => truncate(to_string(content)),
      "model_used" => Map.get(result, "model_used"),
      "provider" => Map.get(result, "provider"),
      "execution" =>
        ExecutionLane.resolve(
          Map.get(result, "execution"),
          Map.get(result, "model_used"),
          Map.get(result, "provider"),
          seat["model_type"]
        ),
      "latency_ms" => Map.get(result, "latency_ms")
    }
  end

  # No fallback clause: `await_job/2` and the synchronous reply both hand back a decoded
  # map, and a seat that somehow answered something else crashes its own task, which
  # `Task.async_stream/3` turns into one failed seat rather than a failed council.

  # Each seat runs in its own task so one slow provider does not become the
  # council's deadline. The result carries the role even when it failed.
  defp ask_seat(ask, seat, plan) do
    prompt = %{
      "role" => seat["role"],
      "model_type" => seat["model_type"],
      "lane" => seat["lane"],
      "timeout_ms" => seat["timeout_ms"],
      "brief" => seat["brief"],
      "system" => seat["system"],
      "user" => seat["user"],
      "task_id" => plan["task_id"]
    }

    ask_prompt(ask, prompt)
  end

  defp ask_prompt(ask, prompt) do
    started = System.monotonic_time(:millisecond)

    try do
      case ask.(prompt_seat(prompt), prompt) do
        {:ok, %{"content" => content} = answer} ->
          meta = Map.take(answer, ["execution", "model_used", "provider", "latency_ms"])

          {:ok,
           Map.merge(
             %{"content" => truncate(to_string(content)), "duration_ms" => elapsed(started)},
             meta
           )}

        {:ok, content} when is_binary(content) ->
          {:ok, %{"content" => truncate(content), "duration_ms" => elapsed(started)}}

        {:error, reason} ->
          {:error, reason}

        other ->
          {:error, {:unexpected_answer, other}}
      end
    rescue
      error -> {:error, {:seat_crashed, Exception.message(error)}}
    catch
      kind, reason -> {:error, {:seat_crashed, {kind, reason}}}
    end
  end

  # `ask/2` receives both a seat description and the prompt. The seat is read
  # from the prompt so the synthesis call (which has no panel seat) still gets a
  # stable shape.
  defp prompt_seat(prompt) do
    %{
      "role" => Map.get(prompt, "role", "synthesis"),
      "model_type" => Map.get(prompt, "model_type", "light"),
      "brief" => Map.get(prompt, "brief", "")
    }
  end

  defp response(seat, {:ok, {:ok, %{"content" => content, "duration_ms" => duration} = answer}}) do
    seat_response(seat, "ok", content, nil, duration, answer)
  end

  defp response(seat, {:ok, {:error, reason}}) do
    seat_response(seat, "failed", nil, inspect(reason), nil)
  end

  defp response(seat, {:exit, reason}) do
    seat_response(seat, "failed", nil, inspect({:seat_exit, reason}), nil)
  end

  defp response(seat, other) do
    seat_response(seat, "failed", nil, inspect({:unexpected_result, other}), nil)
  end

  defp seat_response(seat, status, content, reason, duration, meta \\ %{}) do
    %{
      "role" => seat["role"],
      "model_type" => seat["model_type"],
      "lane" => meta["execution"] || seat["lane"] || "unknown",
      "execution" => meta["execution"],
      "model_used" => meta["model_used"],
      "provider" => meta["provider"],
      "latency_ms" => meta["latency_ms"],
      "status" => status,
      "content" => content,
      "reason" => reason,
      "duration_ms" => duration
    }
  end

  defp synthesis_prompt(plan, responses) do
    answers =
      responses
      |> Enum.map_join("\n\n", fn response ->
        body = response["content"] || "FAILED: #{response["reason"]}"
        "### #{response["role"]} (#{response["model_type"]}, #{response["status"]})\n#{body}"
      end)

    %{
      "role" => "synthesis",
      "model_type" => "light",
      "lane" => "unknown",
      "timeout_ms" => @default_seat_timeout_ms,
      "brief" => "Compare the seats and name agreements, disagreements, and blind spots.",
      "system" =>
        "You are the synthesis seat on a council of models. Compare the answers below. " <>
          "Name agreements, name real disagreements, and identify blind spots no seat covered. " <>
          "Do not execute anything and do not invent a consensus.",
      "user" =>
        "Question:\n#{plan["question"]}\n\nContext:\n#{plan["context"]}\n\nCouncil answers:\n#{answers}",
      "task_id" => plan["task_id"]
    }
  end

  defp blind_spots(responses, %{"status" => "failed", "reason" => reason}) do
    ["Synthesis failed: #{reason}" | failed_seats(responses)]
  end

  defp blind_spots(responses, _synthesis), do: failed_seats(responses)

  defp failed_seats(responses) do
    responses
    |> Enum.filter(&(&1["status"] == "failed"))
    |> Enum.map(&"Seat #{&1["role"]} did not answer: #{&1["reason"]}")
  end

  defp seat_plan(seat, question, context) do
    %{
      "role" => seat["role"],
      "model_type" => seat["model_type"],
      "lane" => seat["lane"],
      "timeout_ms" => seat["timeout_ms"],
      "brief" => seat["brief"],
      "system" => seat_prompt(seat),
      "user" => user_prompt(question, context)
    }
  end

  defp synthesis_plan(question, context) do
    %{
      "role" => "synthesis",
      "model_type" => "light",
      "lane" => "unknown",
      "timeout_ms" => @default_seat_timeout_ms,
      "brief" => "Compare the seats and name agreements, disagreements, and blind spots.",
      "system" =>
        "You are the synthesis seat on a council of models. Compare the answers. " <>
          "Name agreements, disagreements, and blind spots. Do not execute anything.",
      "user" => user_prompt(question, context)
    }
  end

  defp seat_prompt(seat) do
    "You are the #{seat["role"]} seat on a council of models. #{seat["brief"]} " <>
      "Answer in at most 200 words. Do not assume another seat has done your part."
  end

  defp user_prompt(question, context) do
    if blank?(context), do: question, else: "Question:\n#{question}\n\nContext:\n#{context}"
  end

  defp question(attrs) do
    case blank_to_nil(Map.get(attrs, "question") || Map.get(attrs, "query")) do
      nil ->
        {:error, {:missing, :question}}

      question when byte_size(question) > @max_question_bytes ->
        {:error, {:too_large, :question, @max_question_bytes}}

      question ->
        {:ok, question}
    end
  end

  defp context(attrs) do
    case Map.get(attrs, "context") do
      nil -> {:ok, nil}
      value -> encode_context(value)
    end
  end

  defp encode_context(value) do
    cond do
      is_binary(value) and byte_size(value) <= @max_context_bytes -> {:ok, value}
      is_binary(value) -> {:error, {:too_large, :context, @max_context_bytes}}
      is_map(value) -> value |> Jason.encode!() |> encode_context()
      true -> {:error, {:invalid, :context}}
    end
  rescue
    _ -> {:error, {:invalid, :context}}
  end

  defp seats(opts) do
    seats = Keyword.get(opts, :seats, @default_seats)

    cond do
      not is_list(seats) or seats == [] -> {:error, {:invalid, :seats}}
      length(seats) > @max_seats -> {:error, {:too_many, :seats, @max_seats}}
      true -> validate_seats(seats)
    end
  end

  defp validate_seats(seats) do
    seats
    |> Enum.reduce_while({:ok, []}, fn seat, {:ok, acc} ->
      with role when is_binary(role) <- Map.get(seat, "role"),
           model_type when is_binary(model_type) <- Map.get(seat, "model_type"),
           brief when is_binary(brief) <- Map.get(seat, "brief") do
        lane = planned_lane(seat, model_type)
        timeout_ms = planned_timeout(seat, lane)

        {:cont,
         {:ok,
          [
            %{
              "role" => role,
              "model_type" => model_type,
              "lane" => lane,
              "timeout_ms" => timeout_ms,
              "brief" => brief
            }
            | acc
          ]}}
      else
        _ -> {:halt, {:error, {:invalid_seat, seat}}}
      end
    end)
    |> case do
      {:ok, seats} -> {:ok, Enum.reverse(seats)}
      error -> error
    end
  end

  defp ask_fun(opts) do
    ask = Keyword.get(opts, :ask, &llm_ask/2)

    if is_function(ask, 2),
      do: {:ok, ask},
      else: {:error, {:invalid, :ask}}
  end

  defp planned_lane(seat, model_type) do
    ExecutionLane.normalize(Map.get(seat, "lane")) ||
      ExecutionLane.from_model_type(model_type) || "unknown"
  end

  defp planned_timeout(seat, lane) do
    case Map.get(seat, "timeout_ms") do
      ms when is_integer(ms) and ms > 0 -> ms |> max(1_000) |> min(@max_seat_timeout_ms)
      _ -> ExecutionLane.council_timeout_ms(lane)
    end
  end

  defp seat_timeout(plan, opts) do
    from_plan =
      plan["seats"]
      |> Enum.map(& &1["timeout_ms"])
      |> Enum.max(fn -> @default_seat_timeout_ms end)

    (Keyword.get(opts, :seat_timeout_ms) || from_plan)
    |> max(1_000)
    |> min(@max_seat_timeout_ms)
  end

  defp max_concurrency(opts) do
    (Keyword.get(opts, :max_concurrency) || 3)
    |> max(1)
    |> min(@max_seats)
  end

  defp now(opts) do
    case Keyword.get(opts, :now) do
      %DateTime{} = time -> time
      %NaiveDateTime{} = time -> DateTime.from_naive!(time, "Etc/UTC")
      fun when is_function(fun, 0) -> fun.()
      _ -> DateTime.utc_now()
    end
  end

  defp elapsed(started), do: System.monotonic_time(:millisecond) - started

  defp job_timeout(prompt, opts) do
    [
      Map.get(prompt, "timeout_ms"),
      Keyword.get(opts, :job_timeout_ms),
      @default_job_timeout_ms
    ]
    |> Enum.find(&positive_int?/1)
  end

  defp positive_int?(value), do: is_integer(value) and value > 0

  defp truncate(value) do
    if byte_size(value) <= @max_content_bytes do
      value
    else
      binary_part(value, 0, @max_content_bytes) <> "…"
    end
  end

  defp blank?(value), do: blank_to_nil(value) == nil

  defp blank_to_nil(nil), do: nil

  defp blank_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(value), do: value
end
