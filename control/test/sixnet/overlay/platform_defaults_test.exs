defmodule Sixnet.Overlay.PlatformDefaultsTest do
  @moduledoc """
  The §8 platform edges, as rows.

  The renderer reads `reach_grants` and nothing else, so the platform's own
  three edges cannot be a special case inside it — they are persisted grants
  with basis `platform_default`, like every other path.

  The gateway is not a special kind of node either — it is a node holding an
  approved service of kind `gateway`, on a machine that belongs to the platform
  organization (`Sixnet.Overlay.Network.system_org_id/0`). The kind is
  the identity; the port is on the row and is nobody's business but the
  renderer's. There is no `nodes.role` column and this does not add one.
  """

  use Sixnet.DataCase, async: true

  import Sixnet.AccountsFixtures
  import Sixnet.OverlayFixtures

  alias Sixnet.Actor
  alias Sixnet.Ledger
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeGrantEvent
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.NodeServiceEvent
  alias Sixnet.Overlay.ReachGrant
  alias Sixnet.Overlay.ReachGrantEvent

  @gateway_port 443

  setup do
    stub_head!()

    %{scope: overlay_scope_fixture()}
  end

  defp unique, do: System.unique_integer([:positive])

  defp paths(organization) do
    Repo.all(from(reach in ReachGrant, where: reach.organization_id == ^organization.id))
  end

  defp path?(paths, grantee_node_id, service_id) do
    Enum.any?(paths, &(&1.grantee_node_id == grantee_node_id and &1.service_id == service_id))
  end

  defp reach_events(reach_grant_id, organization) do
    Ledger.stream(ReachGrantEvent.ledger_spec(), reach_grant_id, Repo,
      organization_id: organization.id
    )
  end

  defp service_events(service_id, organization) do
    Ledger.stream(NodeServiceEvent.ledger_spec(), service_id, Repo,
      organization_id: organization.id
    )
  end

  # A second platform-owned node, declaring a second gateway in the same
  # organization. Everything up to the declaration succeeds; the declaration is
  # what the partial unique index refuses.
  defp second_gateway(%Actor{} = scope) do
    machine = machine_fixture(%{organization: system_org_fixture()})
    platform_scope = platform_scope(scope)

    {:ok, node} =
      Overlay.enroll_node(platform_scope, %{
        name: "gateway-#{unique()}",
        machine_id: machine.id,
        head_node_id: "hn-gw-#{unique()}"
      })

    {:ok, _grant} = Overlay.grant_address(scope, node, network_of(scope))

    Overlay.declare_service(platform_scope, node, %{
      organization_id: scope.network_id,
      kind: :gateway,
      port: 8443,
      destination: nil
    })
  end

  test "an organization with no gateway grants nothing, and that is not an error", ctx do
    {node, grant} = user_node_fixture(ctx.scope)

    assert paths(network_of(ctx.scope)) == []
    assert Grants.derive_platform_defaults(ctx.scope, grant) == {:ok, []}
    refute is_nil(node.id)
  end

  test "a node that gains an address gains its path to the gateway", ctx do
    gw = gateway_fixture(ctx.scope)

    {node, _grant} = user_node_fixture(ctx.scope)

    # No explicit derivation: enrolling into the organization is what opens it.
    assert [path] = Enum.filter(paths(network_of(ctx.scope)), &(&1.grantee_node_id == node.id))

    assert path.service_id == gw.service.id
    assert path.basis == :platform_default
    assert path.status == :active
    assert path.organization_id == ctx.scope.network_id

    # The target is a typed service on a declared port, and the port comes off
    # the row rather than deciding which row it is: the kind is the identity.
    target = Repo.get!(NodeService, path.service_id)
    assert target.kind == :gateway
    assert target.port == @gateway_port
  end

  test "the gateway gains a path to every service the node has approved", ctx do
    gw = gateway_fixture(ctx.scope)

    {node, _grant} = machine_node_fixture(ctx.scope)

    {:ok, relay} =
      Overlay.declare_service(ctx.scope, node, %{
        organization_id: ctx.scope.network_id,
        kind: :egress,
        port: 1080,
        destination: nil
      })

    # Declared is not approved: the gateway waits.
    refute path?(paths(network_of(ctx.scope)), gw.node.id, relay.id)

    {:ok, _relay} = Overlay.approve_service(ctx.scope, relay, "the relay we run")

    assert path?(paths(network_of(ctx.scope)), gw.node.id, relay.id)

    [path] =
      Enum.filter(
        paths(network_of(ctx.scope)),
        &(&1.grantee_node_id == gw.node.id and &1.service_id == relay.id)
      )

    assert path.basis == :platform_default
    assert path.status == :active

    # Invariant 3, the other half: the causation is the `approved` that opened
    # it, not merely "something".
    assert path.id
           |> reach_events(network_of(ctx.scope))
           |> List.last()
           |> Map.fetch!(:causation_id) ==
             relay.id
             |> service_events(network_of(ctx.scope))
             |> List.last()
             |> Map.fetch!(:id)
  end

  test "the gateway reaches a node's own api port once it is approved", ctx do
    gw = gateway_fixture(ctx.scope)

    {node, _grant} = user_node_fixture(ctx.scope)

    {:ok, api} =
      Overlay.declare_service(ctx.scope, node, %{
        organization_id: ctx.scope.network_id,
        kind: :api,
        port: 8443,
        destination: nil
      })

    {:ok, _api} = Overlay.approve_service(ctx.scope, api, "the node's own listener")

    assert path?(paths(network_of(ctx.scope)), gw.node.id, api.id)
  end

  test "the gateway is given no path to a person's ssh, though it still reaches their api",
       ctx do
    gw = gateway_fixture(ctx.scope)

    {node, _grant} = user_node_fixture(ctx.scope)

    {:ok, ssh} =
      Overlay.declare_service(ctx.scope, node, %{
        organization_id: ctx.scope.network_id,
        kind: :ssh,
        port: 22
      })

    {:ok, api} =
      Overlay.declare_service(ctx.scope, node, %{
        organization_id: ctx.scope.network_id,
        kind: :api,
        port: 8443
      })

    {:ok, _ssh} = Overlay.approve_service(ctx.scope, ssh, "their own machines may reach it")
    {:ok, _api} = Overlay.approve_service(ctx.scope, api, "the node's own listener")

    paths = paths(network_of(ctx.scope))
    refute path?(paths, gw.node.id, ssh.id)
    assert path?(paths, gw.node.id, api.id)
  end

  test "a platform default carries no expiry and no basis_ref", ctx do
    _gw = gateway_fixture(ctx.scope)

    {node, _grant} = user_node_fixture(ctx.scope)

    [path] = Enum.filter(paths(network_of(ctx.scope)), &(&1.grantee_node_id == node.id))

    # It lives exactly as long as the node's grant does, and it names no
    # decision to point at — the two things that make `platform_default` the
    # one basis exempt from invariant 3's expiry.
    assert is_nil(path.expires_at)
    assert is_nil(path.basis_ref)
  end

  test "the granted event names the decision that caused it", ctx do
    _gw = gateway_fixture(ctx.scope)

    {node, grant} = user_node_fixture(ctx.scope)

    [path] = Enum.filter(paths(network_of(ctx.scope)), &(&1.grantee_node_id == node.id))

    [event] = reach_events(path.id, network_of(ctx.scope))

    [granted] =
      Ledger.stream(NodeGrantEvent.ledger_spec(), grant.id, Repo,
        organization_id: ctx.scope.network_id
      )

    # Invariant 3: a grant has a basis AND a causation, and the causation is a
    # specific event — the `granted` on the node's own grant stream, which is
    # the enrolment that decided this path. "Not nil" would pass for any id at
    # all, including one from another aggregate.
    assert event.causation_id == granted.id
    assert granted.kind == "granted"
  end

  test "deriving again creates nothing and appends nothing", ctx do
    _gw = gateway_fixture(ctx.scope)

    {_node, grant} = user_node_fixture(ctx.scope)

    before = paths(network_of(ctx.scope))
    assert before != []

    assert {:ok, []} = Grants.derive_platform_defaults(ctx.scope, grant)
    assert {:ok, []} = Grants.derive_platform_defaults(ctx.scope, grant)

    assert paths(network_of(ctx.scope)) == before
    assert Repo.aggregate(ReachGrant, :count) == length(before)
  end

  test "the gateway is given no path to itself", ctx do
    gw = gateway_fixture(ctx.scope)

    refute path?(paths(network_of(ctx.scope)), gw.node.id, gw.service.id)
  end

  test "the defaults do not cross organizations", ctx do
    gw = gateway_fixture(ctx.scope)

    elsewhere = bound_to(ctx.scope, organization_fixture())

    # One node, two grants, both live (design §3) — but a gateway in only one of
    # them. The second organization has no gateway, so it gets no paths at all.
    {node, _grant} = user_node_fixture(ctx.scope)

    {:ok, _elsewhere_grant} = Overlay.grant_address(elsewhere, node, network_of(elsewhere))

    assert paths(network_of(elsewhere)) == []

    here = paths(network_of(ctx.scope))
    assert path?(here, node.id, gw.service.id)
    assert Enum.all?(here, &(&1.organization_id == ctx.scope.network_id))
  end

  test "another organization's gateway is not this organization's gateway", ctx do
    elsewhere = bound_to(ctx.scope, organization_fixture())

    # A real platform gateway, serving somebody else. This organization has none
    # of its own, so nothing here reaches it.
    _their_gateway = gateway_fixture(elsewhere)

    {_node, _grant} = user_node_fixture(ctx.scope)

    assert paths(network_of(ctx.scope)) == []
  end

  test "a node whose machine is the customer's own cannot even declare a gateway", ctx do
    # The impostor used to be caught by the deriver: a customer could declare
    # the gateway's SHAPE — an approved `api` listener on 443 — and only the
    # machine's tenancy told the two apart. Now the kind is the identity and the
    # refusal is at the door.
    {impostor, _grant} = machine_node_fixture(ctx.scope)

    assert Overlay.declare_service(ctx.scope, impostor, %{
             organization_id: ctx.scope.network_id,
             kind: :gateway,
             port: @gateway_port,
             destination: nil
           }) == {:error, :gateway_not_platform_owned}

    {_node, _grant} = user_node_fixture(ctx.scope)

    assert paths(network_of(ctx.scope)) == []
  end

  test "an organization has one gateway", ctx do
    first = gateway_fixture(ctx.scope)

    # A second platform node declaring a second gateway in the same tenant is
    # the database's refusal, not this module's: `node_services_one_gateway_per_org`.
    assert {:error, %Ecto.Changeset{} = changeset} = second_gateway(ctx.scope)

    assert "this organization already has a gateway" in errors_on(changeset).kind
    assert Repo.get!(NodeService, first.service.id).status == :approved
  end

  test "a removed gateway frees the slot for its successor", ctx do
    first = gateway_fixture(ctx.scope)

    # The index is partial — `WHERE kind = 'gateway' AND status <> 'removed'`
    # — precisely so this works. Without the predicate a gateway could be
    # replaced exactly once per organization, ever, because the `removed` row
    # stays: a node that re-advertises appends `declared` to the same stream
    # rather than opening a second one.
    {:ok, removed} = Overlay.remove_service(ctx.scope, first.service, "the gateway moved house")
    assert removed.status == :removed

    assert {:ok, second} = second_gateway(ctx.scope)
    assert second.kind == :gateway
    assert second.organization_id == ctx.scope.network_id
    assert second.id != first.service.id

    {:ok, second} = Overlay.approve_service(ctx.scope, second, "the gateway we run now")
    assert second.status == :approved

    # And the successor is the one the deriver finds: a node granted an address
    # now gets its path to the new gateway, not to the row that stayed behind.
    {node, _grant} = user_node_fixture(ctx.scope)

    assert path?(paths(network_of(ctx.scope)), node.id, second.id)
    refute path?(paths(network_of(ctx.scope)), node.id, first.service.id)

    # A third is refused again, so the slot is freed rather than abandoned.
    assert {:error, %Ecto.Changeset{} = changeset} = second_gateway(ctx.scope)
    assert "this organization already has a gateway" in errors_on(changeset).kind
  end

  test "a deactivated grant derives nothing", ctx do
    _gw = gateway_fixture(ctx.scope)

    {_node, grant} = user_node_fixture(ctx.scope)

    {:ok, deactivated} = Overlay.deactivate_address(ctx.scope, grant, "the laptop was returned")

    # Deactivation withdrew the node's paths; re-deriving must not put them back.
    assert Grants.derive_platform_defaults(ctx.scope, deactivated) == {:ok, []}
    assert Enum.all?(paths(network_of(ctx.scope)), &(&1.status == :revoked))
  end

  test "revoking the node behind a default takes the default with it", ctx do
    _gw = gateway_fixture(ctx.scope)

    {node, _grant} = user_node_fixture(ctx.scope)

    assert [_path] = Enum.filter(paths(network_of(ctx.scope)), &(&1.grantee_node_id == node.id))

    {:ok, _node} =
      Overlay.revoke_node(
        ctx.scope,
        Repo.get!(Node, node.id),
        network_of(ctx.scope),
        "the laptop was lost"
      )

    assert Enum.all?(
             Enum.filter(paths(network_of(ctx.scope)), &(&1.grantee_node_id == node.id)),
             &(&1.status == :revoked)
           )
  end
end
