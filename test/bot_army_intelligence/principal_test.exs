defmodule BotArmyIntelligence.PrincipalTest do
  use ExUnit.Case, async: true

  @moduletag :core

  alias BotArmyIntelligence.Principal

  @secret "principal-test-secret"
  @now ~U[2026-11-17 15:00:00Z]

  test "issues a signed, payload-free envelope with the requested scope" do
    assert {:ok, view} =
             Principal.issue(
               %{
                 "sub" => "agent:pi-nexus",
                 "scopes" => ["read", "gtd.task.*"],
                 "origin" => "operator",
                 "budget" => %{"actions" => 5, "writes" => 1},
                 "nonce" => "nonce-1"
               },
               secret: @secret,
               now: @now
             )

    assert is_binary(view["token"])
    assert view["claims"]["sub"] == "agent:pi-nexus"
    assert view["claims"]["scopes"] == ["read", "gtd.task.*"]
    assert view["claims"]["budget"]["actions"] == 5
    assert view["claims"]["budget"]["writes"] == 1
    assert {:ok, expires, _offset} = DateTime.from_iso8601(view["claims"]["expires_at"])
    assert DateTime.compare(expires, DateTime.add(@now, 1, :hour)) == :eq

    assert {:ok, claims} = Principal.verify(view["token"], secret: @secret, now: @now)
    assert claims["nonce"] == "nonce-1"
    assert claims["origin"] == "operator"
    assert Principal.summary(claims)["sub"] == "agent:pi-nexus"
    refute Map.has_key?(Principal.summary(claims), "token")
  end

  test "the token names its scheme and does not carry the secret" do
    assert {:ok, view} =
             Principal.issue(%{"sub" => "agent:pi-nexus"}, secret: @secret, now: @now)

    assert String.starts_with?(view["token"], "p1.")
    refute String.contains?(view["token"], @secret)
  end

  test "a tampered or foreign token is refused" do
    assert {:ok, view} =
             Principal.issue(%{"sub" => "agent:pi-nexus"}, secret: @secret, now: @now)

    assert {:refused, :invalid_principal} =
             Principal.verify(view["token"] <> "x", secret: @secret, now: @now)

    assert {:refused, :invalid_principal} =
             Principal.verify(view["token"], secret: "another-secret", now: @now)
  end

  test "an expired principal is refused" do
    assert {:ok, view} =
             Principal.issue(%{"sub" => "agent:pi-nexus"},
               secret: @secret,
               now: @now,
               ttl_ms: 1_000
             )

    assert {:refused, :principal_expired} =
             Principal.verify(view["token"], secret: @secret, now: DateTime.add(@now, 2, :second))
  end

  test "scope matching is token-wise and a wildcard is explicit" do
    assert {:ok, view} =
             Principal.issue(
               %{"sub" => "agent:pi-nexus", "scopes" => ["gtd.task.*", "read"]},
               secret: @secret,
               now: @now
             )

    claims = view["claims"]
    assert Principal.scope?(claims, "gtd.task.list")
    assert Principal.scope?(claims, "gtd.task.update")
    assert Principal.scope?(claims, "read")
    refute Principal.scope?(claims, "gtd.project.list")
    refute Principal.scope?(claims, "deploy")

    assert {:ok, all} =
             Principal.issue(
               %{"sub" => "agent:pi-nexus", "scopes" => ["*"]},
               secret: @secret,
               now: @now
             )

    assert Principal.scope?(all["claims"], "deploy")
  end

  test "budget values are bounded rather than trusted" do
    assert {:ok, view} =
             Principal.issue(
               %{
                 "sub" => "agent:pi-nexus",
                 "budget" => %{
                   "actions" => 0,
                   "writes" => 999_999,
                   "window_ms" => 1,
                   "actions_per_trace" => 0,
                   "writes_per_trace" => 999_999
                 }
               },
               secret: @secret,
               now: @now
             )

    budget = view["claims"]["budget"]
    assert budget["actions"] == 1
    assert budget["writes"] == 10_000
    assert budget["window_ms"] == 1_000
    assert budget["actions_per_trace"] == 1
    assert budget["writes_per_trace"] == 10_000
  end

  test "an invalid subject or scope is refused" do
    assert {:refused, {:invalid_sub, 128}} =
             Principal.issue(%{"sub" => " "}, secret: @secret, now: @now)

    assert {:refused, :invalid_scope} =
             Principal.issue(
               %{"sub" => "agent:pi-nexus", "scopes" => [""]},
               secret: @secret,
               now: @now
             )

    assert {:refused, :invalid_scope} =
             Principal.issue(
               %{"sub" => "agent:pi-nexus", "scopes" => ["gtd task list"]},
               secret: @secret,
               now: @now
             )
  end

  test "an expiry in the past cannot be issued" do
    assert {:refused, :expired} =
             Principal.issue(
               %{"sub" => "agent:pi-nexus", "expires_at" => "2026-11-17T14:00:00Z"},
               secret: @secret,
               now: @now
             )
  end
end
