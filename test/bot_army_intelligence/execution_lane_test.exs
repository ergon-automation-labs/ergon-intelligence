defmodule BotArmyIntelligence.ExecutionLaneTest do
  use ExUnit.Case, async: true
  @moduletag :core

  alias BotArmyIntelligence.ExecutionLane

  test "a declared execution wins over every heuristic" do
    assert ExecutionLane.resolve("local", "claude-sonnet-4-5", :anthropic, "heavy") == "local"

    assert ExecutionLane.resolve("cloud", "qwen3.5-uncensored:27B", :ollama, "uncensored") ==
             "cloud"
  end

  test "an Ollama cloud model is cloud and an ordinary Ollama model is local" do
    assert ExecutionLane.resolve(nil, "glm-5.1:cloud", :ollama, "medium") == "cloud"
    assert ExecutionLane.resolve(nil, "glm-5.1-cloud", :ollama, "medium") == "cloud"
    assert ExecutionLane.resolve(nil, "qwen3.5-uncensored:27B", :ollama, "uncensored") == "local"
  end

  test "cloud providers are cloud without a model suffix" do
    assert ExecutionLane.resolve(nil, "claude-sonnet-4-5", :anthropic, "light") == "cloud"
    assert ExecutionLane.resolve(nil, "some/model", "openrouter", nil) == "cloud"
    assert ExecutionLane.resolve(nil, "some-model", :blackbox, nil) == "cloud"
  end

  test "the requested model type is only a fallback" do
    assert ExecutionLane.resolve(nil, nil, nil, "uncensored") == "local"
    assert ExecutionLane.resolve(nil, nil, nil, "heavy") == "cloud"
    assert ExecutionLane.resolve(nil, nil, nil, "light") == "unknown"
  end

  test "a missing lane stays unknown rather than being guessed local" do
    assert ExecutionLane.resolve(nil, nil, nil, nil) == "unknown"
    assert ExecutionLane.resolve(nil, "ordinary-model", :not_a_provider, "light") == "unknown"
    assert ExecutionLane.resolve(nil, "ordinary-model", nil, nil) == "unknown"
  end

  test "lanes have different budgets, and council caps the local lane" do
    assert ExecutionLane.timeout_ms("cloud") == 45_000
    assert ExecutionLane.timeout_ms("local") == 900_000
    assert ExecutionLane.timeout_ms("unknown") == 130_000
    assert ExecutionLane.council_timeout_ms("cloud") == 45_000
    assert ExecutionLane.council_timeout_ms("local") == 300_000
  end

  test "normalisation is closed over the declared lanes" do
    assert ExecutionLane.normalize(:cloud) == "cloud"
    assert ExecutionLane.normalize(" LOCAL ") == "local"
    assert ExecutionLane.normalize("background") == nil
    assert ExecutionLane.normalize(nil) == nil
  end
end
