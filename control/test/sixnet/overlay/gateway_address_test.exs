defmodule Sixnet.Overlay.GatewayAddressTest do
  @moduledoc """
  The gateway of each organization, on a node's places in its own document.

  `gateway` in a config is one gateway, the home organization's. Each of the
  node's `grants` that is a place of its own also carries `gateway_address`,
  its own organization's gateway there (`Sixnet.Overlay.Render.config_for/6`).
  Here it is read off documents the render worker stored, for nodes enrolled
  and linked through the API: a place of the node's own, a place held through
  a link, and a document stored before there was such a key.

  That a tenant is shown its own organizations' and never another's is in
  `SixnetWeb.Api.SharedDeviceTest`.
  """

  use SixnetWeb.ConnCase, async: true
  use Oban.Testing, repo: Sixnet.Repo

  import Ecto.Query
  import Sixnet.OrgLinkFixtures
  import SixnetWeb.ApiHelpers

  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.NodeConfigRevision
  alias Sixnet.Overlay.Render
  alias Sixnet.Overlay.Render.Store
  alias Sixnet.Overlay.Renders
  alias Sixnet.Repo

  # Where an organization's gateway answers there, from its rows.
  defp gateway_in(organization_id) do
    %{node_id: node_id} = Grants.gateway_service(organization_id)
    Render.address(guest!(node_id, organization_id))
  end

  defp places(node_id), do: Store.latest_config(node_id).rendered["grants"]

  defp revisions(node_id) do
    Repo.all(
      from(c in NodeConfigRevision,
        where: c.node_id == ^node_id,
        order_by: c.revision,
        select: c.revision
      )
    )
  end

  setup do
    %{ctx: linked!()}
  end

  test "a place of the node's own names its organization's gateway, the one `gateway` names",
       %{ctx: ctx} do
    assert [%{"org_id" => org_id, "gateway_address" => address}] = places(ctx.ada_laptop)
    assert org_id == ctx.acme
    assert address == gateway_in(ctx.acme)
    assert address == Store.latest_config(ctx.ada_laptop).rendered["gateway"]["address"]
  end

  test "a place held through a link names none, though its organization has a gateway",
       %{ctx: ctx} do
    [host] = ctx.hosts
    [guest] = ctx.guests
    assert guest.link_id == ctx.link_id

    assert [own, held] = Enum.sort_by(places(host), &(&1["org_id"] == ctx.acme))

    assert own["org_id"] == ctx.partner
    assert own["gateway_address"] == gateway_in(ctx.partner)

    # The consumer has a gateway, and its own member's place names it.
    assert held["org_id"] == ctx.acme
    assert held["address"] == guest_address(guest)
    refute Map.has_key?(held, "gateway_address")
    refute Jason.encode!(Store.latest_config(host).rendered) =~ gateway_in(ctx.acme)
  end

  describe "a document stored before the key was written" do
    # What a release before this one stored: the same document, its places
    # without the key.
    setup %{ctx: ctx} do
      latest = Store.latest_config(ctx.ada_laptop)
      named = Renders.stale_nodes(limit: 1_000)

      before =
        Map.update!(latest.rendered, "grants", fn places ->
          Enum.map(places, &Map.delete(&1, "gateway_address"))
        end)

      assert before != latest.rendered

      Repo.update_all(
        from(c in NodeConfigRevision, where: c.id == ^latest.id),
        set: [rendered: before]
      )

      %{
        node: ctx.ada_laptop,
        acme: ctx.acme,
        cred: ctx.cred,
        stored: latest.revision,
        named: named
      }
    end

    # The reconciler compares what was appended with when a node was last
    # rendered, and never a stored document with what would be written now. So
    # a release that brings the key queues no render for it, of this node or
    # of every node.
    test "owes its node no render: the reconciler names what it named", %{named: named} do
      assert %{owed: []} = named
      assert Renders.stale_nodes(limit: 1_000) == named
      assert Renders.stale_node_ids(slack_seconds: 0) == []
    end

    test "gains one revision at the node's next render, and none at the one after", ctx do
      %{node: node, acme: acme, stored: stored} = ctx

      # What the tenant is shown of it: the number it reads, and its place.
      shown = fn ->
        %{"config" => %{"revision" => revision, "rendered" => %{"grants" => [place]}}} =
          call!(ctx.cred, :get, "/networks/#{acme}/nodes/#{node}/world", 200)

        {revision, place["gateway_address"]}
      end

      assert revisions(node) |> List.last() == stored
      assert shown.() == {stored, nil}

      assert :ok = render(node)
      assert revisions(node) |> List.last() == stored + 1
      assert [%{"gateway_address" => address}] = places(node)
      assert address == gateway_in(acme)
      assert shown.() == {stored + 1, address}

      assert :ok = render(node)
      assert revisions(node) |> List.last() == stored + 1
      assert shown.() == {stored + 1, address}
    end
  end
end
