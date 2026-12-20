defmodule Sixnet.Overlay.SiteRuntimeTest do
  @moduledoc """
  The `site_runtime` service: which node it is placed on, that only the server
  places it, and that only the organization's gateway reaches it. Its calls on
  the control API are `SixnetWeb.Api.SiteRuntimeTest`'s.
  """

  use Sixnet.DataCase, async: true
  use Oban.Testing, repo: Sixnet.Repo

  import Sixnet.OverlayFixtures
  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.Ledger
  alias Sixnet.Overlay
  alias Sixnet.Overlay.ComputerNodes
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.NodeServiceEvent
  alias Sixnet.Overlay.ReachGrant
  alias Sixnet.Overlay.ReachGrants
  alias Sixnet.Overlay.Render.Store
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Overlay.Services
  alias Sixnet.Repo

  setup do
    gateway = platform!()
    Map.merge(tenant!(), %{gateway: gateway.node})
  end

  defp tenant! do
    credential = credential!()
    id = network!(credential)
    place_gateway!(credential, id)
    network = Repo.get!(Network, id)
    %{credential: credential, network: network, actor: Actor.system(:test, network_id: id)}
  end

  defp guest!(ctx, opts \\ []), do: site_computer!(ctx.credential, ctx.network.id, opts)

  defp other_node!(ctx), do: Repo.get!(Node, machine_node!(ctx.credential, ctx.network.id))

  defp place!(ctx) do
    assert {:ok, %NodeService{kind: :site_runtime, status: :approved} = service} =
             Overlay.place_site_runtime(ctx.network.id)

    service
  end

  defp events, do: Repo.aggregate(NodeServiceEvent, :count)

  defp refused!(ctx) do
    before = events()
    assert Overlay.place_site_runtime(ctx.network.id) == {:error, :starting}
    assert Overlay.site_runtime_service(ctx.network.id) == {:error, :starting}
    assert events() == before
  end

  describe "placing" do
    test "declares and approves it on the Sites computer, for the gateway, once", ctx do
      guest = guest!(ctx)
      service = place!(ctx)

      assert %{port: 7471, destination: nil} = service
      assert {service.node_id, service.organization_id} == {guest.node.id, ctx.network.id}
      assert Overlay.site_runtime_service(ctx.network.id) == {:ok, service}

      spec = NodeServiceEvent.ledger_spec()

      assert [
               %{kind: "declared", actor_kind: "system"},
               %{kind: "approved", actor_kind: "system"}
             ] = Ledger.stream(spec, service.id, Repo, organization_id: ctx.network.id)

      assert [%ReachGrant{basis: :platform_default, status: :active} = path] =
               Repo.all_by(ReachGrant, service_id: service.id)

      assert path.grantee_node_id == ctx.gateway.id

      before = events()
      assert Overlay.place_site_runtime(ctx.network.id) == {:ok, service}
      assert events() == before
    end

    test "a rebuild of its stream writes the same row", ctx do
      guest!(ctx)
      service = place!(ctx)

      assert {:ok, rebuilt} = Services.project(Repo, service.id, ctx.network.id)
      assert {rebuilt.kind, rebuilt.status, rebuilt.port} == {:site_runtime, :approved, 7471}
    end

    test "before the gateway is there, it waits for one", ctx do
      network = network!(ctx.credential)
      site_computer!(ctx.credential, network)

      assert {:ok, service} = Overlay.place_site_runtime(network)
      assert Overlay.site_runtime_service(network) == {:error, :starting}

      place_gateway!(ctx.credential, network)
      assert {:ok, %{id: id}} = Overlay.site_runtime_service(network)
      assert id == service.id
    end

    test "one that was removed is not placed again, nor taken over", ctx do
      guest = guest!(ctx)
      service = place!(ctx)
      {:ok, _removed} = Overlay.remove_service(ctx.actor, service, "withdrawn")

      assert Overlay.place_site_runtime(ctx.network.id) == {:error, :service_removed}
      assert Overlay.site_runtime_service(ctx.network.id) == {:error, :starting}
      assert Overlay.approve_service(ctx.actor, service, "again") == {:error, :service_removed}

      for kind <- [:site_runtime, :api, :desk], opts <- [[], [rekind: :listener]] do
        attrs = %{organization_id: ctx.network.id, kind: kind, port: 7471}

        assert Services.declare_or_reenter(ctx.actor, guest.node, attrs, opts) ==
                 {:error, {:port_taken, %{kind: :site_runtime}}}
      end

      # A heartbeat leaves the port as it is.
      assert {:ok, [%{id: id, status: :removed}]} =
               Services.declare_advertised(guest.node, [%{kind: "api", port: 7471}])

      assert id == service.id
    end

    test "a port another service holds, or held, is left to it", ctx do
      guest = guest!(ctx)
      attrs = %{organization_id: ctx.network.id, kind: :api, port: 7471}
      {:ok, held} = Overlay.declare_service(ctx.actor, guest.node, attrs)

      taken = {:error, {:port_taken, %{kind: :api}}}
      assert Overlay.place_site_runtime(ctx.network.id) == taken
      {:ok, _removed} = Overlay.remove_service(ctx.actor, held, "gone")
      assert Overlay.place_site_runtime(ctx.network.id) == taken
    end
  end

  describe "the node it is placed on" do
    test "is not one whose computer is an ordinary one", ctx do
      guest!(ctx, purpose: nil)
      refused!(ctx)
    end

    test "is not one on no runner, or one nobody configured", ctx do
      guest!(ctx, runner: nil)
      refused!(ctx)
      guest!(ctx, runner: "unheard-of")
      ExUnit.CaptureLog.capture_log(fn -> refused!(ctx) end)
    end

    test "is not one that joined without the computer's mark, or with another's", ctx do
      guest = guest!(ctx, mark: nil)
      refused!(ctx)
      computer_node!(ctx.network.id, guest.machine, UUIDv7.generate())
      refused!(ctx)
    end

    test "is one that has exchanged, not only registered", ctx do
      guest = guest!(ctx, state: :registered)
      refused!(ctx)
      {:ok, _exchanged} = Overlay.exchange_enrollment(ctx.actor, guest.enrollment)
      assert place!(ctx).node_id == guest.node.id
    end

    test "is the only one: two are nobody's to choose between", ctx do
      guest = guest!(ctx)
      place!(ctx)
      second = computer_node!(ctx.network.id, guest.machine, guest.computer)
      refused!(ctx)

      {:ok, _revoked} = Overlay.revoke_node(ctx.actor, second.node, ctx.network, "replaced")
      assert {:ok, %{node_id: id}} = Overlay.site_runtime_service(ctx.network.id)
      assert id == guest.node.id
    end

    test "is no longer one once its computer or machine is removed", ctx do
      for which <- [:computer, :machine] do
        guest = guest!(ctx)
        place!(ctx)
        path = "/networks/#{ctx.network.id}/subjects/#{guest[which]}"
        call!(ctx.credential, :delete, path, 200)
        refused!(ctx)
      end
    end

    test "is no longer one once it is revoked or loses its address", ctx do
      guest = guest!(ctx)
      place!(ctx)
      {:ok, _revoked} = Overlay.revoke_node(ctx.actor, guest.node, ctx.network, "stolen")
      refused!(ctx)

      guest = guest!(ctx)
      place!(ctx)
      {:ok, _ended} = Overlay.deactivate_address(ctx.actor, guest.grant, "offline")
      refused!(ctx)
    end

    test "is not one in a closed network, and is again when it reopens", ctx do
      guest!(ctx)
      service = place!(ctx)
      {:ok, _closed} = Overlay.close_network(ctx.network)
      refused!(ctx)
      {:ok, _open} = Overlay.reopen_network(ctx.network)
      assert {:ok, %{id: id}} = Overlay.site_runtime_service(ctx.network.id)
      assert id == service.id
    end

    test "is never another tenant's, whatever computer a machine says it is for", ctx do
      guest = guest!(ctx)
      other = tenant!()
      machine = UUIDv7.generate()

      call!(other.credential, :put, "/networks/#{other.network.id}/subjects/#{machine}", 200, %{
        kind: "machine",
        label: "not mine",
        computer_id: guest.computer
      })

      computer_node!(other.network.id, machine, guest.computer)

      refused!(other)
      assert {:ok, %Node{id: id}} = ComputerNodes.site_runtime(ctx.network.id)
      assert id == guest.node.id
    end

    test "is another network of the same tenant's only there", ctx do
      guest!(ctx)
      network = network!(ctx.credential)
      assert Overlay.place_site_runtime(network) == {:error, :starting}
    end
  end

  describe "nobody but the server" do
    test "declares one, on any node or port", ctx do
      guest = guest!(ctx)
      person = member!(ctx.credential, ctx.network.id)
      laptop = Repo.get!(Node, node!(ctx.network.id, %{user_id: person}))
      runtime = UUIDv7.generate()
      path = "/networks/#{ctx.network.id}/subjects/#{runtime}"
      call!(ctx.credential, :put, path, 200, %{kind: "runtime", label: "sandbox"})
      sandbox = Repo.get!(Node, node!(ctx.network.id, %{case_runtime_id: runtime}))
      before = events()

      for node <- [guest.node, other_node!(ctx), laptop, sandbox] do
        for port <- [7471, 7472], destination <- [nil, "elsewhere:443"] do
          attrs = %{
            organization_id: ctx.network.id,
            kind: :site_runtime,
            port: port,
            destination: destination
          }

          refusal = {:error, :kind_not_allowed_for_owner}
          assert Overlay.declare_service(ctx.actor, node, attrs) == refusal
          assert Overlay.put_service(ctx.actor, ctx.network, node, attrs) == refusal
        end

        assert Services.declare_advertised(node, [%{kind: "site_runtime", port: 7471}]) ==
                 {:error, {:kind_refused, %{kind: "site_runtime"}}}
      end

      owner = Actor.new("user", id: person, network_id: ctx.network.id, role: :manage)

      assert Overlay.declare_own_service(owner, laptop.id, %{kind: :site_runtime, port: 7471}) ==
               {:error, :kind_not_allowed}

      assert events() == before
    end

    test "approves one, or repurposes its port", ctx do
      guest = guest!(ctx)
      service = place!(ctx)
      assert Overlay.approve_service(ctx.actor, service, "again") == {:error, :server_only}

      for kind <- [:site_runtime, :api] do
        attrs = %{kind: kind, port: 7471, destination: nil}

        assert Overlay.put_service(ctx.actor, ctx.network, guest.node, attrs) ==
                 {:error, {:port_taken, %{kind: :site_runtime}}}
      end
    end

    test "opens a path to it, on any basis", ctx do
      guest!(ctx)
      service = place!(ctx)
      until = DateTime.add(DateTime.utc_now(), 60)
      id = UUIDv7.generate()
      other = other_node!(ctx)

      for source <- [other, ctx.gateway] do
        asked = %{service_id: service.id, grantee_node_id: source.id, basis: :explicit}

        for refused <- [
              Overlay.grant_reach(ctx.actor, Map.put(asked, :expires_at, until)),
              Overlay.open_reach(ctx.actor, ctx.network, source, service.id, until),
              ReachGrants.grant_explicit(ctx.actor, source.id, service, until),
              ReachGrants.grant_same_owner(ctx.actor, source.id, service, owner_id: id),
              ReachGrants.grant_machine_operator(ctx.actor, source.id, service, relation_id: id),
              ReachGrants.grant_egress_selection(ctx.actor, source.id, service, expires_at: until)
            ] do
          assert refused == {:error, :gateway_only}
        end
      end

      assert ReachGrants.grant_default(ctx.actor, other.id, service) == {:error, :gateway_only}
      assert ReachGrants.grant_default(ctx.actor, ctx.gateway.id, service) == {:ok, :exists}
      assert [%{status: :active}] = Repo.all_by(ReachGrant, service_id: service.id)
    end
  end

  test "the host may forward it, the gateway may lease it, and nobody else is told of it", ctx do
    guest = guest!(ctx)
    other = other_node!(ctx)
    service = place!(ctx)

    for node <- [guest.node, ctx.gateway, other],
        do: assert(:ok = perform_job(RenderWorker, %{"node_id" => node.id}))

    address = grant_address_string(guest.grant)
    config = &Store.latest_config(&1.id).rendered
    entry = %{"id" => service.id, "kind" => "site_runtime", "port" => 7471, "address" => address}

    assert [hosted] = config.(guest.node)["services"]
    assert Map.take(hosted, Map.keys(entry)) == entry
    assert hosted["forwardable"] == true

    assert [leased] = Enum.filter(config.(ctx.gateway)["leasable"], &(&1["port"] == 7471))
    assert Map.take(leased, Map.keys(entry)) == entry
    refute Map.has_key?(leased, "forwardable")

    assert {config.(other)["services"], config.(other)["leasable"]} == {[], []}

    filters = fn node ->
      Enum.filter(Store.latest_world(node.id).rendered["filters"], &(7471 in &1["ports"]))
    end

    {:ok, %{address: gateway}} = Overlay.gateway_endpoint(ctx.network.id)

    assert filters.(guest.node) ==
             [%{"src" => gateway <> "/128", "dst" => address <> "/128", "ports" => [7471]}]

    assert filters.(ctx.gateway) == filters.(guest.node)
    assert filters.(other) == []
  end

  describe "when the gateway returns" do
    test "deriving the defaults opens the revoked path again", ctx do
      guest = guest!(ctx)
      service = place!(ctx)
      path = Repo.get_by!(ReachGrant, service_id: service.id)
      {:ok, _revoked} = Overlay.revoke_reach(ctx.actor, path, "cut")

      # Placing is not a way to open it: the service stands, so nothing is written.
      assert Overlay.place_site_runtime(ctx.network.id) == {:ok, service}
      assert Overlay.site_runtime_service(ctx.network.id) == {:error, :starting}

      assert {:ok, opened} = Grants.derive_platform_defaults(ctx.actor, guest.grant)
      assert path.id in Enum.map(opened, & &1.id)
      assert Repo.reload!(path).status == :active
      assert Overlay.site_runtime_service(ctx.network.id) == {:ok, service}
    end

    test "its path opens again once its address and its listener are back", ctx do
      guest!(ctx)
      service = place!(ctx)
      path = Repo.get_by!(ReachGrant, service_id: service.id)
      listener = Grants.gateway_service(ctx.network.id)

      {:ok, _ended} =
        Overlay.NodeGrant
        |> Repo.get_by!(node_id: ctx.gateway.id, organization_id: ctx.network.id)
        |> then(&Grants.deactivate(ctx.actor, &1, "offline"))

      assert Repo.reload!(path).status == :revoked
      assert Overlay.site_runtime_service(ctx.network.id) == {:error, :starting}

      {:ok, _grant} = Grants.ensure(ctx.actor, ctx.gateway, ctx.network)
      attrs = Map.take(listener, [:organization_id, :kind, :port, :destination])
      {:ok, declared} = Services.declare_or_reenter(ctx.actor, ctx.gateway, attrs)
      assert Overlay.site_runtime_service(ctx.network.id) == {:error, :starting}

      {:ok, _approved} = Services.approve(ctx.actor, declared, "back")
      assert Repo.reload!(path).status == :active
      assert Overlay.site_runtime_service(ctx.network.id) == {:ok, service}
    end
  end
end
