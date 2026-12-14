defmodule Sixnet.Overlay.OrgEgressReducerTest do
  use ExUnit.Case, async: true

  alias Sixnet.Overlay.OrgEgressReducer

  # `occurred_at` is on every real event and this reducer reads none of it: an
  # organization's egress row carries no timestamp the stream decides. It is
  # here so the shape a reducer is handed is the shape the ledger really writes.
  defp event(kind, payload) do
    %{kind: kind, payload: payload, occurred_at: ~U[2026-08-28 10:00:00.000000Z]}
  end

  defp selected(service_id) do
    event("service_selected", %{"service_id" => service_id})
  end

  defp allowlisted(hosts) do
    event("allowlist_changed", %{"allowed_hosts" => hosts})
  end

  test "an empty stream folds to no selection and an empty allowlist" do
    state = OrgEgressReducer.reduce([])

    assert state == OrgEgressReducer.initial()
    assert state.selected_service_id == nil
    assert state.allowed_hosts == []
  end

  test "service_selected names the service this organization leaves through" do
    state = OrgEgressReducer.reduce([selected("svc-1")])

    assert state.selected_service_id == "svc-1"
  end

  test "a later selection replaces the earlier one" do
    state = OrgEgressReducer.reduce([selected("svc-1"), selected("svc-2")])

    assert state.selected_service_id == "svc-2"
  end

  test "service_selected with no service deselects" do
    # No selection means no case gets an egress reach grant: a refusal, not a
    # fallback to whatever was selected last.
    state = OrgEgressReducer.reduce([selected("svc-1"), selected(nil)])

    assert state.selected_service_id == nil
  end

  test "allowlist_changed replaces the list rather than merging into it" do
    # An allowlist that can only grow is not an allowlist. Removing a host is
    # the whole point of writing one.
    state =
      OrgEgressReducer.reduce([
        allowlisted(["api.stripe.com", "api.openai.com"]),
        allowlisted(["api.stripe.com"])
      ])

    assert state.allowed_hosts == ["api.stripe.com"]
  end

  test "an empty allowlist is a decision, not an absence" do
    state = OrgEgressReducer.reduce([allowlisted(["api.stripe.com"]), allowlisted([])])

    assert state.allowed_hosts == []
  end

  test "the selection and the allowlist are independent" do
    state =
      OrgEgressReducer.reduce([
        selected("svc-1"),
        allowlisted(["api.stripe.com"]),
        allowlisted(["api.openai.com"])
      ])

    assert state.selected_service_id == "svc-1"
    assert state.allowed_hosts == ["api.openai.com"]

    state =
      OrgEgressReducer.reduce([
        allowlisted(["api.stripe.com"]),
        selected("svc-1"),
        selected("svc-2")
      ])

    assert state.allowed_hosts == ["api.stripe.com"]
    assert state.selected_service_id == "svc-2"
  end

  test "an unrecognised kind leaves the state exactly as it was" do
    stream = [selected("svc-1"), allowlisted(["api.stripe.com"])]

    assert OrgEgressReducer.reduce(stream ++ [event("teleported", %{"to" => "mars"})]) ==
             OrgEgressReducer.reduce(stream)
  end

  test "an allowlist_changed that names no hosts folds to an empty list" do
    # The column is NOT NULL, so a payload written by a deploy that spelled the
    # key differently must fold to the empty allowlist rather than to `nil` and
    # a projection that cannot be written. Same reason the unknown kind below
    # is ignored: an older reader must survive a newer stream.
    state =
      OrgEgressReducer.reduce([allowlisted(["api.stripe.com"]), event("allowlist_changed", %{})])

    assert state.allowed_hosts == []
  end
end
