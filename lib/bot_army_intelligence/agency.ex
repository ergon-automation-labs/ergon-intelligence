defmodule BotArmyIntelligence.Agency do
  @moduledoc """
  Governed agency: synthesis is not execution.

  A model may read, reason, propose, and draft. It may not turn its own prose
  into a write. That sentence is easy to put in a prompt and impossible to
  enforce there, so it lives here as a policy check with two entry points:

    * `authorize/2` classifies an action and, for execution, requires an
      explicit approval with an owner, a scope, and an expiry;
    * `guard/3` checks a synthesized proposal and refuses one that smuggles an
      execution action through a read-only request.

  Approval is deliberately boring: `%{"by" => "...", "scope" => ["task.update"],
  "expires_at" => "2026-11-17T16:00:00Z"}`. A ticket is optional. There is no
  "trusted model" bypass and no implicit allow-list for an agent name — the
  caller's identity is not a capability.

  This module never executes anything. It returns a verdict; the caller with
  the real NATS connection is the only thing that can perform the write.
  """

  @synthesis_actions ~w(
    read list get search query snapshot synthesize propose draft analyze plan
    check inspect explain summarize think
  )

  @execution_actions ~w(
    create update delete write append publish send execute run deploy push
    merge complete cancel ack mark assign checkout checkin restart stop start
    rollback promote swap commit mutate
  )

  alias BotArmyIntelligence.Agency.Verdict

  @decision_model BotArmyIntelligence.Decision
  @type mode :: :synthesis | :execution

  @doc "Classify an action or intent as `:synthesis`, `:execution`, or unknown."
  @spec classify(term()) :: {:ok, mode()} | {:error, {:unknown_action, term()}}
  def classify(action) when is_atom(action), do: classify(Atom.to_string(action))

  def classify(action) when is_binary(action) do
    normalized = action |> String.trim() |> String.downcase()
    token = normalized |> String.split(".") |> List.last()

    cond do
      normalized in @synthesis_actions -> {:ok, :synthesis}
      normalized in @execution_actions -> {:ok, :execution}
      token in @synthesis_actions -> {:ok, :synthesis}
      token in @execution_actions -> {:ok, :execution}
      true -> {:error, {:unknown_action, action}}
    end
  end

  def classify(action), do: {:error, {:unknown_action, action}}

  @doc """
  Verify the intent of a request using the decision model.

  While `authorize/2` handles the mechanical permissions (approval, scope),
  `verify_intent/2` asks the Sovereign Decision Model whether the action is
  strategically appropriate given the provided context.

  The answer is coerced into `BotArmyIntelligence.Agency.Verdict`: `decision` is
  always one of `approve`, `refuse`, `unclear`, and anything the model says that
  is not a verdict becomes `unclear` with its own words in `raw`. A model answer
  that describes a result ("success", "deleted_task_id") is not a verdict and
  must never be read as approval -- that happened once, for a real task.

  Returns `{:ok, verdict}` or `{:error, reason}`. A request with no action is an
  error rather than a verdict: there is nothing to verify.
  """
  @spec verify_intent(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def verify_intent(request, opts \\ []) when is_map(request) do
    action = fetch(request, :action) || fetch(request, :intent)
    model = Keyword.get(opts, :decision_model, @decision_model)
    query_opts = Keyword.delete(opts, :decision_model)

    cond do
      is_nil(action) ->
        {:error, :missing_action}

      not Code.ensure_loaded?(model) ->
        {:error, {:decision_model_unavailable, model}}

      true ->
        case model.query(Verdict.prompt(action, request), query_opts) do
          {:ok, answer} -> {:ok, Verdict.from_model_answer(answer, action)}
          {:error, reason} -> {:error, reason}
        end
    end
  end

  @doc """
  Authorize a request.

  A synthesis action is always allowed to *read*. An execution action requires
  an approval map whose scope covers the action and whose expiry is in the
  future. The `:now` option is injectable for tests.
  """
  @spec authorize(map(), keyword()) ::
          {:ok, map()} | {:refused, term()} | {:error, term()}
  def authorize(request, opts \\ [])

  def authorize(request, opts) when is_map(request) do
    action = fetch(request, :action) || fetch(request, :intent)

    with {:ok, action} <- required_action(action),
         {:ok, mode} <- classify(action) do
      case mode do
        :synthesis ->
          {:ok, %{mode: :synthesis, may_execute: false, action: to_string(action)}}

        :execution ->
          authorize_execution(request, to_string(action), opts)
      end
    else
      {:error, reason} -> {:refused, reason}
    end
  end

  def authorize(_request, _opts), do: {:refused, :malformed_request}

  defp authorize_execution(request, action, opts) do
    approval = fetch(request, :approval)
    now = Keyword.get(opts, :now, DateTime.utc_now())

    with {:ok, approval} <- require_approval(approval),
         :ok <- require_owner(approval),
         :ok <- require_scope(approval, action),
         :ok <- require_expiry(approval, now) do
      {:ok,
       %{
         mode: :execution,
         may_execute: true,
         action: action,
         approval: %{
           by: fetch(approval, :by),
           scope: fetch(approval, :scope),
           expires_at: fetch(approval, :expires_at),
           ticket: fetch(approval, :ticket)
         }
       }}
    end
  end

  defp require_approval(approval) when is_map(approval), do: {:ok, approval}
  defp require_approval(_), do: {:refused, :approval_required}

  defp require_owner(approval) do
    case fetch(approval, :by) do
      value when is_binary(value) ->
        if String.trim(value) == "", do: {:refused, :approval_owner_required}, else: :ok

      _ ->
        {:refused, :approval_owner_required}
    end
  end

  defp require_scope(approval, action) do
    token = action |> String.split(".") |> List.last()

    case fetch(approval, :scope) do
      "*" ->
        :ok

      %{} = scope ->
        if Enum.any?(scope, fn {key, value} ->
             to_string(key) in [action, token] and truthy?(value)
           end),
           do: :ok,
           else: {:refused, {:approval_scope_missing, action}}

      scopes when is_list(scopes) ->
        if "*" in scopes or action in scopes or token in scopes,
          do: :ok,
          else: {:refused, {:approval_scope_missing, action}}

      scope when is_binary(scope) ->
        if scope in ["*", action, token],
          do: :ok,
          else: {:refused, {:approval_scope_missing, action}}

      _ ->
        {:refused, :approval_scope_required}
    end
  end

  defp require_expiry(approval, now) do
    case fetch(approval, :expires_at) do
      %DateTime{} = expires_at ->
        if DateTime.compare(expires_at, now) == :gt,
          do: :ok,
          else: {:refused, :approval_expired}

      %NaiveDateTime{} = expires_at ->
        require_expiry(%{"expires_at" => DateTime.from_naive!(expires_at, "Etc/UTC")}, now)

      value when is_binary(value) ->
        case DateTime.from_iso8601(value) do
          {:ok, expires_at, _offset} ->
            if DateTime.compare(expires_at, now) == :gt,
              do: :ok,
              else: {:refused, :approval_expired}

          _ ->
            {:refused, :approval_expiry_invalid}
        end

      _ ->
        {:refused, :approval_expiry_required}
    end
  end

  @doc """
  Guard a proposal produced by a synthesis.

  In synthesis mode, any execution action in the proposal is refused. In an
  authorized execution mode, the proposal passes through unchanged.
  """
  @spec guard(map(), term(), keyword()) :: {:ok, map()} | {:refused, term()} | {:error, term()}
  def guard(request, proposal, opts \\ []) when is_map(request) do
    case authorize(request, opts) do
      {:ok, %{mode: :synthesis}} ->
        case find_execution(proposal) do
          nil ->
            {:ok, %{mode: :synthesis, executable: false, proposal: proposal}}

          action ->
            {:refused, {:synthesis_cannot_execute, action}}
        end

      {:ok, %{mode: :execution} = verdict} ->
        {:ok, Map.put(verdict, :proposal, proposal)}

      other ->
        other
    end
  end

  @doc """
  Run a synthesis function and wrap its result as non-executable.

  The function is called only for a synthesis-authorized request. Its output is
  guarded, so a model that answers a read question with an action gets a
  refusal instead of a tool call.
  """
  @spec synthesize((-> term()), map(), keyword()) ::
          {:ok, map()} | {:refused, term()} | {:error, term()}
  def synthesize(fun, request, opts \\ []) when is_function(fun, 0) do
    action = fetch(request, :action) || fetch(request, :intent)

    with {:ok, action} <- required_action(action),
         {:ok, mode} <- classify(action) do
      case mode do
        :synthesis ->
          with {:ok, %{mode: :synthesis}} <- authorize(request, opts) do
            try do
              fun.()
              |> then(&guard(request, &1, opts))
              |> case do
                {:ok, result} -> {:ok, Map.put(result, :trace_id, fetch(request, :trace_id))}
                other -> other
              end
            rescue
              e -> {:error, {:synthesis_failed, Exception.message(e)}}
            catch
              kind, reason -> {:error, {:synthesis_failed, {kind, reason}}}
            end
          end

        :execution ->
          {:refused, :synthesis_request_required}
      end
    else
      {:error, reason} -> {:refused, reason}
    end
  end

  defp find_execution(proposal) when is_map(proposal) do
    direct =
      [fetch(proposal, :action), fetch(proposal, :intent)]
      |> Enum.find_value(fn
        nil -> nil
        action -> execution_action(action)
      end)

    direct ||
      list_execution(fetch(proposal, :actions)) ||
      list_execution(fetch(proposal, :operations)) ||
      if(truthy?(fetch(proposal, :execute)), do: "execute", else: nil)
  end

  defp find_execution(proposal) when is_list(proposal) do
    Enum.find_value(proposal, &find_execution/1)
  end

  defp find_execution(_proposal), do: nil

  defp list_execution(actions) when is_list(actions) do
    Enum.find_value(actions, &execution_action/1)
  end

  defp list_execution(_), do: nil

  defp execution_action(action) when is_atom(action), do: execution_action(Atom.to_string(action))

  defp execution_action(action) when is_binary(action) do
    case classify(action) do
      {:ok, :execution} -> action
      _ -> nil
    end
  end

  defp execution_action(_), do: nil

  defp required_action(nil), do: {:error, :missing_action}

  defp required_action(action) when is_binary(action) do
    if String.trim(action) == "", do: {:error, :missing_action}, else: {:ok, action}
  end

  defp required_action(action) when is_atom(action), do: {:ok, Atom.to_string(action)}
  defp required_action(action), do: {:error, {:invalid_action, action}}

  defp truthy?(value), do: value in [true, "true", "yes", 1]

  defp fetch(map, key) do
    Map.get(map, key, Map.get(map, Atom.to_string(key)))
  end
end
