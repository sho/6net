defmodule Sixnet.Overlay.RenderTest do
  @moduledoc """
  The two documents, rendered from structs.

  No database and no fixtures on purpose: `Sixnet.Overlay.Render` is pure,
  so the whole of its behaviour is reachable from rows built by hand — and a
  renderer that needed a repo to be tested would be a renderer that could reach
  for one.

  The interesting assertions are whole-document equalities. A World is stored
  as JSON and compared byte-for-byte against the previous revision, so
  "contains" is not the claim being made about it; "is exactly this" is.
  """

  use ExUnit.Case, async: true

  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Capver
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.OrgEgress
  alias Sixnet.Overlay.Prefix
  alias Sixnet.Overlay.ReachGrant
  alias Sixnet.Overlay.Render

  @derp_map %{"regions" => %{"1" => %{"name" => "embedded", "nodes" => []}}}
  @platform_hostname "core.example.com"
  @base_domain "overlay.test"
  @gateway_address "fd06:6e7:0:1::1"
  @now ~U[2026-08-28 12:00:00.000000Z]
  @expires_at ~U[2026-08-29 12:00:00.000000Z]

  defp org(slug, index) do
    %Network{id: "org-#{slug}", slug: slug, overlay_prefix: Prefix.for_index(index * 0x10000)}
  end

  defp node(id, head_node_id) do
    %Node{id: "node-#{id}", head_node_id: head_node_id, name: id, status: :active}
  end

  defp grant(node, organization, host_index, label, status \\ :active) do
    %NodeGrant{
      node_id: node.id,
      organization_id: organization.id,
      organization: organization,
      host_index: host_index,
      dns_label: label,
      status: status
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

  defp reach(grantee, service, attrs \\ %{}) do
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

  # The row that says this node may leave through the organization's selected
  # relay — the same one `world_for/6` renders as the filter the traffic runs
  # on. Without it there is no egress to advertise.
  defp selection(grantee, relay, attrs \\ %{}) do
    reach(
      grantee,
      relay,
      Map.merge(
        %{basis: :org_egress_selection, basis_ref: "sel-1", expires_at: @expires_at},
        attrs
      )
    )
  end

  defp world_opts(attrs \\ %{}) do
    Map.merge(
      %{
        revision: 17,
        platform_hostname: @platform_hostname,
        base_domain: @base_domain,
        public_records: [],
        # One gateway per organization, keyed by organization id: the node in
        # two tenants is answered twice for one name. See `world_for/6`.
        gateway_addresses: %{"org-acme" => @gateway_address},
        derp_map: @derp_map,
        computer: false,
        now: @now
      },
      attrs
    )
  end

  defp config_opts(attrs \\ %{}) do
    Map.merge(
      %{
        revision: 5,
        capver_floor: Capver.floor(),
        origin: "https://login.example.com",
        now: @now,
        # The hosts of every service handed to the render. `leasable` reads a
        # service's node off these, and a service whose node is missing raises.
        nodes: [],
        gateway: %{
          address: @gateway_address,
          port: 443,
          ca_pem: "-----BEGIN CERTIFICATE-----\n"
        },
        update: %{
          latest_version: "0.1.0",
          min_version: "0.1.0",
          manifest_url: nil,
          checksums: %{}
        }
      },
      attrs
    )
  end

  describe "world_for/6" do
    setup do
      acme = org("acme", 1)
      gateway = node("gateway", "1")
      laptop = node("laptop", "3")

      gateway_service = service("gateway-acme", gateway, acme, :gateway, 443)

      %{
        acme: acme,
        gateway: gateway,
        gateway_service: gateway_service,
        laptop: laptop,
        grants: [grant(gateway, acme, 1, "gateway"), grant(laptop, acme, 10, "n1")],
        services: [gateway_service]
      }
    end

    test "renders the master §2.4 World", context do
      world =
        Render.world_for(
          context.laptop,
          context.grants,
          context.services,
          [reach(context.laptop, context.gateway_service)],
          nil,
          world_opts()
        )

      assert world == %{
               "renderer_version" => 1,
               "revision" => 17,
               "head_node_id" => "3",
               "base_domain" => "overlay.test",
               "addresses" => ["fd06:6e7:0:1::a"],
               "names" => [
                 %{"org" => "acme", "label" => "n1", "fqdn" => "n1.acme.overlay.test."}
               ],
               "dns" => [%{"name" => "core.example.com", "addr" => "fd06:6e7:0:1::1"}],
               "filters" => [
                 %{
                   "src" => "fd06:6e7:0:1::a/128",
                   "dst" => "fd06:6e7:0:1::1/128",
                   "ports" => [443]
                 }
               ],
               "derp_map" => @derp_map
             }
    end

    test "the base domain is rendered verbatim, and every name is qualified under it",
         context do
      world =
        Render.world_for(
          context.laptop,
          context.grants,
          context.services,
          [],
          nil,
          world_opts(%{base_domain: "corp.example"})
        )

      assert world["base_domain"] == "corp.example"

      # The trailing dot is the point: the head composes search domains and
      # extra records out of these, and a relative name there is a name the
      # resolver would append a search suffix to.
      assert world["names"] == [
               %{"org" => "acme", "label" => "n1", "fqdn" => "n1.acme.corp.example."}
             ]
    end

    # Absent and never `false`: a `false` on every World would move them all.
    test "computer is written only when true", context do
      render = fn computer? ->
        Render.world_for(
          context.laptop,
          context.grants,
          context.services,
          [],
          nil,
          world_opts(%{computer: computer?})
        )
      end

      refute Map.has_key?(render.(false), "computer")
      assert render.(true) == Map.put(render.(false), "computer", true)
    end

    test "the DNS record carries no type", context do
      world =
        Render.world_for(context.laptop, context.grants, context.services, [], nil, world_opts())

      assert [record] = world["dns"]
      refute Map.has_key?(record, "type")
      assert Map.keys(record) |> Enum.sort() == ["addr", "name"]
    end

    test "no public records configured is the platform records alone", context do
      world =
        Render.world_for(context.laptop, context.grants, context.services, [], nil, world_opts())

      assert world["dns"] == [%{"name" => @platform_hostname, "addr" => @gateway_address}]
    end

    test "public records follow the platform records, once per World however many grants" do
      acme = org("acme", 1)
      beta = org("beta", 2)
      laptop = node("laptop", "3")

      world =
        Render.world_for(
          laptop,
          [grant(laptop, acme, 10, "n1"), grant(laptop, beta, 10, "n1")],
          [],
          [],
          nil,
          world_opts(%{
            gateway_addresses: %{"org-acme" => @gateway_address, "org-beta" => "fd06:6e7:0:2::1"},
            public_records: [
              {"overlay.test", "2606:4700:3030::6815:bf"},
              {"www.overlay.test", "2606:4700:3032::ac43:8037"}
            ]
          })
        )

      assert world["dns"] == [
               %{"name" => @platform_hostname, "addr" => @gateway_address},
               %{"name" => @platform_hostname, "addr" => "fd06:6e7:0:2::1"},
               %{"name" => "overlay.test", "addr" => "2606:4700:3030::6815:bf"},
               %{"name" => "www.overlay.test", "addr" => "2606:4700:3032::ac43:8037"}
             ]
    end

    test "public records may be IPv4 or IPv6, one name holding both", context do
      opts =
        world_opts(%{
          public_records: [
            {"overlay.test", "104.21.0.191"},
            {"overlay.test", "2606:4700:3030::6815:bf"},
            {"login.overlay.test", "203.0.113.9"}
          ]
        })

      world = Render.world_for(context.laptop, context.grants, context.services, [], nil, opts)

      assert world["dns"] == [
               %{"name" => @platform_hostname, "addr" => @gateway_address},
               %{"name" => "overlay.test", "addr" => "104.21.0.191"},
               %{"name" => "overlay.test", "addr" => "2606:4700:3030::6815:bf"},
               %{"name" => "login.overlay.test", "addr" => "203.0.113.9"}
             ]
    end

    test "a public record whose address is not a whole IP address is refused", context do
      for addr <- ["not-an-ip", "104.21.0.191/32", "1.2.3", ""] do
        opts = world_opts(%{public_records: [{"overlay.test", addr}]})

        assert_raise RuntimeError, ~r/invalid IP address/, fn ->
          Render.world_for(context.laptop, context.grants, context.services, [], nil, opts)
        end
      end
    end

    test "a public record outside the base domain is refused", context do
      for name <- ["6net.io", "notoverlay.test"],
          addr <- ["2606:4700:3030::6815:bf", "104.21.0.191"] do
        opts = world_opts(%{public_records: [{name, addr}]})

        assert_raise RuntimeError, ~r/outside the base domain/, fn ->
          Render.world_for(context.laptop, context.grants, context.services, [], nil, opts)
        end
      end
    end

    test "no reach grants is no filters — default deny, and no edge from nowhere", context do
      world =
        Render.world_for(context.laptop, context.grants, context.services, [], nil, world_opts())

      assert world["filters"] == []
    end

    test "a path to a service on this node renders this node as the destination", context do
      api = service("laptop-api", context.laptop, context.acme, :api, 24_081)

      world =
        Render.world_for(
          context.laptop,
          context.grants,
          [api | context.services],
          [reach(context.gateway, api)],
          nil,
          world_opts()
        )

      assert world["filters"] == [
               %{
                 "src" => "fd06:6e7:0:1::1/128",
                 "dst" => "fd06:6e7:0:1::a/128",
                 "ports" => [24_081]
               }
             ]
    end

    test "a declared service renders no edge, and the same path renders one once approved",
         context do
      declared = service("laptop-db", context.laptop, context.acme, :db, 5432, :declared)
      path = reach(context.gateway, declared)

      declared_world =
        Render.world_for(
          context.laptop,
          context.grants,
          [declared | context.services],
          [path],
          nil,
          world_opts()
        )

      assert declared_world["filters"] == []

      approved_world =
        Render.world_for(
          context.laptop,
          context.grants,
          [%{declared | status: :approved} | context.services],
          [path],
          nil,
          world_opts()
        )

      assert [%{"ports" => [5432]}] = approved_world["filters"]
    end

    test "a lapsed path renders no edge, even while its row still says active", context do
      lapsed =
        reach(context.laptop, context.gateway_service, %{
          basis: :explicit,
          expires_at: ~U[2026-08-28 11:59:59.000000Z]
        })

      world =
        Render.world_for(
          context.laptop,
          context.grants,
          context.services,
          [lapsed],
          nil,
          world_opts()
        )

      assert world["filters"] == []

      unlapsed = %{lapsed | expires_at: ~U[2026-08-28 12:00:01.000000Z]}

      assert [%{"ports" => [443]}] =
               Render.world_for(
                 context.laptop,
                 context.grants,
                 context.services,
                 [unlapsed],
                 nil,
                 world_opts()
               )["filters"]
    end

    test "a node in two organizations gets two addresses and both organizations' filters" do
      beta = org("beta", 2)
      zeta = org("zeta", 16)
      laptop = node("laptop", "3")
      beta_gateway = node("beta-gateway", "1")
      zeta_gateway = node("zeta-gateway", "2")

      beta_service = service("gw-beta", beta_gateway, beta, :gateway, 443)
      zeta_service = service("gw-zeta", zeta_gateway, zeta, :gateway, 443)

      # Handed over in the wrong order twice: zeta before beta, and zeta's
      # address sorts BEFORE beta's as text (`:10::` against `:2::`). Prefix
      # index is the ordering and neither of those is.
      grants = [
        grant(laptop, zeta, 10, "n1"),
        grant(zeta_gateway, zeta, 1, "gateway"),
        grant(laptop, beta, 10, "n1"),
        grant(beta_gateway, beta, 1, "gateway")
      ]

      world =
        Render.world_for(
          laptop,
          grants,
          [zeta_service, beta_service],
          [reach(laptop, zeta_service), reach(laptop, beta_service)],
          nil,
          world_opts(%{
            gateway_addresses: %{
              "org-beta" => "fd06:6e7:0:2::1",
              "org-zeta" => "fd06:6e7:0:10::1"
            }
          })
        )

      assert world["addresses"] == ["fd06:6e7:0:2::a", "fd06:6e7:0:10::a"]

      # One name, two answers, one per organization — and that is not a
      # duplicate. `tsnode`'s `SourceFor` picks the source by the
      # DESTINATION's /64, so each answer is dialled from the address of the
      # organization whose gateway it is, and the other tenant's filter never
      # sees it.
      assert world["dns"] == [
               %{"name" => @platform_hostname, "addr" => "fd06:6e7:0:2::1"},
               %{"name" => @platform_hostname, "addr" => "fd06:6e7:0:10::1"}
             ]

      # One label in two organizations is two distinct fully-qualified names:
      # the organization slug is the label that separates them.
      assert world["names"] == [
               %{"org" => "beta", "label" => "n1", "fqdn" => "n1.beta.overlay.test."},
               %{"org" => "zeta", "label" => "n1", "fqdn" => "n1.zeta.overlay.test."}
             ]

      assert world["filters"] == [
               %{
                 "src" => "fd06:6e7:0:10::a/128",
                 "dst" => "fd06:6e7:0:10::1/128",
                 "ports" => [443]
               },
               %{
                 "src" => "fd06:6e7:0:2::a/128",
                 "dst" => "fd06:6e7:0:2::1/128",
                 "ports" => [443]
               }
             ]
    end
  end

  defp path?(filters, src, dst) do
    Enum.any?(filters, &(&1["src"] == src and &1["dst"] == dst))
  end

  describe "filters_for/1" do
    # The isolation matrix of `protocol/spikes/2026-08-28-multi-org-addresses.md`,
    # as rows rather than as dials: two case runtimes and a server in acme, a
    # laptop alone in beta, and every path that exists written down as a reach
    # grant. What the matrix proves is what is ABSENT — sibling to sibling, the
    # second case to the relay, anything at all across the organization seam —
    # so the assertion is the whole filter list and not a membership check.
    setup do
      acme = org("acme", 1)
      beta = org("beta", 2)

      gateway = node("gateway", "1")
      case_one = node("case-1", "2")
      case_two = node("case-2", "3")
      server = node("server", "4")
      laptop = node("laptop", "5")
      beta_gateway = node("beta-gateway", "6")

      gateway_service = service("gw-acme", gateway, acme, :gateway, 443)
      beta_gateway_service = service("gw-beta", beta_gateway, beta, :gateway, 443)
      relay = service("relay", server, acme, :egress, 8443)
      server_api = service("server-api", server, acme, :api, 24_081)
      case_one_api = service("case-1-api", case_one, acme, :api, 24_081)

      grants = [
        grant(gateway, acme, 1, "gateway"),
        grant(case_one, acme, 10, "case-1"),
        grant(case_two, acme, 11, "case-2"),
        grant(server, acme, 20, "server"),
        grant(beta_gateway, beta, 1, "gateway"),
        grant(laptop, beta, 10, "laptop")
      ]

      services = [gateway_service, beta_gateway_service, relay, server_api, case_one_api]

      reach_grants = [
        # Everybody reaches their own organization's gateway on 443, and only
        # their own: the laptop's gateway is beta's.
        reach(case_one, gateway_service),
        reach(case_two, gateway_service),
        reach(server, gateway_service),
        reach(laptop, beta_gateway_service),
        # The gateway reaches every approved service in the organization —
        # design §8, every kind, the relay included.
        reach(gateway, relay),
        reach(gateway, server_api),
        reach(gateway, case_one_api),
        # And one product decision: this case, and no other, may leave through
        # the organization's selected relay.
        reach(case_one, relay, %{
          basis: :org_egress_selection,
          basis_ref: "sel-1",
          expires_at: ~U[2026-08-29 12:00:00.000000Z]
        })
      ]

      %{
        input: %{
          reach_grants: reach_grants,
          grants: grants,
          services: services,
          now: ~U[2026-08-28 12:00:00.000000Z]
        }
      }
    end

    test "renders every granted path and nothing else", context do
      assert Render.filters_for(context.input) == [
               # gateway → the server's relay and api, one rule, both ports
               %{
                 "src" => "fd06:6e7:0:1::1/128",
                 "dst" => "fd06:6e7:0:1::14/128",
                 "ports" => [8443, 24_081]
               },
               # gateway → case one's api
               %{
                 "src" => "fd06:6e7:0:1::1/128",
                 "dst" => "fd06:6e7:0:1::a/128",
                 "ports" => [24_081]
               },
               # server → gateway
               %{
                 "src" => "fd06:6e7:0:1::14/128",
                 "dst" => "fd06:6e7:0:1::1/128",
                 "ports" => [443]
               },
               # case one → gateway
               %{
                 "src" => "fd06:6e7:0:1::a/128",
                 "dst" => "fd06:6e7:0:1::1/128",
                 "ports" => [443]
               },
               # case one → the relay, the one path a decision opened
               %{
                 "src" => "fd06:6e7:0:1::a/128",
                 "dst" => "fd06:6e7:0:1::14/128",
                 "ports" => [8443]
               },
               # case two → gateway, and that is all case two has
               %{
                 "src" => "fd06:6e7:0:1::b/128",
                 "dst" => "fd06:6e7:0:1::1/128",
                 "ports" => [443]
               },
               # the laptop → beta's gateway, in beta's /64
               %{
                 "src" => "fd06:6e7:0:2::a/128",
                 "dst" => "fd06:6e7:0:2::1/128",
                 "ports" => [443]
               }
             ]
    end

    test "one person's machines: a live same_owner path renders, a dead or unapproved one does not" do
      xlabs = org("xlabs", 2)
      mac = node("mac", "7")
      ryzen = node("ryzen", "8")
      grants = [grant(mac, xlabs, 4, "mac"), grant(ryzen, xlabs, 5, "ryzen")]

      input = fn ssh_status, reach_attrs ->
        ssh = service("ssh", ryzen, xlabs, :ssh, 22, ssh_status)

        same_owner =
          Map.merge(%{basis: :same_owner, basis_ref: "user-ada", expires_at: nil}, reach_attrs)

        %{
          reach_grants: [reach(mac, ssh, same_owner)],
          grants: grants,
          services: [ssh],
          now: @now
        }
      end

      # No clock bounds it, so `expires_at: nil` is live: the grants and the
      # service are what end it.
      assert Render.filters_for(input.(:approved, %{})) == [
               %{
                 "src" => "fd06:6e7:0:2::4/128",
                 "dst" => "fd06:6e7:0:2::5/128",
                 "ports" => [22]
               }
             ]

      assert Render.filters_for(input.(:approved, %{status: :revoked})) == []
      assert Render.filters_for(input.(:declared, %{})) == []
    end

    test "the six denied directions of the isolation matrix", context do
      filters = Render.filters_for(context.input)

      case_one = "fd06:6e7:0:1::a/128"
      case_two = "fd06:6e7:0:1::b/128"
      relay = "fd06:6e7:0:1::14/128"
      laptop = "fd06:6e7:0:2::a/128"
      acme_gateway = "fd06:6e7:0:1::1/128"

      # Sibling to sibling, both ways: two runtimes of the same organization
      # have no path to each other.
      refute path?(filters, case_one, case_two)
      refute path?(filters, case_two, case_one)

      # The relay is reached by grant, not by being in the organization.
      refute path?(filters, case_two, relay)

      # And the organization seam holds in every direction: the laptop is in
      # beta and acme does not exist to it.
      refute path?(filters, laptop, acme_gateway)
      refute path?(filters, laptop, relay)
      refute path?(filters, acme_gateway, laptop)
    end
  end

  describe "config_for/6" do
    setup do
      acme = org("acme", 1)
      server = node("server", "4")
      relay_node = node("relay", "5")

      relay = service("relay", relay_node, acme, :egress, 8443)
      own_relay = service("own-relay", server, acme, :egress, 8443)

      %{
        acme: acme,
        server: server,
        relay_node: relay_node,
        relay: relay,
        own_relay: own_relay,
        grants: [grant(server, acme, 10, "n1"), grant(relay_node, acme, 11, "relay")],
        services: [own_relay, relay],
        reach_grants: [selection(server, relay)],
        egress: %OrgEgress{
          organization_id: acme.id,
          selected_service_id: relay.id,
          allowed_hosts: ["*.github.com", "registry.npmjs.org"]
        }
      }
    end

    test "renders the master §2.5 config document", context do
      config =
        Render.config_for(
          context.server,
          context.grants,
          context.services,
          context.reach_grants,
          context.egress,
          config_opts()
        )

      assert config == %{
               "renderer_version" => 1,
               "revision" => 5,
               "capver_floor" => 2,
               "origin" => "https://login.example.com",
               "node_id" => context.server.id,
               "grants" => [
                 %{
                   "org" => "acme",
                   "org_id" => context.acme.id,
                   "address" => "fd06:6e7:0:1::a",
                   "label" => "n1"
                 }
               ],
               "services" => [
                 %{
                   "id" => context.own_relay.id,
                   "kind" => "egress",
                   "org" => "acme",
                   "port" => 8443,
                   "state" => "approved",
                   # Its own address, because it is its own listener. The
                   # gateway's `leasable` is where that stops being a tautology.
                   "address" => "fd06:6e7:0:1::a"
                 }
               ],
               # Present and empty: this node is not the platform's door, and a
               # key that appears only in the gateway's document would be a
               # renderer the node could not tell from a broken one.
               "leasable" => [],
               "egress" => %{
                 "org" => "acme",
                 "via" => "fd06:6e7:0:1::b",
                 "port" => 8443,
                 "preflight_allow" => ["*.github.com", "registry.npmjs.org"],
                 # No IP literals in this allowlist, so the literal side is
                 # present and empty — a key the node always reads.
                 "literal_allow" => []
               },
               "gateway" => %{
                 "address" => "fd06:6e7:0:1::1",
                 "port" => 443,
                 "ca_pem" => "-----BEGIN CERTIFICATE-----\n"
               },
               "update" => %{
                 "latest_version" => "0.1.0",
                 "min_version" => "0.1.0",
                 "manifest_url" => nil,
                 "checksums" => %{}
               }
             }
    end

    test "the allowlist is split into hostname preflight and IP-literal permission",
         context do
      # `preflight_allow` is UX for the sandbox proxy; `literal_allow` is the
      # permission the relay reads to dial an IP literal at all (design §6). A
      # bracketed IPv6 URL-authority form is stored unwrapped (Task 7), so by the
      # time the renderer sees it it is a bare literal and lands in literal_allow,
      # never in the hostname list where it would match nothing.
      egress = %{
        context.egress
        | allowed_hosts: ["*.github.com", "203.0.113.7", "2001:db8::1", "registry.npmjs.org"]
      }

      config =
        Render.config_for(
          context.server,
          context.grants,
          context.services,
          context.reach_grants,
          egress,
          config_opts()
        )

      assert config["egress"]["preflight_allow"] == ["*.github.com", "registry.npmjs.org"]
      assert config["egress"]["literal_allow"] == ["203.0.113.7", "2001:db8::1"]
    end

    test "a relay does not exit through itself", context do
      config =
        Render.config_for(
          context.relay_node,
          context.grants,
          context.services,
          context.reach_grants,
          context.egress,
          config_opts()
        )

      assert config["egress"] == nil
    end

    test "an organization that has selected nothing has no egress", context do
      config =
        Render.config_for(
          context.server,
          context.grants,
          context.services,
          context.reach_grants,
          %OrgEgress{organization_id: context.acme.id},
          config_opts()
        )

      assert config["egress"] == nil
    end

    test "a service the node declared but nobody approved is still the node's to know about",
         context do
      declared = service("db", context.server, context.acme, :db, 5432, :declared)

      config =
        Render.config_for(
          context.server,
          context.grants,
          [declared | context.services],
          context.reach_grants,
          context.egress,
          config_opts()
        )

      assert config["services"] == [
               %{
                 "id" => declared.id,
                 "kind" => "db",
                 "org" => "acme",
                 "port" => 5432,
                 "state" => "declared",
                 "address" => "fd06:6e7:0:1::a"
               },
               %{
                 "id" => context.own_relay.id,
                 "kind" => "egress",
                 "org" => "acme",
                 "port" => 8443,
                 "state" => "approved",
                 "address" => "fd06:6e7:0:1::a"
               }
             ]
    end

    test "a removed service is gone from the document", context do
      removed = %{context.own_relay | status: :removed}

      config =
        Render.config_for(
          context.server,
          context.grants,
          [removed, context.relay],
          context.reach_grants,
          context.egress,
          config_opts()
        )

      assert config["services"] == []
    end

    test "a node holding no path to the selected relay is told about no egress", context do
      # The World is the authority. The organization has selected a relay and
      # this node is not one of the nodes allowed through it, so advertising it
      # would send the node at a filter that drops the packets.
      config =
        Render.config_for(
          context.server,
          context.grants,
          context.services,
          [],
          context.egress,
          config_opts()
        )

      assert config["egress"] == nil
    end

    test "a lapsed path to the relay is no egress either", context do
      lapsed = [selection(context.server, context.relay, %{expires_at: @now})]

      config =
        Render.config_for(
          context.server,
          context.grants,
          context.services,
          lapsed,
          context.egress,
          config_opts()
        )

      assert config["egress"] == nil
    end

    test "a path of some other basis is not an egress selection", context do
      # The same two endpoints, opened by a different decision. Egress is the
      # selection's path or it is nothing: a db grant to a relay is a db grant.
      elsewhere = [
        reach(context.server, context.relay, %{
          basis: :db_grant,
          basis_ref: "db-1",
          expires_at: @expires_at
        })
      ]

      config =
        Render.config_for(
          context.server,
          context.grants,
          context.services,
          elsewhere,
          context.egress,
          config_opts()
        )

      assert config["egress"] == nil
    end

    test "a relay whose own grant was deactivated is no egress", context do
      # `edge/4` drops an endpoint whose grant is inactive, because there is no
      # address left to render. The config answers the same way rather than
      # naming an address nobody holds.
      grants = [
        grant(context.server, context.acme, 10, "n1"),
        grant(context.relay_node, context.acme, 11, "relay", :inactive)
      ]

      config =
        Render.config_for(
          context.server,
          grants,
          context.services,
          context.reach_grants,
          context.egress,
          config_opts()
        )

      assert config["egress"] == nil
    end

    test "a service in an organization this node has left is gone from the document", context do
      beta = org("beta", 2)
      in_beta = service("beta-db", context.server, beta, :db, 5432)
      grants = context.grants ++ [grant(context.server, beta, 7, "n1", :inactive)]

      config =
        Render.config_for(
          context.server,
          grants,
          [in_beta | context.services],
          context.reach_grants,
          context.egress,
          config_opts()
        )

      assert Enum.map(config["grants"], & &1["org"]) == ["acme"]
      assert Enum.map(config["services"], & &1["id"]) == [context.own_relay.id]
    end

    test "one organization order for the whole document, and it is the prefix's" do
      # `alpha` is first as a slug and second as a prefix. A document that
      # ordered `grants` one way and `services` the other would be two
      # documents.
      zeta = org("zeta", 2)
      alpha = org("alpha", 16)
      server = node("server", "4")

      grants = [grant(server, alpha, 10, "n1"), grant(server, zeta, 10, "n1")]

      services = [
        service("alpha-db", server, alpha, :db, 5432),
        service("zeta-db", server, zeta, :db, 5432)
      ]

      config = Render.config_for(server, grants, services, [], nil, config_opts())

      assert Enum.map(config["grants"], & &1["org"]) == ["zeta", "alpha"]
      assert Enum.map(config["services"], & &1["org"]) == ["zeta", "alpha"]
    end

    test "each place of the node's own names its organization's gateway there" do
      acme = org("acme", 1)
      beta = org("beta", 2)
      server = node("server", "4")
      grants = [grant(server, acme, 10, "n1"), grant(server, beta, 10, "n1")]
      gateways = %{acme.id => "fd06:6e7:0:1:1::1", beta.id => "fd06:6e7:0:1:2::7"}

      config =
        Render.config_for(
          server,
          grants,
          [],
          [],
          nil,
          config_opts(%{gateway_addresses: gateways})
        )

      assert Enum.map(config["grants"], &{&1["org"], &1["gateway_address"]}) ==
               [{"acme", "fd06:6e7:0:1:1::1"}, {"beta", "fd06:6e7:0:1:2::7"}]

      # And nothing else of a place moves for it, nor the one gateway the
      # document names.
      plain = Render.config_for(server, grants, [], [], nil, config_opts())

      assert Enum.map(config["grants"], &Map.delete(&1, "gateway_address")) == plain["grants"]
      assert Map.delete(config, "grants") == Map.delete(plain, "grants")
    end

    test "a place that names a gateway keeps everything else it says: its sign-in address, when its claim lapses" do
      acme = %{org("acme", 1) | tenant_id: "tenant-one"}
      beta = %{org("beta", 2) | tenant_id: "tenant-two"}
      server = node("server", "4")
      grants = [grant(server, acme, 10, "n1"), grant(server, beta, 10, "n1")]

      said = %{
        origins: %{acme.id => "https://one.example", beta.id => "https://two.example"},
        claim_expiries: %{"tenant-one" => ~U[2027-03-01 00:00:00Z]}
      }

      gateways = %{acme.id => "fd06:6e7:0:1:1::1", beta.id => "fd06:6e7:0:1:2::7"}
      plain = Render.config_for(server, grants, [], [], nil, config_opts(said))

      config =
        Render.config_for(
          server,
          grants,
          [],
          [],
          nil,
          config_opts(Map.put(said, :gateway_addresses, gateways))
        )

      # The places say something to keep: an origin each, and one an expiry.
      assert Enum.map(plain["grants"], &Map.keys/1) == [
               ~w(address expires_at label org org_id origin),
               ~w(address label org org_id origin)
             ]

      assert Enum.map(config["grants"], & &1["gateway_address"]) == Map.values(gateways)
      assert Enum.map(config["grants"], &Map.delete(&1, "gateway_address")) == plain["grants"]
      assert Map.delete(config, "grants") == Map.delete(plain, "grants")
    end

    test "a place names no gateway where its organization has none, and the key is left out" do
      acme = org("acme", 1)
      beta = org("beta", 2)
      server = node("server", "4")
      grants = [grant(server, acme, 10, "n1"), grant(server, beta, 10, "n1")]

      for gateways <- [
            %{acme.id => "fd06:6e7:0:1:1::1"},
            %{acme.id => "fd06:6e7:0:1:1::1", beta.id => nil}
          ] do
        opts = config_opts(%{gateway_addresses: gateways})
        [first, second] = Render.config_for(server, grants, [], [], nil, opts)["grants"]

        assert first["gateway_address"] == "fd06:6e7:0:1:1::1"
        assert second["org"] == "beta"
        refute Map.has_key?(second, "gateway_address")
      end

      # Given no addresses at all, which is every caller that renders a
      # document for a reason of its own, no place names one.
      for place <- Render.config_for(server, grants, [], [], nil, config_opts())["grants"] do
        refute Map.has_key?(place, "gateway_address")
      end
    end

    test "a place held through a link names no gateway, whatever its organization has" do
      acme = org("acme", 1)
      beta = org("beta", 2)
      server = node("server", "4")
      guest = %{grant(server, beta, 10, "n1") | link_id: "link-1"}
      grants = [grant(server, acme, 10, "n1"), guest]
      gateways = %{acme.id => "fd06:6e7:0:1:1::1", beta.id => "fd06:6e7:0:1:2::7"}
      opts = config_opts(%{gateway_addresses: gateways})

      assert [
               %{"org" => "acme", "gateway_address" => "fd06:6e7:0:1:1::1"},
               %{"org" => "beta"} = held
             ] =
               Render.config_for(server, grants, [], [], nil, opts)["grants"]

      refute Map.has_key?(held, "gateway_address")
    end
  end

  describe "config_for/6 — the gateway's leasable directory" do
    setup do
      acme = org("acme", 1)
      beta = org("beta", 2)

      gateway = node("gateway", "1")
      server = node("server", "4")
      stranger = node("stranger", "5")

      gateway_acme = service("gateway-acme", gateway, acme, :gateway, 443)
      api = service("server-api", server, acme, :api, 8080)
      db = service("server-db", server, acme, :db, 5432)
      elsewhere = service("stranger-api", stranger, beta, :api, 8080)

      %{
        acme: acme,
        beta: beta,
        gateway: gateway,
        server: server,
        stranger: stranger,
        gateway_acme: gateway_acme,
        api: api,
        db: db,
        elsewhere: elsewhere,
        grants: [
          grant(gateway, acme, 1, "gateway"),
          grant(server, acme, 10, "n1"),
          grant(stranger, beta, 11, "stranger")
        ],
        services: [gateway_acme, api, db, elsewhere],
        nodes: [gateway, server, stranger],
        # The gateway's two platform_default paths, the path every node holds
        # back to the gateway, and one path that is nobody's business here.
        reach_grants: [
          reach(gateway, api),
          reach(gateway, db),
          reach(server, gateway_acme),
          reach(stranger, elsewhere)
        ]
      }
    end

    defp config(context, attrs \\ %{}) do
      Render.config_for(
        Map.get(attrs, :node, context.gateway),
        Map.get(attrs, :grants, context.grants),
        Map.get(attrs, :services, context.services),
        Map.get(attrs, :reach_grants, context.reach_grants),
        nil,
        config_opts(%{nodes: Map.get(attrs, :nodes, context.nodes)})
      )
    end

    test "the gateway may lease every service it holds a live path to", context do
      assert config(context)["leasable"] == [
               %{
                 "id" => context.db.id,
                 "kind" => "db",
                 "org" => "acme",
                 "port" => 5432,
                 "state" => "approved",
                 "address" => "fd06:6e7:0:1::a"
               },
               %{
                 "id" => context.api.id,
                 "kind" => "api",
                 "org" => "acme",
                 "port" => 8080,
                 "state" => "approved",
                 "address" => "fd06:6e7:0:1::a"
               }
             ]
    end

    test "its own listener stays in services and is never leasable", context do
      config = config(context)

      # The two lists are the whole point: what a lease may resolve is not
      # whatever `services` happens to hold, and the gateway's own door is not
      # something the gateway leases a connection to.
      assert Enum.map(config["services"], & &1["id"]) == [context.gateway_acme.id]
      refute context.gateway_acme.id in Enum.map(config["leasable"], & &1["id"])
    end

    test "a service on the gateway's own node is never leasable, and those on another are",
         context do
      own = service("gateway-api", context.gateway, context.acme, :api, 9090)

      config =
        config(context, %{
          services: [own | context.services],
          reach_grants: [
            reach(context.gateway, own, %{basis: :explicit, expires_at: ~U[2099-01-01 00:00:00Z]})
            | context.reach_grants
          ]
        })

      assert own.id in Enum.map(config["services"], & &1["id"])
      assert Enum.map(config["leasable"], & &1["id"]) == [context.db.id, context.api.id]
    end

    test "a node that is not the gateway leases nothing", context do
      config = config(context, %{node: context.server})

      # It holds a path to the gateway like every other node, and the gateway's
      # listener is still none of its business: what a node dials, it dials by
      # the World's filters and its own DNS answer.
      assert config["leasable"] == []
      assert Enum.map(config["services"], & &1["id"]) == [context.db.id, context.api.id]
    end

    test "a service in an organization the gateway holds no path in never appears", context do
      config = config(context)

      assert Enum.map(config["leasable"], & &1["org"]) == ["acme", "acme"]
      refute context.elsewhere.id in Enum.map(config["leasable"], & &1["id"])
    end

    test "a service nobody has approved is not one the gateway may lease", context do
      declared = %{context.api | status: :declared}
      services = [declared | List.delete(context.services, context.api)]

      assert Enum.map(config(context, %{services: services})["leasable"], & &1["id"]) ==
               [context.db.id]
    end

    test "a service whose host's grant was deactivated is gone from the directory", context do
      # `edge/4` drops an endpoint whose grant is inactive because there is no
      # address left to render the path from, and there is none to render the
      # service's `address` from either.
      grants = [
        grant(context.gateway, context.acme, 1, "gateway"),
        grant(context.server, context.acme, 10, "n1", :inactive),
        grant(context.stranger, context.beta, 11, "stranger")
      ]

      assert config(context, %{grants: grants})["leasable"] == []
    end

    test "a service whose host was revoked is gone from the directory", context do
      # The condition that is redundant against a database nothing has broken: a
      # revoked node's grants and services go with it in one transaction. A
      # lease is what this list authorises, so it is asked anyway.
      revoked = %{context.server | status: :revoked}

      assert config(context, %{nodes: [context.gateway, revoked, context.stranger]})["leasable"] ==
               []
    end

    test "a lapsed path is not a service the gateway may lease", context do
      lapsed = [
        reach(context.gateway, context.api, %{basis: :explicit, expires_at: @now}),
        reach(context.gateway, context.db)
      ]

      assert Enum.map(config(context, %{reach_grants: lapsed})["leasable"], & &1["id"]) ==
               [context.db.id]
    end

    test "a service whose host node was never loaded raises", context do
      error =
        assert_raise RuntimeError, fn ->
          config(context, %{nodes: [context.gateway]})
        end

      assert error.message == "overlay render: no node loaded for #{context.server.id}"
    end
  end

  describe "config_for/6 — forwardable listeners" do
    # T-642 D3 N-4 and T23 (X5, Z2): the host's connector forwards only a kind
    # the server declared for its node and marked forwardable. The mark is on
    # the `vmrunner` or `site_runtime` entry of the node's own `services`,
    # written only where it is true, and never on the gateway's `leasable`.
    setup do
      platform = org("platform", 1)

      gateway = node("gateway", "1")
      runner = node("runner", "6")

      gateway_platform = service("gateway-platform", gateway, platform, :gateway, 443)
      door = service("runner-door", runner, platform, :vmrunner, 7470)

      %{
        gateway: gateway,
        runner: runner,
        door: door,
        grants: [grant(gateway, platform, 1, "gateway"), grant(runner, platform, 12, "runner")],
        services: [gateway_platform, door],
        nodes: [gateway, runner],
        reach_grants: [reach(gateway, door), reach(runner, gateway_platform)]
      }
    end

    defp render(context, node) do
      Render.config_for(
        node,
        context.grants,
        context.services,
        context.reach_grants,
        nil,
        config_opts(%{nodes: context.nodes})
      )
    end

    test "the runner's own document marks its door forwardable", context do
      assert render(context, context.runner)["services"] == [
               %{
                 "id" => context.door.id,
                 "kind" => "vmrunner",
                 "org" => "platform",
                 "port" => 7470,
                 "state" => "approved",
                 "address" => "fd06:6e7:0:1::c",
                 "forwardable" => true
               }
             ]
    end

    test "the gateway's leasable entry for the door is as every leasable entry is, unmarked",
         context do
      assert render(context, context.gateway)["leasable"] == [
               %{
                 "id" => context.door.id,
                 "kind" => "vmrunner",
                 "org" => "platform",
                 "port" => 7470,
                 "state" => "approved",
                 "address" => "fd06:6e7:0:1::c"
               }
             ]
    end

    test "a declared door carries no mark", context do
      services = Enum.map(context.services, &%{&1 | status: :declared})
      rendered = render(%{context | services: services}, context.runner)

      assert [%{"kind" => "vmrunner", "state" => "declared"} = door] = rendered["services"]
      refute Map.has_key?(door, "forwardable")
    end

    test "a Sites computer's is marked the same, and leased by its gateway", context do
      sites = %{context.door | kind: :site_runtime, port: 7471}
      [gateway_platform, _door] = context.services
      context = %{context | services: [gateway_platform, sites]}

      assert [%{"kind" => "site_runtime", "port" => 7471, "forwardable" => true}] =
               render(context, context.runner)["services"]

      assert [%{"kind" => "site_runtime", "port" => 7471} = leased] =
               render(context, context.gateway)["leasable"]

      refute Map.has_key?(leased, "forwardable")
    end

    test "no other kind carries the key at all", context do
      others = NodeService.kinds() -- [:vmrunner, :site_runtime]
      platform = org("platform", 1)

      services =
        others
        |> Enum.with_index(1)
        |> Enum.map(fn {kind, port} ->
          service("runner-#{kind}", context.runner, platform, kind, port)
        end)

      rendered = render(%{context | services: services, reach_grants: []}, context.runner)

      assert Enum.map(rendered["services"], & &1["kind"]) == Enum.map(others, &to_string/1)
      refute Enum.any?(rendered["services"], &Map.has_key?(&1, "forwardable"))
    end
  end

  describe "a path to a Sites computer" do
    setup do
      acme = org("acme", 1)
      beta = org("beta", 2)
      [gateway, former, guest] = [node("gateway", "1"), node("former", "2"), node("guest", "3")]
      sites = service("sites", guest, acme, :site_runtime, 7471)

      %{
        gateway: gateway,
        former: former,
        sites: sites,
        nodes: [gateway, former, guest],
        grants: [
          grant(gateway, acme, 1, "gateway"),
          grant(former, acme, 2, "former"),
          grant(former, beta, 2, "former"),
          grant(guest, acme, 3, "guest")
        ],
        # `former` is a gateway still, of another organization.
        services: [
          service("acme-gateway", gateway, acme, :gateway, 443),
          service("beta-gateway", former, beta, :gateway, 443),
          sites
        ]
      }
    end

    # What the filters and the holder's own directory make of one path.
    defp drawn(context, holder, path) do
      filters =
        Render.filters_for(%{
          grants: context.grants,
          services: context.services,
          reach_grants: [path],
          now: @now
        })

      config =
        Render.config_for(
          holder,
          context.grants,
          context.services,
          [path],
          nil,
          config_opts(%{nodes: context.nodes})
        )

      {Enum.map(filters, & &1["ports"]), Enum.map(config["leasable"], & &1["port"])}
    end

    test "is drawn for its organization's gateway", context do
      assert drawn(context, context.gateway, reach(context.gateway, context.sites)) ==
               {[[7471]], [7471]}
    end

    test "is not drawn for a node that is the gateway of another organization only", context do
      assert drawn(context, context.former, reach(context.former, context.sites)) == {[], []}
    end

    test "is not drawn on any basis but the platform's own", context do
      allowed =
        reach(context.gateway, context.sites, %{basis: :explicit, expires_at: @expires_at})

      assert drawn(context, context.gateway, allowed) == {[], []}
    end

    test "is not drawn while the organization has no gateway", context do
      context = %{context | services: [context.sites]}

      assert drawn(context, context.gateway, reach(context.gateway, context.sites)) == {[], []}
    end
  end

  describe "a row that disagrees with itself, and a row that was never loaded" do
    setup do
      acme = org("acme", 1)
      beta = org("beta", 2)

      # The victim holds an address in both organizations; its database is
      # declared in acme alone.
      victim = node("victim", "1")
      stranger = node("stranger", "2")

      db = service("victim-db", victim, acme, :db, 5432)

      %{
        acme: acme,
        beta: beta,
        victim: victim,
        stranger: stranger,
        db: db,
        grants: [
          grant(victim, acme, 10, "victim"),
          grant(victim, beta, 10, "victim"),
          grant(stranger, beta, 11, "stranger")
        ]
      }
    end

    test "a path naming an organization its service does not live in raises", context do
      # Both ends hold an address in beta, so a renderer that trusted the
      # path's own copy of the organization would draw a beta filter to a
      # listener that exists only in acme. The copy is a replication of the
      # service's column, and a copy that disagrees is corruption.
      forged =
        reach(context.stranger, context.db, %{
          organization_id: context.beta.id,
          basis: :explicit,
          expires_at: @expires_at
        })

      error =
        assert_raise RuntimeError, fn ->
          Render.filters_for(%{
            reach_grants: [forged],
            grants: context.grants,
            services: [context.db],
            now: @now
          })
        end

      assert error.message =~ forged.id
      assert error.message =~ context.beta.id
      assert error.message =~ context.acme.id
    end

    test "a grant absent from the input names the endpoint and nothing else", context do
      # The stranger's beta grant, dropped from what the loader handed over.
      grants = Enum.reject(context.grants, &(&1.node_id == context.stranger.id))
      in_beta = service("stranger-db", context.stranger, context.beta, :db, 5432)

      error =
        assert_raise RuntimeError, fn ->
          Render.filters_for(%{
            reach_grants: [reach(context.victim, in_beta)],
            grants: grants,
            services: [in_beta],
            now: @now
          })
        end

      assert error.message =~ context.stranger.id
      assert error.message =~ context.beta.id

      # The endpoint ids, and not the map the lookup missed in: these maps hold
      # every organization's prefix and every service's row, and a `Map.fetch!`
      # would print all of it.
      refute error.message =~ "Organization"
      refute error.message =~ "overlay_prefix"
    end

    test "a service absent from the input names the endpoint and nothing else", context do
      error =
        assert_raise RuntimeError, fn ->
          Render.filters_for(%{
            reach_grants: [reach(context.stranger, context.db)],
            grants: context.grants,
            services: [],
            now: @now
          })
        end

      assert error.message =~ context.db.id
      refute error.message =~ "NodeService"
      refute error.message =~ "overlay_prefix"
    end

    test "an unexpiring path is only ever one of the unbounded bases", context do
      gateway = node("gateway", "3")
      gateway_service = service("gw", gateway, context.acme, :gateway, 443)
      grants = [grant(gateway, context.acme, 1, "gateway") | context.grants]

      input = fn reach_grant ->
        %{
          reach_grants: [reach_grant],
          grants: grants,
          services: [gateway_service],
          now: @now
        }
      end

      assert [%{"ports" => [443]}] =
               Render.filters_for(input.(reach(context.victim, gateway_service)))

      # The same path, said to be a human's decision. Every basis but the
      # unbounded ones must carry an expiry — `reach_grants_expiry_unless_
      # unbounded` says so — so a row without one is not a path.
      forever = reach(context.victim, gateway_service, %{basis: :explicit})

      assert Render.filters_for(input.(forever)) == []
    end
  end
end
