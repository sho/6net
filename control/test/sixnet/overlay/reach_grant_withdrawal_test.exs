defmodule Sixnet.Overlay.ReachGrantWithdrawalTest do
  use Sixnet.DataCase, async: true

  import Sixnet.AccountsFixtures
  import Sixnet.OverlayFixtures

  alias Sixnet.Ledger
  alias Sixnet.Overlay
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.ReachGrant
  alias Sixnet.Overlay.ReachGrantEvent
  alias Sixnet.Overlay.ReachGrants

  # Design §8 invariant 4: upstream revocation withdraws the path
  # **synchronously, in the same transaction**. Three decisions are upstream of
  # a path in S1 — a service is removed, a node's grant is deactivated, a node
  # is revoked — and each of them is proved here to leave no live path behind.

  @expires_at ~U[2036-08-28 10:00:00.000000Z]

  setup do
    stub_head!()

    scope = overlay_scope_fixture()

    machine = machine_fixture(%{organization: network_of(scope)})
    {server, server_grant} = granted_node(scope, "server", "hn-server", %{machine_id: machine.id})
    {laptop, laptop_grant} = granted_node(scope, "laptop", "hn-laptop", %{user_id: scope.id})

    {:ok, service} =
      Overlay.declare_service(scope, server, %{
        organization_id: scope.network_id,
        kind: :db,
        port: 5432,
        destination: "10.0.0.4:5432"
      })

    {:ok, reach} =
      Overlay.grant_reach(scope, %{
        grantee_node_id: laptop.id,
        service_id: service.id,
        basis: :db_grant,
        basis_ref: service.id,
        expires_at: @expires_at
      })

    %{
      scope: scope,
      server: server,
      server_grant: server_grant,
      laptop: laptop,
      laptop_grant: laptop_grant,
      service: service,
      reach: reach
    }
  end

  defp granted_node(scope, name, head_node_id, owner) do
    {:ok, node} =
      Overlay.enroll_node(scope, Map.merge(%{name: name, head_node_id: head_node_id}, owner))

    {:ok, grant} = Overlay.grant_address(scope, node, network_of(scope))

    {node, grant}
  end

  # The reason the last event on a path's stream carries — what an operator
  # reads to find out which decision upstream took the path away.
  defp withdrawal_reason(scope, reach) do
    ReachGrantEvent.ledger_spec()
    |> Ledger.stream(reach.id, Repo, organization_id: scope.network_id)
    |> List.last()
    |> then(fn event -> {event.kind, event.payload["reason"]} end)
  end

  test "removing a service withdraws every path to it", ctx do
    assert {:ok, _service} =
             Overlay.remove_service(ctx.scope, ctx.service, "the node stopped listening")

    assert ReachGrants.active_for_org(ctx.scope.network_id) == []
    assert Repo.get!(ReachGrant, ctx.reach.id).status == :revoked

    assert {"revoked", reason} = withdrawal_reason(ctx.scope, ctx.reach)
    assert reason =~ "the service was removed"
    assert reason =~ "the node stopped listening"
  end

  test "the withdrawal is inside the removing transaction, not after it", ctx do
    Repo.transact(fn ->
      {:ok, _service} =
        Overlay.remove_service(ctx.scope, ctx.service, "the node stopped listening")

      # No window: the path is already dead to a reader inside the same
      # transaction, so the renderer can never see a path whose reason has gone.
      assert Repo.get!(ReachGrant, ctx.reach.id).status == :revoked
      {:ok, :checked}
    end)
  end

  test "deactivating a node's grant removes its services and withdraws their paths", ctx do
    assert {:ok, grant} =
             Overlay.deactivate_address(ctx.scope, ctx.server_grant, "the server was retired")

    assert grant.status == :inactive

    assert Repo.get!(NodeService, ctx.service.id).status == :removed
    assert ReachGrants.active_for_org(ctx.scope.network_id) == []
    assert Repo.get!(ReachGrant, ctx.reach.id).status == :revoked

    assert {"revoked", reason} = withdrawal_reason(ctx.scope, ctx.reach)
    assert reason =~ "the node's grant was deactivated"
    assert reason =~ "the server was retired"
  end

  test "deactivating an address withdraws the paths the node holds as grantee", ctx do
    # The laptop hosts nothing: its grant is upstream of this path only because
    # the path's `src` is rendered from the address that grant names. Both ends
    # need a grant, so both ends withdraw one.
    assert {:ok, grant} =
             Overlay.deactivate_address(ctx.scope, ctx.laptop_grant, "the laptop was returned")

    assert grant.status == :inactive

    assert ReachGrants.active_for_org(ctx.scope.network_id) == []
    assert Repo.get!(ReachGrant, ctx.reach.id).status == :revoked

    assert {"revoked", reason} = withdrawal_reason(ctx.scope, ctx.reach)
    assert reason =~ "the node's grant was deactivated"
    assert reason =~ "the laptop was returned"
  end

  test "a deactivated address takes no path in another organization", ctx do
    # One node, two grants, both live (design §3). Returning the laptop to one
    # organization says nothing about the other.
    elsewhere = bound_to(ctx.scope, organization_fixture())

    {:ok, _server_elsewhere} =
      Overlay.grant_address(elsewhere, ctx.server, network_of(elsewhere))

    {:ok, _laptop_elsewhere} =
      Overlay.grant_address(elsewhere, ctx.laptop, network_of(elsewhere))

    {:ok, elsewhere_service} =
      Overlay.declare_service(elsewhere, ctx.server, %{
        organization_id: elsewhere.network_id,
        kind: :db,
        port: 5432,
        destination: "10.0.0.4:5432"
      })

    {:ok, elsewhere_reach} =
      Overlay.grant_reach(elsewhere, %{
        grantee_node_id: ctx.laptop.id,
        service_id: elsewhere_service.id,
        basis: :db_grant,
        basis_ref: elsewhere_service.id,
        expires_at: @expires_at
      })

    {:ok, _grant} =
      Overlay.deactivate_address(ctx.scope, ctx.laptop_grant, "the laptop was returned")

    assert Repo.get!(ReachGrant, ctx.reach.id).status == :revoked
    assert Repo.get!(ReachGrant, elsewhere_reach.id).status == :active
    assert [%ReachGrant{id: id}] = ReachGrants.active_for_org(elsewhere.network_id)
    assert id == elsewhere_reach.id
  end

  test "revoking a node withdraws the paths it is the grantee of", ctx do
    assert {:ok, _node} =
             Overlay.revoke_node(
               ctx.scope,
               ctx.laptop,
               network_of(ctx.scope),
               "the laptop was lost"
             )

    assert ReachGrants.active_for_org(ctx.scope.network_id) == []
    assert Repo.get!(ReachGrant, ctx.reach.id).status == :revoked

    assert {"revoked", reason} = withdrawal_reason(ctx.scope, ctx.reach)
    assert reason =~ "the node was revoked"
    assert reason =~ "the laptop was lost"
  end

  test "revoking a node removes the services it hosts, and their paths with them", ctx do
    assert {:ok, _node} =
             Overlay.revoke_node(
               ctx.scope,
               ctx.server,
               network_of(ctx.scope),
               "the server was seized"
             )

    assert Repo.get!(NodeService, ctx.service.id).status == :removed
    assert ReachGrants.active_for_org(ctx.scope.network_id) == []
    assert Repo.get!(ReachGrant, ctx.reach.id).status == :revoked

    assert {"revoked", reason} = withdrawal_reason(ctx.scope, ctx.reach)
    assert reason =~ "the node was revoked"
    assert reason =~ "the server was seized"
  end

  test "a second withdrawal of the same upstream decision appends nothing", ctx do
    {:ok, _service} = Overlay.remove_service(ctx.scope, ctx.service, "the node stopped listening")

    before = Ledger.stream(ReachGrantEvent.ledger_spec(), ctx.reach.id, Repo)

    {:ok, _service} =
      Overlay.remove_service(
        ctx.scope,
        Repo.get!(NodeService, ctx.service.id),
        "and it is still not listening"
      )

    # Only live paths are withdrawn: a revoked one is already the answer, and a
    # second `revoked` would say nothing the first did not.
    assert Ledger.stream(ReachGrantEvent.ledger_spec(), ctx.reach.id, Repo) == before
  end
end
