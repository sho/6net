defmodule Sixnet.Overlay.RenderLinkGuestTest do
  @moduledoc """
  `Sixnet.Overlay.Render`, "A device that is there by a link takes no
  service": a service of an organization on a node whose place in that
  organization is a link's renders nowhere, whatever rows stand.

  From structs, as `Sixnet.Overlay.RenderTest` is, so each of the four places
  the rule is asked is reached with rows no writer makes any more. Every test
  renders the same rows twice, with the host's place its own and with it a
  link's, so that what is taken away is the link's doing and nothing else's.
  """

  use ExUnit.Case, async: true

  alias Sixnet.Overlay.Capver
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.OrgEgress
  alias Sixnet.Overlay.Prefix
  alias Sixnet.Overlay.ReachGrant
  alias Sixnet.Overlay.Render

  @now ~U[2026-12-28 12:00:00.000000Z]
  @later ~U[2026-12-29 12:00:00.000000Z]
  @link "link-1"

  @gateway_at "fd06:6e7:0:1::1"
  @laptop_at "fd06:6e7:0:1::2"
  @host_at "fd06:6e7:0:1::3"

  defp device(id), do: %Node{id: "node-#{id}", head_node_id: id, name: id, status: :active}

  defp place(node, organization, host_index, link_id \\ nil) do
    %NodeGrant{
      node_id: node.id,
      organization_id: organization.id,
      organization: organization,
      host_index: host_index,
      dns_label: node.name,
      status: :active,
      link_id: link_id
    }
  end

  defp service(id, node, organization, kind, port, status \\ :approved) do
    %NodeService{
      id: "svc-#{id}",
      node_id: node.id,
      organization_id: organization.id,
      organization: organization,
      kind: kind,
      port: port,
      status: status
    }
  end

  defp path(grantee, service, attrs) do
    Map.merge(
      %ReachGrant{
        id: "reach-#{grantee.id}-#{service.id}",
        grantee_node_id: grantee.id,
        service_id: service.id,
        organization_id: service.organization_id,
        status: :active,
        basis: :platform_default,
        expires_at: nil
      },
      attrs
    )
  end

  # The consumer: its gateway, a member's laptop, and the provider's host,
  # which holds an approved `api`, a declared `db` and the consumer's selected
  # relay there, each with the paths a writer made for it.
  defp rows(link_id) do
    acme = %Network{id: "org-acme", slug: "acme", overlay_prefix: Prefix.for_index(0x10000)}
    [gateway, laptop, host] = Enum.map(~w(gateway laptop host), &device/1)

    door = service("door", gateway, acme, :gateway, 443)
    api = service("api", host, acme, :api, 8080)
    db = service("db", host, acme, :db, 5432, :declared)
    relay = service("relay", host, acme, :egress, 8443)

    %{
      acme: acme,
      gateway: gateway,
      laptop: laptop,
      host: host,
      api: api,
      relay: relay,
      nodes: [gateway, laptop, host],
      grants: [place(gateway, acme, 1), place(laptop, acme, 2), place(host, acme, 3, link_id)],
      services: [door, api, db, relay],
      paths: [
        path(laptop, door, %{}),
        path(host, door, %{}),
        path(gateway, api, %{}),
        path(gateway, relay, %{}),
        path(laptop, api, %{basis: :explicit, expires_at: @later}),
        path(laptop, relay, %{basis: :org_egress_selection, basis_ref: "sel", expires_at: @later})
      ],
      egress: %OrgEgress{
        organization_id: acme.id,
        selected_service_id: relay.id,
        allowed_hosts: ["example.com"]
      }
    }
  end

  defp filters(rows, node) do
    Render.world_for(node, rows.grants, rows.services, rows.paths, nil, %{
      revision: 1,
      platform_hostname: "core.example.com",
      base_domain: "overlay.test",
      public_records: [],
      gateway_addresses: %{"org-acme" => @gateway_at},
      derp_map: %{},
      computer: false,
      now: @now
    })["filters"]
  end

  defp config(rows, node) do
    Render.config_for(node, rows.grants, rows.services, rows.paths, rows.egress, %{
      revision: 1,
      capver_floor: Capver.floor(),
      now: @now,
      nodes: rows.nodes,
      gateway: %{address: @gateway_at, port: 443, ca_pem: nil},
      update: %{latest_version: "0.1.0", min_version: "0.1.0", manifest_url: nil, checksums: %{}}
    })
  end

  defp rule(src, dst, ports),
    do: %{"src" => "#{src}/128", "dst" => "#{dst}/128", "ports" => ports}

  test "a path to a service on a node that is there by a link draws no edge, at either end" do
    own = rows(nil)
    by_link = rows(@link)

    to_the_door = [rule(@laptop_at, @gateway_at, [443]), rule(@host_at, @gateway_at, [443])]

    # Its own place: the gateway and the laptop reach its listeners.
    assert filters(own, own.host) ==
             Enum.sort_by(
               [
                 rule(@gateway_at, @host_at, [8080, 8443]),
                 rule(@laptop_at, @host_at, [8080, 8443]),
                 rule(@host_at, @gateway_at, [443])
               ],
               &{&1["src"], &1["dst"]}
             )

    # A link's place: nothing is admitted to it by a path. What it holds
    # itself, to the consumer's gateway, is not a service on it and stays.
    assert filters(by_link, by_link.host) == [rule(@host_at, @gateway_at, [443])]
    assert filters(by_link, by_link.laptop) == [rule(@laptop_at, @gateway_at, [443])]
    assert filters(by_link, by_link.gateway) == to_the_door

    assert filters(by_link, by_link.gateway) ==
             Enum.reject(filters(own, own.gateway), &(&1["dst"] == "#{@host_at}/128"))
  end

  test "the filter builder that `check` asks draws none either" do
    for {link_id, drawn} <- [{nil, [[8080, 8443]]}, {@link, []}] do
      rows = rows(link_id)

      filters =
        Render.filters_for(%{
          reach_grants: rows.paths,
          grants: rows.grants,
          services: rows.services,
          now: @now
        })

      to_host = Enum.filter(filters, &(&1["dst"] == "#{@host_at}/128"))
      assert to_host |> Enum.map(& &1["ports"]) |> Enum.uniq() == drawn
    end
  end

  test "the gateway's directory does not list a service on a node that is there by a link" do
    leasable = fn rows -> Enum.map(config(rows, rows.gateway)["leasable"], & &1["id"]) end

    assert leasable.(rows(nil)) == ["svc-api", "svc-relay"]
    assert leasable.(rows(@link)) == []
  end

  test "a node is told of no service where it is by a link" do
    told = fn rows ->
      Enum.map(config(rows, rows.host)["services"], &{&1["kind"], &1["state"]})
    end

    assert told.(rows(nil)) == [{"db", "declared"}, {"api", "approved"}, {"egress", "approved"}]
    assert told.(rows(@link)) == []

    # Its places are told as they were: the place is the link's to give.
    assert [%{"org" => "acme", "address" => @host_at}] =
             config(rows(@link), rows(@link).host)["grants"]
  end

  test "a relay on a node that is there by a link is no node's egress" do
    own = rows(nil)
    assert %{"via" => @host_at, "port" => 8443} = config(own, own.laptop)["egress"]

    by_link = rows(@link)
    assert config(by_link, by_link.laptop)["egress"] == nil
  end

  test "a node that is there by a link still reaches what it holds a path to" do
    # The rule is about services on the node, not paths it holds: the
    # provider's own services on it, in its own organization, and a service of
    # the consumer's it was given a path to, are drawn as they were.
    rows = rows(@link)
    own = service("own-api", rows.laptop, rows.acme, :api, 7070)

    rows = %{
      rows
      | services: [own | rows.services],
        paths: [path(rows.host, own, %{basis: :explicit, expires_at: @later}) | rows.paths]
    }

    assert rule(@host_at, @laptop_at, [7070]) in filters(rows, rows.host)
    assert rule(@host_at, @laptop_at, [7070]) in filters(rows, rows.laptop)
  end
end
