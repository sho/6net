defmodule Sixnet.Overlay.OwnerReachTest do
  @moduledoc """
  A person's machines reach each other's approved `api` and `ssh`, and nothing
  else.

  The rule is derived into `same_owner` reach grants at the two moments it can
  become true — such a service approved, a grant placed or reactivated — and
  withdrawn by the cascades that already exist. Every fixture goes through the
  context's own doors, so each row below is one a ledger's projection wrote.
  """

  use Sixnet.DataCase, async: true
  use Oban.Testing, repo: Sixnet.Repo

  import Sixnet.AccountsFixtures
  import Sixnet.OverlayFixtures

  alias Sixnet.Ledger
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Inspection
  alias Sixnet.Overlay.Kinds
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeGrantEvent
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.NodeServiceEvent
  alias Sixnet.Overlay.OwnerReach
  alias Sixnet.Overlay.ReachGrant
  alias Sixnet.Overlay.ReachGrantEvent
  alias Sixnet.Overlay.ReachGrants
  alias Sixnet.Overlay.Render
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Overlay.WorldRevision

  setup do
    stub_head!()

    scope = overlay_scope_fixture()
    gateway = gateway_fixture(scope)
    {mac, mac_grant} = user_node_fixture(scope, name: "mac")
    {ryzen, ryzen_grant} = user_node_fixture(scope, name: "ryzen")

    %{
      scope: scope,
      gateway: gateway,
      mac: mac,
      mac_grant: mac_grant,
      ryzen: ryzen,
      ryzen_grant: ryzen_grant
    }
  end

  defp declare_ssh(scope, node, port \\ 22), do: declare(scope, node, :ssh, port)

  defp declare(scope, node, kind, port) do
    {:ok, service} =
      Overlay.declare_service(scope, node, %{
        organization_id: scope.network_id,
        kind: kind,
        port: port
      })

    service
  end

  defp approve(scope, service) do
    {:ok, service} = Overlay.approve_service(scope, service, "their own machines may reach it")
    service
  end

  defp served(ctx), do: approve(ctx.scope, declare_ssh(ctx.scope, ctx.ryzen))

  defp paths_to(%NodeService{id: service_id}) do
    Repo.all(from(reach in ReachGrant, where: reach.service_id == ^service_id))
  end

  defp path(grantee_node_id, %NodeService{id: service_id}) do
    Repo.get_by(ReachGrant, grantee_node_id: grantee_node_id, service_id: service_id)
  end

  defp reach_events(%ReachGrant{id: id, organization_id: org_id}) do
    Ledger.stream(ReachGrantEvent.ledger_spec(), id, Repo, organization_id: org_id)
  end

  defp last_service_event(%NodeService{id: id, organization_id: org_id}) do
    NodeServiceEvent.ledger_spec()
    |> Ledger.stream(id, Repo, organization_id: org_id)
    |> List.last()
  end

  defp last_grant_event(%NodeGrant{id: id, organization_id: org_id}) do
    NodeGrantEvent.ledger_spec()
    |> Ledger.stream(id, Repo, organization_id: org_id)
    |> List.last()
  end

  defp reach_event_count do
    Repo.aggregate(ReachGrantEvent, :count)
  end

  describe "deriving at approval" do
    test "declared opens nothing; approved opens exactly the mac's path, caused by the approval",
         ctx do
      ssh = declare_ssh(ctx.scope, ctx.ryzen)
      assert paths_to(ssh) == []

      ssh = approve(ctx.scope, ssh)

      assert [reach] = paths_to(ssh)
      assert reach.grantee_node_id == ctx.mac.id
      assert reach.basis == :same_owner
      assert reach.basis_ref == ctx.scope.id
      assert reach.expires_at == nil
      assert reach.status == :active

      approved = last_service_event(ssh)
      assert approved.kind == "approved"
      assert [%{kind: "granted", causation_id: causation_id}] = reach_events(reach)
      assert causation_id == approved.id

      # Not the host to itself, and not the gateway.
      refute path(ctx.ryzen.id, ssh)
      refute path(ctx.gateway.node.id, ssh)
    end

    test "a node of another member, a machine node and a case node get nothing", ctx do
      teammate = user_fixture()
      organization_membership_fixture(network_of(ctx.scope), teammate, %{role: :member})
      {theirs, _grant} = granted_node_fixture(ctx.scope, %{user_id: teammate.id})
      {server, _grant} = machine_node_fixture(ctx.scope)
      {case_node, _grant} = case_node_fixture(ctx.scope)

      ssh = served(ctx)

      assert Enum.map(paths_to(ssh), & &1.grantee_node_id) == [ctx.mac.id]

      for node <- [theirs, server, case_node] do
        refute path(node.id, ssh)
      end
    end

    test "a node of the same person granted only in another organization gets nothing", ctx do
      elsewhere = bound_to(ctx.scope, organization_fixture())
      {laptop, _grant} = user_node_fixture(elsewhere)

      ssh = served(ctx)

      refute path(laptop.id, ssh)
    end

    test "a sibling whose grant here was deactivated, or whose node was revoked, gets nothing",
         ctx do
      {ended, ended_grant} = user_node_fixture(ctx.scope)
      {:ok, _grant} = Overlay.deactivate_address(ctx.scope, ended_grant, "left")

      {revoked, _grant} = user_node_fixture(ctx.scope)
      {:ok, _node} = Overlay.revoke_node(ctx.scope, revoked, network_of(ctx.scope), "lost")

      ssh = served(ctx)

      assert Enum.map(paths_to(ssh), & &1.grantee_node_id) == [ctx.mac.id]
      refute path(ended.id, ssh)
      refute path(revoked.id, ssh)
    end

    test "an approved api on a person's machine is open to their other machines", ctx do
      api = approve(ctx.scope, declare(ctx.scope, ctx.ryzen, :api, 8080))

      assert %ReachGrant{basis: :same_owner, status: :active, expires_at: nil} =
               path(ctx.mac.id, api)

      # The gateway keeps its edge to a node's own api, and gains nothing else.
      assert path(ctx.gateway.node.id, api).basis == :platform_default
    end

    test "a live, expiring path to the service is replaced by owner reach, not kept", ctx do
      api = declare(ctx.scope, ctx.ryzen, :api, 8080)
      tomorrow = DateTime.add(DateTime.utc_now(), 1, :day)

      {:ok, %ReachGrant{id: explicit_id, basis: :explicit}} =
        ReachGrants.grant_explicit(ctx.scope, ctx.mac.id, api, tomorrow)

      approve(ctx.scope, api)

      assert %ReachGrant{id: ^explicit_id, basis: :same_owner, expires_at: nil, status: :active} =
               path(ctx.mac.id, api)
    end

    test "an unbounded path covers an expiring one: the explicit grant appends nothing", ctx do
      api = approve(ctx.scope, declare(ctx.scope, ctx.ryzen, :api, 8080))
      %ReachGrant{} = owned = path(ctx.mac.id, api)
      before = reach_events(owned)

      assert {:ok, :exists} =
               ReachGrants.grant_explicit(
                 ctx.scope,
                 ctx.mac.id,
                 api,
                 DateTime.add(DateTime.utc_now(), 1, :day)
               )

      assert reach_events(owned) == before
      assert %ReachGrant{basis: :same_owner, expires_at: nil} = path(ctx.mac.id, api)
    end

    test "owner reach is exactly api, ssh and desk; the gateway exclusion exactly ssh and desk",
         _ctx do
      assert OwnerReach.kinds() == [:api, :ssh, :desk]
      assert OwnerReach.kinds() -- Kinds.for_gateway() == [:ssh, :desk]
    end

    test "another person's api or ssh is not reached from my machines", ctx do
      other = user_fixture()
      organization_membership_fixture(network_of(ctx.scope), other, %{role: :member})
      {theirs, _grant} = granted_node_fixture(ctx.scope, %{user_id: other.id}, name: "theirs")

      for {kind, port} <- [ssh: 22, api: 8080] do
        service = approve(ctx.scope, declare(ctx.scope, theirs, kind, port))

        refute path(ctx.mac.id, service)
        refute path(ctx.ryzen.id, service)
      end
    end

    test "an approved api on a server or a case node opens no same_owner path", ctx do
      {server, _grant} = machine_node_fixture(ctx.scope)
      {case_node, _grant} = case_node_fixture(ctx.scope)

      for node <- [server, case_node] do
        api = approve(ctx.scope, declare(ctx.scope, node, :api, 8080))

        assert Enum.filter(paths_to(api), &(&1.basis == :same_owner)) == []
        assert {:ok, []} = OwnerReach.for_service(ctx.scope, api, [])
      end
    end
  end

  describe "deriving at grant" do
    test "a third machine granted afterwards gets a path, caused by its granted", ctx do
      ssh = served(ctx)

      {third, third_grant} = user_node_fixture(ctx.scope)

      reach = path(third.id, ssh)
      assert %ReachGrant{status: :active, basis: :same_owner} = reach
      assert reach.basis_ref == ctx.scope.id

      granted = last_grant_event(third_grant)
      assert granted.kind == "granted"
      assert [%{causation_id: causation_id}] = reach_events(reach)
      assert causation_id == granted.id
    end

    test "a grant derives nothing toward a service that is only declared", ctx do
      ssh = declare_ssh(ctx.scope, ctx.ryzen)
      {third, _grant} = user_node_fixture(ctx.scope)

      refute path(third.id, ssh)
    end

    test "a machine node's grant derives nothing", ctx do
      ssh = served(ctx)
      {server, server_grant} = machine_node_fixture(ctx.scope)

      refute path(server.id, ssh)
      assert {:ok, []} = OwnerReach.for_grant(ctx.scope, server_grant, [])
    end
  end

  describe "withdrawal" do
    setup ctx do
      ssh = served(ctx)
      %{ssh: ssh, reach: path(ctx.mac.id, ssh)}
    end

    test "removing the service revokes the path", ctx do
      {:ok, _service} = Overlay.remove_service(ctx.scope, ctx.ssh, "withdrawn by its owner")

      assert %ReachGrant{status: :revoked} = Repo.reload!(ctx.reach)
    end

    test "deactivating the mac's grant revokes the path", ctx do
      {:ok, _grant} = Overlay.deactivate_address(ctx.scope, ctx.mac_grant, "membership ended")

      assert %ReachGrant{status: :revoked} = Repo.reload!(ctx.reach)
    end

    test "deactivating the ryzen's grant removes the service and revokes the path", ctx do
      {:ok, _grant} = Overlay.deactivate_address(ctx.scope, ctx.ryzen_grant, "membership ended")

      assert %NodeService{status: :removed} = Repo.reload!(ctx.ssh)
      assert %ReachGrant{status: :revoked} = Repo.reload!(ctx.reach)
    end

    test "revoking the mac revokes the path", ctx do
      {:ok, _node} = Overlay.revoke_node(ctx.scope, ctx.mac, network_of(ctx.scope), "lost")

      assert %ReachGrant{status: :revoked} = Repo.reload!(ctx.reach)
    end

    test "revoking the ryzen revokes the path", ctx do
      {:ok, _node} = Overlay.revoke_node(ctx.scope, ctx.ryzen, network_of(ctx.scope), "lost")

      assert %ReachGrant{status: :revoked} = Repo.reload!(ctx.reach)
    end

    test "the mac's grant reactivated reopens its path on the same stream", ctx do
      {:ok, _grant} = Overlay.deactivate_address(ctx.scope, ctx.mac_grant, "membership ended")

      {:ok, grant} = Grants.ensure(ctx.scope, ctx.mac, network_of(ctx.scope))
      assert grant.id == ctx.mac_grant.id

      reopened = path(ctx.mac.id, ctx.ssh)
      assert reopened.id == ctx.reach.id
      assert reopened.status == :active

      reactivated = last_grant_event(grant)
      assert reactivated.kind == "reactivated"

      assert [_granted, _revoked, %{kind: "granted", causation_id: causation_id}] =
               reach_events(reopened)

      assert causation_id == reactivated.id
    end

    test "the ryzen's grant reactivated does not bring back the ssh it lost", ctx do
      {:ok, _grant} = Overlay.deactivate_address(ctx.scope, ctx.ryzen_grant, "membership ended")
      {:ok, _grant} = Grants.ensure(ctx.scope, ctx.ryzen, network_of(ctx.scope))

      assert %NodeService{status: :removed} = Repo.reload!(ctx.ssh)
      assert %ReachGrant{status: :revoked} = Repo.reload!(ctx.reach)
    end
  end

  describe "idempotence" do
    test "deriving for the service twice appends nothing the second time", ctx do
      ssh = served(ctx)
      before = reach_event_count()

      assert {:ok, []} = OwnerReach.for_service(ctx.scope, ssh, [])
      assert reach_event_count() == before
    end

    test "deriving for a grant twice appends nothing the second time", ctx do
      _ssh = served(ctx)
      before = reach_event_count()

      assert {:ok, []} = OwnerReach.for_grant(ctx.scope, ctx.mac_grant, [])
      assert reach_event_count() == before
    end

    test "approving the same ssh again opens no second path", ctx do
      ssh = served(ctx)
      before = reach_event_count()

      _ssh = approve(ctx.scope, ssh)

      assert [_one] = paths_to(ssh)
      assert reach_event_count() == before
    end
  end

  describe "what the network sees" do
    test "each end's World carries the one filter between them, and nothing else is open", ctx do
      _ssh = served(ctx)

      mac_address = Render.address(Repo.preload(ctx.mac_grant, :organization))
      ryzen_address = Render.address(Repo.preload(ctx.ryzen_grant, :organization))

      expected = %{
        "src" => "#{mac_address}/128",
        "dst" => "#{ryzen_address}/128",
        "ports" => [22]
      }

      for node <- [ctx.mac, ctx.ryzen] do
        assert :ok = perform_job(RenderWorker, %{"node_id" => node.id})

        world = latest_world(node)

        between =
          Enum.filter(world["filters"], fn filter ->
            filter["src"] in ["#{mac_address}/128", "#{ryzen_address}/128"] and
              filter["dst"] in ["#{mac_address}/128", "#{ryzen_address}/128"]
          end)

        assert between == [expected]
      end

      org = network_of(ctx.scope)

      assert {:allowed, %{basis: :same_owner}} =
               Inspection.check(org, ctx.mac.id, ctx.ryzen.id, 22)

      assert {:denied, _} = Inspection.check(org, ctx.mac.id, ctx.ryzen.id, 8080)
      assert {:denied, _} = Inspection.check(org, ctx.ryzen.id, ctx.mac.id, 22)
      assert {:denied, _} = Inspection.check(org, ctx.gateway.node.id, ctx.ryzen.id, 22)
    end
  end

  defp latest_world(%Node{id: node_id}) do
    Repo.one!(
      from(world in WorldRevision,
        where: world.node_id == ^node_id,
        order_by: [desc: world.revision],
        limit: 1,
        select: world.rendered
      )
    )
  end
end
