defmodule SixnetAccounts.Control.VerdictTest do
  @moduledoc "The delivery table of the design, row by row."

  use ExUnit.Case, async: true

  alias SixnetAccounts.Control.Answer
  alias SixnetAccounts.Control.Verdict

  @roles [:network, :person, :removal, :closure, :share, :other]
  @facts %{
    account_active: true,
    org_closed: false,
    known: false,
    lost_answer: false,
    reconciling: false
  }

  defp decide(role, answer, facts \\ %{})

  defp decide(role, {status, body}, facts) do
    answer = Answer.read(status, if(is_binary(body), do: body, else: Jason.encode!(body)))
    Verdict.decide(role, {:ok, answer}, &(&1["id"] == "it"), Map.merge(@facts, facts))
  end

  defp decide(role, :no_answer, facts),
    do: Verdict.decide(role, {:error, :no_answer}, fn _body -> true end, Map.merge(@facts, facts))

  defp error(status, name), do: {status, %{error: name}}

  test "2xx about the record that was named is done" do
    for role <- @roles,
        status <- [200, 201],
        do: assert(decide(role, {status, %{id: "it"}}) == :done)
  end

  test "2xx that is not the control API's own answer pauses" do
    for role <- @roles,
        body <- ["<html>Sign in to the wifi</html>", "", "[]", %{}, %{id: "another"}] do
      assert {:pause, _reason} = decide(role, {200, body})
    end
  end

  test "a person who was removed there is an unexpected 404" do
    removed = {200, %{id: "it", removed_at: "2026-12-16T00:00:00Z"}}
    assert {:pause, _reason} = decide(:person, removed)
    assert decide(:person, removed, %{account_active: false}) == :refuse
    # Which is what removing one answers.
    assert decide(:removal, removed) == :done
  end

  test "no answer, 5xx and a key in use are tried again" do
    for role <- @roles do
      assert decide(role, :no_answer) == :retry
      assert decide(role, error(409, "idempotency_key_in_use")) == :retry
      for status <- [500, 502, 503, 504], do: assert(decide(role, {status, "oops"}) == :retry)

      for name <- ~w(unavailable retry head_unavailable),
          do: assert(decide(role, error(503, name)) == :retry)
    end
  end

  test "404 for a removal is already gone, unless we know it was there" do
    missing = error(404, "not_found")
    assert decide(:removal, missing) == :already_gone
    assert {:pause, _reason} = decide(:removal, missing, %{known: true})
    assert decide(:removal, missing, %{known: true, lost_answer: true}) == :already_gone
    assert decide(:removal, missing, %{known: true, reconciling: true}) == :already_gone
  end

  test "404 for a share is refused, and any other pauses while the account is active" do
    missing = error(404, "not_found")
    assert decide(:share, missing) == :refuse

    for role <- [:network, :person, :closure, :other] do
      assert {:pause, _reason} = decide(role, missing)
      assert decide(role, missing, %{account_active: false}) == :refuse
    end

    assert decide(:closure, missing, %{reconciling: true}) == :already_gone
    assert {:pause, _reason} = decide(:other, missing, %{reconciling: true})
  end

  test "a 404 that the control API did not send is never already gone" do
    for role <- @roles, body <- ["not found", %{errors: %{detail: "Not Found"}}] do
      assert {:pause, _reason} = decide(role, {404, body})
    end
  end

  test "a taken slug is replaced" do
    taken = {409, %{error: "invalid", fields: %{slug: ["has already been taken"]}}}
    assert decide(:network, taken) == :new_slug
    assert {:stop, _reason} = decide(:other, taken)
    # A slug it does not like is our mistake.
    assert {:stop, _reason} =
             decide(:network, {422, %{error: "invalid", fields: %{slug: ["has invalid format"]}}})
  end

  test "a closed network cancels, if it is closed here too" do
    closed = error(409, "network_closed")

    for role <- @roles do
      assert decide(role, closed, %{org_closed: true}) == :cancel
      assert {:stop, _reason} = decide(role, closed)
    end
  end

  test "no room waits" do
    assert decide(:network, error(409, "network_limit")) == {:wait, "network_limit"}

    for status <- [409, 503],
        do:
          assert(
            decide(:network, error(status, "prefix_space_exhausted")) ==
              {:wait, "prefix_space_exhausted"}
          )
  end

  test "what a share may be refused for is refused for a share alone" do
    for {status, name} <- [
          {409, "node_not_active"},
          {409, "port_taken"},
          {409, "service_removed"},
          {422, "kind_not_allowed"}
        ] do
      assert decide(:share, error(status, name)) == :refuse

      for role <- @roles -- [:share],
          do: assert({:stop, _reason} = decide(role, error(status, name)))
    end
  end

  test "every other refusal is our mistake and stops the lane" do
    for role <- @roles,
        {status, name} <- [
          {422, "idempotency_key_reused"},
          {422, "invalid_idempotency_key"},
          {422, "invalid"},
          {409, "no_gateway"},
          {409, "slug_fixed"},
          {400, "anything"},
          {410, "unknown_cursor"}
        ] do
      assert decide(role, error(status, name)) == {:stop, "#{status} #{name}"}
    end

    assert decide(:other, {302, ""}) == {:stop, "302 unnamed"}
  end

  test "a refused credential pauses" do
    for role <- @roles, {status, name} <- [{401, "unauthorized"}, {429, "rate_limited"}] do
      assert {:pause, _reason} = decide(role, error(status, name))
      assert {:pause, _reason} = decide(role, error(status, name), %{reconciling: true})
    end
  end
end
