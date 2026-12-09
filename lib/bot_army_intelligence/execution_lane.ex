defmodule BotArmyIntelligence.ExecutionLane do
  @moduledoc """
  The lane a model call actually ran on, and the budget that lane earns.

  `model_type` is a request, not a fact. `heavy` normally routes to a cloud
  provider, but the chain can fall back; `light` and `medium` may be local. New
  replies from the LLM bot carry `execution`; older replies do not, so this
  module derives a best-effort lane from the resolved provider and model name.
  A missing answer stays `"unknown"`, never a guess of `"local"`.

  Ollama's cloud models carry a `-cloud` or `:cloud` suffix. That is a useful
  hint, not a complete rule: `anthropic`, `openrouter`, and `blackbox` are cloud
  by provider even when their model names have no suffix.

  The lane chooses a deadline, not who may answer. `model_type: "uncensored"`
  remains the local-only policy promise.
  """

  @lanes ~w(cloud local unknown)
  @cloud_providers ~w(blackbox openrouter anthropic)
  @local_providers ~w(ollama local_fallback deterministic_fallback)
  @cloud_suffixes ["-cloud", ":cloud"]
  @cloud_timeout_ms 45_000
  @local_timeout_ms 900_000
  @unknown_timeout_ms 130_000
  @council_local_timeout_ms 300_000

  @doc "Every lane this module can report."
  @spec lanes() :: [String.t()]
  def lanes, do: @lanes

  @doc "Normalise a lane from an atom, string, or nil. Unknown values are nil."
  @spec normalize(atom() | String.t() | nil) :: String.t() | nil
  def normalize(nil), do: nil
  def normalize(value) when is_atom(value), do: value |> Atom.to_string() |> normalize()

  def normalize(value) when is_binary(value) do
    case value |> String.trim() |> String.downcase() do
      lane when lane in @lanes -> lane
      _ -> nil
    end
  end

  def normalize(_value), do: nil

  @doc """
  Resolve a lane for a result.

  The LLM bot's declared `execution` wins. Otherwise the resolved provider and
  model are used, then the requested model type. The final fallback is
  `"unknown"`.
  """
  @spec resolve(String.t() | nil, String.t() | nil, atom() | String.t() | nil, String.t() | nil) ::
          String.t()
  def resolve(execution, model_used, provider, model_type) do
    normalize(execution) || classify(provider, model_used) || from_model_type(model_type) ||
      "unknown"
  end

  @doc "Classify from provider and model alone. Returns a lane or nil."
  @spec classify(atom() | String.t() | nil, String.t() | nil) :: String.t() | nil
  def classify(provider, model_used) do
    provider = provider_name(provider)

    cond do
      provider in @cloud_providers -> "cloud"
      provider in @local_providers -> if cloud_model_name?(model_used), do: "cloud", else: "local"
      cloud_model_name?(model_used) -> "cloud"
      true -> nil
    end
  end

  @doc "Derive a planned lane from the requested model type."
  @spec from_model_type(atom() | String.t() | nil) :: String.t() | nil
  def from_model_type("uncensored"), do: "local"
  def from_model_type("heavy"), do: "cloud"
  def from_model_type(type) when is_atom(type), do: type |> Atom.to_string() |> from_model_type()
  def from_model_type(_type), do: nil

  @doc "True when a model name carries Ollama's cloud marker."
  @spec cloud_model_name?(String.t() | nil) :: boolean()
  def cloud_model_name?(model) when is_binary(model) do
    Enum.any?(@cloud_suffixes, &String.ends_with?(model, &1))
  end

  def cloud_model_name?(_model), do: false

  @doc """
  Default budget for a slow-path lane.

  Cloud answers are expected in seconds; local uncensored work can take minutes.
  An absent lane keeps the historical slow-path default from `SplitBrain`.
  """
  @spec timeout_ms(String.t() | atom() | nil) :: pos_integer()
  def timeout_ms(lane) do
    case normalize(lane) do
      "cloud" -> @cloud_timeout_ms
      "local" -> @local_timeout_ms
      _ -> @unknown_timeout_ms
    end
  end

  @doc "Council seat budget. The council's wire timeout caps the local lane at 300 s."
  @spec council_timeout_ms(String.t() | atom() | nil) :: pos_integer()
  def council_timeout_ms(lane) do
    case normalize(lane) do
      "local" -> @council_local_timeout_ms
      other -> timeout_ms(other)
    end
  end

  defp provider_name(nil), do: nil
  defp provider_name(provider) when is_atom(provider), do: Atom.to_string(provider)
  defp provider_name(provider) when is_binary(provider), do: String.downcase(provider)
  defp provider_name(_provider), do: nil
end
