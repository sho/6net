defmodule Sixnet.Overlay.NodeRevocationTest do
  @moduledoc """
  Revocation is terminal, and it is terminal in every organization at once.

  A node that has been taken away has not been taken away from one tenant. It
  holds no address anywhere afterwards, publishes nothing anywhere, is the
  grantee of no path anywhere — and nothing brings any of that back except
  enrolling a new node. The way that stays true is that every door which could
  put a revoked node back on the network refuses it: `declare/3`, `approve/3`,
  the platform deriver, and the egress selection.
  """

  use Sixnet.DataCase, async: true

  import Sixnet.AccountsFixtures
  import Sixnet.OverlayFixtures

  alias Sixnet.Overlay
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.Nodes
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.ReachGrant
  alias Sixnet.Overlay.ReachGrants

  setup do
    stub_head!()

    %{scope: overlay_scope_fixture()}
  end

  defp grants_of(node), do: Repo.all(from(grant in NodeGrant, where: grant.node_id == ^node.id))

  defp services_of(node),
    do: Repo.all(from(service in NodeService, where: service.node_id == ^node.id))

  test "active_for_user/1 lists a person's live nodes and not the revoked one", ctx do
    {live, _grant} = user_node_fixture(ctx.scope)
    {gone, _grant} = user_node_fixture(ctx.scope)

    {:ok, _revoked} =
      Overlay.revoke_node(ctx.scope, gone, network_of(ctx.scope), "decommissioned")

    assert [%Node{id: id}] = Nodes.active_for_user(ctx.scope.id)
    assert id == live.id
  end

  test "the exact scenario: enrol, publish, revoke, approve again", ctx do
    {node, grant} = machine_node_fixture(ctx.scope)

    {:ok, api} =
      Overlay.declare_service(ctx.scope, node, %{
        organization_id: ctx.scope.network_id,
        kind: :api,
        port: 24_081,
        destination: nil
      })

    {:ok, api} = Overlay.approve_service(ctx.scope, api, "the node's own listener")
    assert api.status == :approved

    {:ok, revoked} =
      Overlay.revoke_node(ctx.scope, node, network_of(ctx.scope), "the server was seized")

    assert revoked.status == :revoked

    # Approving again is refused at the door, and the door names which door:
    # the service is gone, and re-entry is declare-then-approve.
    assert Overlay.approve_service(ctx.scope, api, "let us have it back") ==
             {:error, :service_removed}

    # And re-declaring is refused too, so there is no re-entry at all while the
    # node stands revoked.
    assert Overlay.declare_service(ctx.scope, node, %{
             organization_id: ctx.scope.network_id,
             kind: :api,
             port: 24_081,
             destination: nil
           }) == {:error, :node_not_active}

    # Nothing moved: no paths, the node is still revoked, the grant is still
    # inactive, the service is still removed.
    assert ReachGrants.active_for_org(ctx.scope.network_id) == []
    assert Repo.get!(Node, node.id).status == :revoked
    assert Repo.get!(NodeGrant, grant.id).status == :inactive
    assert Repo.get!(NodeService, api.id).status == :removed
  end

  test "a revoked node holds no address in any organization", ctx do
    elsewhere = bound_to(ctx.scope, organization_fixture())

    {node, here} = machine_node_fixture(ctx.scope)
    {:ok, there} = Overlay.grant_address(elsewhere, node, network_of(elsewhere))

    assert Enum.all?(grants_of(node), &(&1.status == :active))

    {:ok, _node} =
      Overlay.revoke_node(ctx.scope, node, network_of(ctx.scope), "the laptop was lost")

    # Both, not just the one the revoking scope happened to be bound to.
    assert Repo.get!(NodeGrant, here.id).status == :inactive
    assert Repo.get!(NodeGrant, there.id).status == :inactive
    assert Enum.all?(grants_of(node), &(&1.status == :inactive))
  end

  test "a revoked node publishes nothing in any organization", ctx do
    elsewhere = bound_to(ctx.scope, organization_fixture())

    {node, _here} = machine_node_fixture(ctx.scope)
    {:ok, _there} = Overlay.grant_address(elsewhere, node, network_of(elsewhere))

    # Each tenant admits its own listener: the `:overlay` policy is a role in
    # one organization, so the same person acts twice, once bound to each.
    for scope <- [ctx.scope, elsewhere] do
      {:ok, service} =
        Overlay.declare_service(scope, node, %{
          organization_id: scope.network_id,
          kind: :db,
          port: 5432,
          destination: "10.0.0.4:5432"
        })

      {:ok, _service} = Overlay.approve_service(scope, service, "the customer's database")
    end

    assert length(services_of(node)) == 2

    {:ok, _node} =
      Overlay.revoke_node(ctx.scope, node, network_of(ctx.scope), "the server was seized")

    assert Enum.all?(services_of(node), &(&1.status == :removed))
  end

  test "a path opened against an inactive grant still dies with the node", ctx do
    {server, _server_grant} = machine_node_fixture(ctx.scope)
    {laptop, laptop_grant} = machine_node_fixture(ctx.scope)

    {:ok, service} =
      Overlay.declare_service(ctx.scope, server, %{
        organization_id: ctx.scope.network_id,
        kind: :db,
        port: 5432,
        destination: "10.0.0.4:5432"
      })

    # The laptop's grant ends, and then a path is opened to it anyway: the
    # composite foreign key asks whether the grant ROW exists, not whether it is
    # active, so this is a row the database accepts.
    {:ok, _grant} = Overlay.deactivate_address(ctx.scope, laptop_grant, "returned")

    {:ok, reach} =
      Overlay.grant_reach(ctx.scope, %{
        grantee_node_id: laptop.id,
        service_id: service.id,
        basis: :db_grant,
        basis_ref: service.id,
        expires_at: ~U[2036-08-28 10:00:00.000000Z]
      })

    assert Repo.get!(ReachGrant, reach.id).status == :active

    # Which is why revocation walks EVERY grant and not only the active ones.
    {:ok, _node} =
      Overlay.revoke_node(ctx.scope, laptop, network_of(ctx.scope), "the laptop was lost")

    assert Repo.get!(ReachGrant, reach.id).status == :revoked
  end

  test "a revoked node's grant derives no platform defaults", ctx do
    _gateway = gateway_fixture(ctx.scope)

    {node, grant} = machine_node_fixture(ctx.scope)

    # The grant is active and the gateway is there, so the deriver would open a
    # path — were the node itself not gone. The grant's own status is not the
    # question being asked here: a revoked node's grant in another organization
    # may still read `:active` until this walks to it.
    {:ok, _node} =
      Overlay.revoke_node(ctx.scope, node, network_of(ctx.scope), "the server was seized")

    assert Grants.derive_platform_defaults(ctx.scope, %{grant | status: :active}) == {:ok, []}
    assert ReachGrants.active_for_org(ctx.scope.network_id) == []
  end

  test "a revoked node is given no address in any organization, including a new one", ctx do
    elsewhere = bound_to(ctx.scope, organization_fixture())

    {node, _here} = machine_node_fixture(ctx.scope)

    {:ok, _node} =
      Overlay.revoke_node(ctx.scope, node, network_of(ctx.scope), "the laptop was lost")

    # The tenant that has never seen this node is the interesting one: nothing
    # in `elsewhere` knows the laptop was taken away, and the refusal is still
    # the node's own status rather than anything about the organization.
    assert Overlay.grant_address(elsewhere, node, network_of(elsewhere)) ==
             {:error, :node_not_active}

    assert Repo.all(
             from(grant in NodeGrant, where: grant.organization_id == ^elsewhere.network_id)
           ) ==
             []
  end

  test "a revoked node is made the grantee of no path", ctx do
    {server, _server_grant} = machine_node_fixture(ctx.scope)
    {laptop, _laptop_grant} = machine_node_fixture(ctx.scope)

    {:ok, service} =
      Overlay.declare_service(ctx.scope, server, %{
        organization_id: ctx.scope.network_id,
        kind: :db,
        port: 5432,
        destination: "10.0.0.4:5432"
      })

    {:ok, _node} =
      Overlay.revoke_node(ctx.scope, laptop, network_of(ctx.scope), "the laptop was lost")

    # The grant ROW still exists — deactivation keeps it, slots are never
    # recycled — so the composite foreign key would accept this path. The
    # node's own status is what refuses it.
    assert Overlay.grant_reach(ctx.scope, %{
             grantee_node_id: laptop.id,
             service_id: service.id,
             basis: :db_grant,
             basis_ref: service.id,
             expires_at: ~U[2036-08-28 10:00:00.000000Z]
           }) == {:error, :node_not_active}

    assert Repo.aggregate(ReachGrant, :count) == 0
  end

  test "a revoked node's relay cannot be selected as an organization's egress", ctx do
    {node, _grant} = machine_node_fixture(ctx.scope)

    {:ok, relay} =
      Overlay.declare_service(ctx.scope, node, %{
        organization_id: ctx.scope.network_id,
        kind: :egress,
        port: 1080,
        destination: nil
      })

    {:ok, relay} = Overlay.approve_service(ctx.scope, relay, "the relay we run")

    assert {:ok, egress} =
             Overlay.select_egress_service(ctx.scope, network_of(ctx.scope), relay.id)

    assert egress.selected_service_id == relay.id

    {:ok, _node} =
      Overlay.revoke_node(ctx.scope, node, network_of(ctx.scope), "the server was seized")

    # Removing the relay deselected it in the same commit…
    assert {:ok, egress} = Overlay.egress_for(ctx.scope, network_of(ctx.scope))
    assert is_nil(egress.selected_service_id)

    # …and it cannot be selected back, on the node's account as much as the
    # service's. One refusal, deliberately: see EgressSelection's moduledoc.
    assert Overlay.select_egress_service(ctx.scope, network_of(ctx.scope), relay.id) ==
             {:error, :service_not_selectable}
  end

  test "a revoked node is not rebound to a new head node id", ctx do
    {node, _grant} = machine_node_fixture(ctx.scope)

    {:ok, revoked} =
      Overlay.revoke_node(ctx.scope, node, network_of(ctx.scope), "the laptop was seized")

    # `Sixnet.Overlay.EnrollmentFlow.register/1` refuses this first, but the
    # writer holds the rule too: a second `enrolled` after `revoked` is the one
    # event that would argue a terminal node back onto the network, and the
    # struct a caller is holding may have been read before the revocation.
    assert Nodes.rebind_head(ctx.scope, node, "hn-somewhere-else") ==
             {:error, :node_not_active}

    assert Repo.get!(Node, revoked.id).head_node_id == node.head_node_id
  end
end
