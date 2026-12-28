defmodule Sixnet.Overlay.PlatformPlacementTest do
  @moduledoc """
  A placement of the gateway that is going to be refused is refused before it
  writes anything.

  `Sixnet.Overlay.Platform.place_gateway/3` gives the node its address and then
  its listener, in separate transactions. A refusal that came with the
  listener left the node an address in a network it is not the gateway of.
  """

  use Sixnet.DataCase, async: true

  import Sixnet.AccountsFixtures
  import Sixnet.OverlayFixtures

  alias Sixnet.Actor
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeGrantEvent
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.NodeServiceEvent
  alias Sixnet.Overlay.Platform
  alias Sixnet.Overlay.Services
  alias Sixnet.Repo

  setup do
    scope = overlay_scope_fixture()
    %{node: gateway} = gateway_fixture(platform_scope(scope))

    # A tenant's network, with the gateway placed in it.
    network = Repo.get!(Network, scope.network_id)
    {:ok, %{service: listener}} = Platform.place_gateway(actor(), gateway, network)

    %{scope: scope, gateway: gateway, network: network, listener: listener}
  end

  defp actor, do: Actor.system(:test, network_id: Network.platform_id())

  # Another of the platform's machines, joined, with no place in the network.
  defp another!(scope) do
    machine = machine_fixture(%{organization: system_org_fixture()})
    node = %{name: "gateway-two", machine_id: machine.id, head_node_id: "hn-gateway-two"}
    {:ok, other} = Overlay.enroll_node(platform_scope(scope), node)
    other
  end

  defp place_of(node, network),
    do: Repo.get_by(NodeGrant, node_id: node.id, organization_id: network.id)

  # How many facts the two ledgers a placement writes hold for the network.
  defp facts(network) do
    for ledger <- [NodeGrantEvent, NodeServiceEvent] do
      Repo.aggregate(from(event in ledger, where: event.organization_id == ^network.id), :count)
    end
  end

  describe "where the network's gateway listener is another node's" do
    test "and approved, the node is given no address", ctx do
      other = another!(ctx.scope)
      before = facts(ctx.network)

      assert Platform.place_gateway(actor(), other, ctx.network) ==
               {:error, :gateway_already_placed}

      assert is_nil(place_of(other, ctx.network))
      assert facts(ctx.network) == before
    end

    test "and only declared, the node is given no address", ctx do
      other = another!(ctx.scope)

      Repo.update_all(from(s in NodeService, where: s.id == ^ctx.listener.id),
        set: [status: :declared]
      )

      before = facts(ctx.network)

      assert Platform.place_gateway(actor(), other, ctx.network) ==
               {:error, :gateway_already_placed}

      assert is_nil(place_of(other, ctx.network))
      assert facts(ctx.network) == before
    end

    test "the door an operator has refuses the same", ctx do
      other = another!(ctx.scope)

      assert Overlay.place_gateway(platform_scope(ctx.scope), other, ctx.network) ==
               {:error, :gateway_already_placed}

      assert is_nil(place_of(other, ctx.network))
    end
  end

  describe "where the node's own listener there was removed" do
    setup ctx do
      {:ok, _removed} = Services.remove(actor(), ctx.listener, "taken out of service")
      :ok
    end

    test "the placement is refused by name and writes nothing", ctx do
      before = facts(ctx.network)

      assert Platform.place_gateway(actor(), ctx.gateway, ctx.network) ==
               {:error, :gateway_removed}

      assert facts(ctx.network) == before
      assert %NodeGrant{status: :active} = place_of(ctx.gateway, ctx.network)
    end

    # The listener went with the place. What refuses now is that a place is
    # not given twice, which is the grant's own refusal and not this one.
    test "and its place was then ended, the refusal is the grant's", ctx do
      {:ok, _ended} = Grants.deactivate(actor(), place_of(ctx.gateway, ctx.network), "moved")
      before = facts(ctx.network)

      assert {:error, reason} = Platform.place_gateway(actor(), ctx.gateway, ctx.network)
      refute reason in [:gateway_removed, :gateway_already_placed]
      assert facts(ctx.network) == before
    end

    test "another node is placed, since no listener stands", ctx do
      other = another!(ctx.scope)

      assert {:ok, %{service: %NodeService{status: :approved, node_id: node_id}}} =
               Platform.place_gateway(actor(), other, ctx.network)

      assert node_id == other.id
    end
  end

  test "a second placement of the same node finds the first and writes nothing", ctx do
    before = facts(ctx.network)

    assert {:ok, %{service: %NodeService{id: id}}} =
             Platform.place_gateway(actor(), ctx.gateway, ctx.network)

    assert id == ctx.listener.id
    assert facts(ctx.network) == before
  end
end
