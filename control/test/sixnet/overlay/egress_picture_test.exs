defmodule Sixnet.Overlay.EgressPictureTest do
  use Sixnet.DataCase, async: true

  import Sixnet.AccountsFixtures
  import Sixnet.OverlayFixtures

  alias Sixnet.Overlay
  alias Sixnet.Overlay.Node
  alias Sixnet.Repo

  setup do
    scope = overlay_scope_fixture()
    %{scope: scope, organization: network_of(scope)}
  end

  describe "exits" do
    test "an approved relay the organization selected is the lit exit", ctx do
      service = node_service_fixture(ctx.scope, kind: :egress, port: 8443)
      {:ok, service} = Overlay.approve_service(ctx.scope, service, "the relay we run")
      {:ok, _egress} = Overlay.select_egress_service(ctx.scope, ctx.organization, service.id)

      assert {:ok, picture} = Overlay.egress_picture(ctx.scope, ctx.organization)

      assert [exit_row] = picture.exits
      assert exit_row.service_id == service.id
      assert exit_row.port == 8443
      assert exit_row.state == :approved
      assert exit_row.selected == true
      assert exit_row.online == false
      assert exit_row.node_name == Repo.get!(Node, service.node_id).name
      assert exit_row.machine_id == Repo.get!(Node, service.node_id).machine_id
      assert is_binary(exit_row.machine_id)
    end

    test "a declared relay is drawn, unselected", ctx do
      service = node_service_fixture(ctx.scope, kind: :egress, port: 1080)

      assert {:ok, picture} = Overlay.egress_picture(ctx.scope, ctx.organization)

      assert [exit_row] = picture.exits
      assert exit_row.service_id == service.id
      assert exit_row.state == :declared
      assert exit_row.selected == false
    end

    test "a removed relay is gone from the picture", ctx do
      service = node_service_fixture(ctx.scope, kind: :egress, port: 8443)
      {:ok, service} = Overlay.approve_service(ctx.scope, service, "the relay we run")
      {:ok, _removed} = Overlay.remove_service(ctx.scope, service, "withdrawn")

      assert {:ok, picture} = Overlay.egress_picture(ctx.scope, ctx.organization)

      assert picture.exits == []
    end

    test "a service of another kind is not an exit", ctx do
      _db = node_service_fixture(ctx.scope, kind: :db, port: 5432, destination: "localhost:5432")

      assert {:ok, picture} = Overlay.egress_picture(ctx.scope, ctx.organization)

      assert picture.exits == []
    end

    test "a relay whose node reported presence is online", ctx do
      service = node_service_fixture(ctx.scope, kind: :egress, port: 8443)
      :ok = presence_fixture(Repo.get!(Node, service.node_id))

      assert {:ok, picture} = Overlay.egress_picture(ctx.scope, ctx.organization)

      assert [%{online: true}] = picture.exits
    end
  end

  describe "nodes" do
    test "one row per node holding an address, owner and presence carried", ctx do
      {node, _grant} = machine_node_fixture(ctx.scope)

      assert {:ok, picture} = Overlay.egress_picture(ctx.scope, ctx.organization)

      assert [row] = picture.nodes
      assert row.id == node.id
      assert row.name == node.name
      assert row.owner == :machine
      assert row.online == false
    end

    test "a case runtime's node is owned by :runtime, and present nodes come first", ctx do
      {case_node, _grant} = case_node_fixture(ctx.scope, name: "zeta")
      {_machine_node, _grant} = machine_node_fixture(ctx.scope, name: "alpha")
      :ok = presence_fixture(case_node)

      assert {:ok, picture} = Overlay.egress_picture(ctx.scope, ctx.organization)

      assert [%{name: "zeta", owner: :runtime, online: true}, %{name: "alpha", online: false}] =
               picture.nodes
    end
  end

  describe "the gateway" do
    test "is nil while none is placed", ctx do
      assert {:ok, picture} = Overlay.egress_picture(ctx.scope, ctx.organization)

      assert picture.gateway == nil
    end

    test "is named once placed, and is not one of the organization's nodes", ctx do
      # A deployment stands the gateway up in the platform's own organization
      # first — that placement is what `Platform.gateway_node/0` reads — and
      # then in each customer's, which is the grant this picture sees.
      %{node: gateway} = gateway_fixture(ctx.scope)

      {:ok, _placement} =
        Overlay.place_gateway(
          platform_scope(ctx.scope),
          gateway,
          Overlay.platform_organization()
        )

      assert {:ok, picture} = Overlay.egress_picture(ctx.scope, ctx.organization)

      assert picture.gateway == %{name: gateway.name, online: false}
      refute Enum.any?(picture.nodes, &(&1.id == gateway.id))
    end

    test "reports its own presence even where this organization holds no grant over it",
         ctx do
      # Placed in the platform's organization only — this customer has not had
      # it placed yet — its presence is still the node's own fact, not a
      # property of any grant.
      platform_scope = platform_scope(ctx.scope)
      machine = machine_fixture(%{organization: system_org_fixture()})

      {:ok, gateway} =
        Overlay.enroll_node(platform_scope, %{
          name: "gateway-#{System.unique_integer([:positive])}",
          machine_id: machine.id,
          head_node_id: "hn-gw-#{System.unique_integer([:positive])}"
        })

      {:ok, _placement} =
        Overlay.place_gateway(platform_scope, gateway, Overlay.platform_organization())

      :ok = presence_fixture(gateway)

      assert {:ok, picture} = Overlay.egress_picture(ctx.scope, ctx.organization)

      assert picture.gateway == %{name: gateway.name, online: true}
      refute Enum.any?(picture.nodes, &(&1.id == gateway.id))
    end
  end

  describe "the refusals" do
    test "carry what the allowlist turned away in the last day, so it can be grown", ctx do
      path = egress_path_fixture(allowed_hosts: ["*.github.com"])

      {:ok, %{decision: :refuse}} =
        Sixnet.Overlay.Egress.admit(path.relay_node, %{
          source_address: path.case_address,
          host: "example.com",
          port: 443
        })

      assert {:ok, picture} = Overlay.egress_picture(path.scope, path.organization)

      assert %{hosts: [%{host: "example.com", count: 1}], other: %{}, window_hours: 24} =
               picture.refusals

      assert {:ok, %{refusals: %{hosts: []}}} =
               Overlay.egress_picture(ctx.scope, ctx.organization)
    end
  end

  describe "the allowlist" do
    test "is the organization's own, empty until it says otherwise", ctx do
      assert {:ok, picture} = Overlay.egress_picture(ctx.scope, ctx.organization)
      assert picture.allowlist == []

      {:ok, _egress} =
        Overlay.set_egress_allowlist(ctx.scope, ctx.organization, ["api.stripe.com"])

      assert {:ok, picture} = Overlay.egress_picture(ctx.scope, ctx.organization)
      assert picture.allowlist == ["api.stripe.com"]
    end
  end

  test "a scope that may not read the organization gets nothing", ctx do
    elsewhere = overlay_scope_fixture()

    assert Overlay.egress_picture(elsewhere, ctx.organization) == {:error, :tenant_mismatch}
  end
end
