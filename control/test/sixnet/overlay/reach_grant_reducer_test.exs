defmodule Sixnet.Overlay.ReachGrantReducerTest do
  use ExUnit.Case, async: true

  alias Sixnet.Overlay.ReachGrantReducer

  # `occurred_at` is on every real event and this reducer reads none of it: a
  # reach grant's expiry is the one the granting decision chose, carried on the
  # payload, not the moment the event landed.
  defp event(kind, payload) do
    %{kind: kind, payload: payload, occurred_at: ~U[2026-08-28 10:00:00.000000Z]}
  end

  defp granted(overrides \\ %{}) do
    event(
      "granted",
      Map.merge(
        %{
          "grantee_node_id" => "n-1",
          "service_id" => "s-1",
          "organization_id" => "org-1",
          "basis" => "db_grant",
          "basis_ref" => "grant-1",
          "expires_at" => "2026-09-28T10:00:00.000000Z"
        },
        overrides
      )
    )
  end

  test "an empty stream folds to 'this path does not exist', not a crash" do
    state = ReachGrantReducer.reduce([])

    assert state == ReachGrantReducer.initial()
    assert state.status == nil
    assert state.basis == nil
    assert state.basis_ref == nil
    assert state.expires_at == nil
    assert state.grantee_node_id == nil
    assert state.service_id == nil
    assert state.organization_id == nil
  end

  test "granted opens the path, with the decision that made it and when it dies" do
    state = ReachGrantReducer.reduce([granted()])

    assert state.status == :active
    assert state.grantee_node_id == "n-1"
    assert state.service_id == "s-1"
    assert state.organization_id == "org-1"
    assert state.basis == :db_grant
    assert state.basis_ref == "grant-1"
    assert state.expires_at == ~U[2026-09-28 10:00:00.000000Z]
  end

  test "a platform default lives as long as the node's grant does" do
    state =
      ReachGrantReducer.reduce([
        granted(%{"basis" => "platform_default", "basis_ref" => nil, "expires_at" => nil})
      ])

    assert state.basis == :platform_default
    assert state.expires_at == nil
  end

  test "revoked and expired are both terminal, and they are not the same answer" do
    revoked = ReachGrantReducer.reduce([granted(), event("revoked", %{"reason" => "withdrawn"})])
    expired = ReachGrantReducer.reduce([granted(), event("expired", %{})])

    assert revoked.status == :revoked
    assert expired.status == :expired

    # An operator asking "why did this path go away" gets a different answer
    # for a withdrawal than for a lapse, and gets it off the row rather than by
    # reading the stream back.
    refute revoked.status == expired.status
  end

  test "a path granted again after a revocation returns on the new basis" do
    state =
      ReachGrantReducer.reduce([
        granted(),
        event("revoked", %{"reason" => "the db grant was withdrawn"}),
        granted(%{
          "basis" => "explicit",
          "basis_ref" => nil,
          "expires_at" => "2026-10-28T10:00:00.000000Z"
        })
      ])

    assert state.status == :active
    assert state.basis == :explicit
    assert state.basis_ref == nil
    assert state.expires_at == ~U[2026-10-28 10:00:00.000000Z]
  end

  test "the grantee, the service and the organization are decided once" do
    state =
      ReachGrantReducer.reduce([
        granted(),
        event("revoked", %{"reason" => "withdrawn"}),
        # A `granted` naming another grantee, another service or another tenant
        # is not a move: this aggregate IS one source→service path, and
        # `UNIQUE (grantee_node_id, service_id)` is the database saying the
        # same thing. Only the basis and the expiry may change.
        granted(%{
          "grantee_node_id" => "n-2",
          "service_id" => "s-2",
          "organization_id" => "org-2",
          "basis" => "explicit"
        })
      ])

    assert state.grantee_node_id == "n-1"
    assert state.service_id == "s-1"
    assert state.organization_id == "org-1"
    assert state.basis == :explicit
  end

  test "an unrecognised kind leaves the state exactly as it was" do
    assert ReachGrantReducer.reduce([granted(), event("teleported", %{"to" => "mars"})]) ==
             ReachGrantReducer.reduce([granted()])
  end

  test "a path between one person's machines carries its owner and no expiry" do
    state =
      ReachGrantReducer.reduce([
        granted(%{"basis" => "same_owner", "basis_ref" => "user-1", "expires_at" => nil})
      ])

    assert state.basis == :same_owner
    assert state.basis_ref == "user-1"
    assert state.expires_at == nil
  end

  test "an unrecognised basis VALUE is a corrupt stream, and raises" do
    assert_raise FunctionClauseError, fn ->
      ReachGrantReducer.reduce([granted(%{"basis" => "because_i_said_so"})])
    end
  end
end
