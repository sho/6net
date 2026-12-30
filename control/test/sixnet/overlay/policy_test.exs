defmodule Sixnet.Overlay.PolicyTest do
  use Sixnet.DataCase, async: true

  alias Sixnet.Actor
  alias Sixnet.Ledger
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.NetworkPolicy
  alias Sixnet.Overlay.NetworkPolicyEvent
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.Policies
  alias Sixnet.Overlay.Policy.Compiler
  alias Sixnet.Overlay.Policy.HuJSON
  alias Sixnet.Overlay.Policy.Tester
  alias Sixnet.Overlay.Policy.Validator
  alias Sixnet.Overlay.Prefix
  alias Sixnet.Subjects
  alias Sixnet.Tenants

  defp org_fixture(index) do
    %Network{
      id: UUIDv7.generate(),
      name: "Acme",
      slug: "acme",
      overlay_prefix: Prefix.for_index(index * 0x10000)
    }
  end

  defp grant_fixture(org, node_id, host_index, label) do
    %NodeGrant{
      id: UUIDv7.generate(),
      node_id: node_id,
      organization_id: org.id,
      organization: org,
      host_index: host_index,
      dns_label: label,
      status: :active
    }
  end

  describe "HuJSON.parse/1" do
    test "strips line comments, block comments, and trailing commas while preserving strings" do
      raw = """
      {
        // line comment with "quotes" and // nested
        "groups": {
          "group:eng": [
            "ada@example.com", // trailing comma
          ],
        },
        /* multi-line
           block comment */
        "hosts": {
          "url-like": "fd06:6e7:0:1::12",
        },
      }
      """

      assert {:ok,
              %{
                "groups" => %{"group:eng" => ["ada@example.com"]},
                "hosts" => %{"url-like" => "fd06:6e7:0:1::12"}
              }} =
               HuJSON.parse(raw)
    end

    test "rejects unterminated comments, non-objects, and oversized policies" do
      assert {:error, [%{message: msg}]} = HuJSON.parse("{ /* oops")
      assert msg =~ "unterminated block comment"

      assert {:error, [%{message: msg}]} = HuJSON.parse("[1, 2, 3]")
      assert msg =~ "JSON object"

      big = String.duplicate(" ", HuJSON.max_bytes() + 1)
      assert {:error, [%{message: msg}]} = HuJSON.parse(big)
      assert msg =~ "maximum size"
    end
  end

  describe "Validator.validate/2" do
    test "accepts valid Tailscale-style HuJSON policy within the org's /80" do
      org = org_fixture(1)

      raw = """
      {
        "groups": { "group:eng": ["ada@example.com", "bob@example.com"] },
        "hosts": { "staging-db": "fd06:6e7:0:1::12" },
        "acls": [
          { "action": "accept", "src": ["autogroup:member"], "dst": ["autogroup:self:*"] },
          { "action": "accept", "proto": "tcp", "src": ["group:eng"], "dst": ["staging-db:5432", "[fd06:6e7:0:1::12]:80,8000-8100"] },
          { "action": "accept", "proto": "icmpv6", "src": ["*"], "dst": ["*:*"] }
        ],
        "tests": [
          { "src": "ada@example.com", "proto": "tcp", "accept": ["staging-db:5432"], "deny": ["staging-db:22"] }
        ]
      }
      """

      assert {:ok, decoded} = HuJSON.parse(raw)
      assert {:ok, parsed} = Validator.validate(decoded, org.overlay_prefix)
      assert parsed["hosts"]["staging-db"] == "fd06:6e7:0:1::12/128"
      assert length(parsed["acls"]) == 3
      assert length(parsed["tests"]) == 1
    end

    test "fails closed on unknown top-level keys, cross-org CIDRs, unbracketed IPv6, and portless proto with port" do
      org = org_fixture(1)

      assert {:error, [%{path: "$.ssh"}]} =
               Validator.validate(%{"ssh" => []}, org.overlay_prefix)

      # Another org, in another /64
      assert {:error, [%{path: "$.hosts.other", message: msg}]} =
               Validator.validate(
                 %{"hosts" => %{"other" => "fd06:6e7:0:2::1"}},
                 org.overlay_prefix
               )

      assert msg =~ "outside this organization's /80"

      # Another org in the same /64: organizations share one, so it is the /80
      # that an address is held to.
      assert {:error, [%{path: "$.hosts.neighbour", message: msg}]} =
               Validator.validate(
                 %{"hosts" => %{"neighbour" => "fd06:6e7:0:1:1::1"}},
                 org.overlay_prefix
               )

      assert msg =~ "outside this organization's /80"

      # The /64 this org sits in is wider than the org.
      assert {:error, [%{path: "$.hosts.wide", message: msg}]} =
               Validator.validate(
                 %{"hosts" => %{"wide" => "fd06:6e7:0:1::/64"}},
                 org.overlay_prefix
               )

      assert msg =~ "wider than the organization's /80"

      # Unbracketed IPv6 in dst
      assert {:error, [%{message: msg}]} =
               Validator.validate(
                 %{
                   "acls" => [
                     %{"action" => "accept", "src" => ["*"], "dst" => ["fd06:6e7:0:1::12:5432"]}
                   ]
                 },
                 org.overlay_prefix
               )

      assert msg =~ "bracketed"

      # Port on icmpv6
      assert {:error, [%{message: msg}]} =
               Validator.validate(
                 %{
                   "acls" => [
                     %{
                       "action" => "accept",
                       "proto" => "icmpv6",
                       "src" => ["*"],
                       "dst" => ["*:80"]
                     }
                   ]
                 },
                 org.overlay_prefix
               )

      assert msg =~ "does not use ports"

      # Undefined group
      assert {:error, [%{message: msg}]} =
               Validator.validate(
                 %{
                   "acls" => [%{"action" => "accept", "src" => ["group:ghost"], "dst" => ["*:*"]}]
                 },
                 org.overlay_prefix
               )

      assert msg =~ "undefined group"

      # A group and a tag that are themselves wrong are not there for a rule
      wrong = %{
        "groups" => %{"group:g" => ["alice", 7]},
        "tagOwners" => %{"tag:t" => []},
        "acls" => [%{"action" => "accept", "src" => ["group:g"], "dst" => ["tag:t:22"]}]
      }

      assert {:error, diagnostics} = Validator.validate(wrong, org.overlay_prefix)

      assert Enum.map(diagnostics, & &1.path) ==
               [
                 "$.groups.group:g[1]",
                 "$.tagOwners.tag:t",
                 "$.acls[0].src[0]",
                 "$.acls[0].dst[0]"
               ]

      # autogroup:self in src targeting non-self dst
      assert {:error, [%{message: msg}]} =
               Validator.validate(
                 %{
                   "acls" => [
                     %{"action" => "accept", "src" => ["autogroup:self"], "dst" => ["*:*"]}
                   ]
                 },
                 org.overlay_prefix
               )

      assert msg =~ "autogroup:self"
    end
  end

  describe "Compiler.compile/2" do
    test "compiles groups, hosts, autogroup:self, and strips gateway-only site_runtime/vmrunner ports" do
      org = org_fixture(1)
      ada_id = UUIDv7.generate()
      bob_id = UUIDv7.generate()

      gw_node = UUIDv7.generate()
      ada_laptop = UUIDv7.generate()
      ada_phone = UUIDv7.generate()
      bob_laptop = UUIDv7.generate()
      site_node = UUIDv7.generate()

      grants = [
        grant_fixture(org, gw_node, 1, "gateway"),
        grant_fixture(org, ada_laptop, 2, "laptop.ada"),
        grant_fixture(org, ada_phone, 3, "phone.ada"),
        grant_fixture(org, bob_laptop, 4, "laptop.bob"),
        grant_fixture(org, site_node, 5, "site")
      ]

      claims = %{
        ada_laptop => %{user_id: ada_id, handle: "ada@example.com"},
        ada_phone => %{user_id: ada_id, handle: "ada@example.com"},
        bob_laptop => %{user_id: bob_id, handle: "bob@example.com"}
      }

      services = [
        %NodeService{
          id: UUIDv7.generate(),
          node_id: gw_node,
          organization_id: org.id,
          kind: :gateway,
          port: 443,
          status: :approved
        },
        %NodeService{
          id: UUIDv7.generate(),
          node_id: site_node,
          organization_id: org.id,
          kind: :site_runtime,
          port: 7471,
          status: :approved
        }
      ]

      raw = """
      {
        "groups": { "group:eng": ["ada@example.com"] },
        "acls": [
          { "action": "accept", "src": ["autogroup:member"], "dst": ["autogroup:self:22"] },
          { "action": "accept", "proto": "tcp", "src": ["group:eng"], "dst": ["*:*"] }
        ]
      }
      """

      {:ok, decoded} = HuJSON.parse(raw)
      {:ok, parsed} = Validator.validate(decoded, org.overlay_prefix)

      edges =
        Compiler.compile(parsed, %{
          grants: grants,
          claims: claims,
          services: services,
          platform_machines: MapSet.new()
        })

      ada_laptop_cidr = "fd06:6e7:0:1::2/128"
      ada_phone_cidr = "fd06:6e7:0:1::3/128"
      bob_cidr = "fd06:6e7:0:1::4/128"
      site_cidr = "fd06:6e7:0:1::5/128"
      gw_cidr = "fd06:6e7:0:1::1/128"

      # autogroup:self connects ada's laptop <-> phone on 22, NOT ada <-> bob
      assert {ada_laptop_cidr, ada_phone_cidr, nil, {22, 22}} in edges
      assert {ada_phone_cidr, ada_laptop_cidr, nil, {22, 22}} in edges
      refute {bob_cidr, ada_laptop_cidr, nil, {22, 22}} in edges

      # * excludes the gateway
      refute Enum.any?(edges, fn {_s, d, _p, _r} -> d == gw_cidr end)

      # site_runtime port 7471 is split out of *:* for non-gateway sources
      site_edges =
        Enum.filter(edges, fn {s, d, p, _r} ->
          s == ada_laptop_cidr and d == site_cidr and p == 6
        end)

      assert Enum.sort(Enum.map(site_edges, &elem(&1, 3))) == [{0, 7470}, {7472, 65_535}]
    end
  end

  describe "Compiler: no rule opens anything at the gateway" do
    setup do
      org = org_fixture(1)
      [gateway, laptop, server] = for _node <- 1..3, do: UUIDv7.generate()

      grants = [
        %{grant_fixture(org, gateway, 1, "gateway") | tags: ["tag:edge"]},
        grant_fixture(org, laptop, 2, "laptop"),
        %{grant_fixture(org, server, 3, "server") | tags: ["tag:edge"]}
      ]

      raw = """
      {
        "groups": { "group:edge": ["gateway"] },
        "hosts": { "door": "fd06:6e7:0:1::1", "all": "fd06:6e7:0:1::/80" },
        "tagOwners": { "tag:edge": ["*"] },
        "acls": [
          { "action": "accept", "proto": "tcp", "src": ["laptop"],
            "dst": ["tag:edge:1", "group:edge:2", "door:3", "all:4", "gateway:5",
                    "[fd06:6e7:0:1::1]:6", "[fd06:6e7:0:1::/80]:7"] },
          { "action": "accept", "proto": "tcp", "src": ["gateway"], "dst": ["server:22"] }
        ],
        "grants": [ { "src": ["laptop"], "dst": ["door", "server"], "ip": ["tcp:8"] } ]
      }
      """

      {:ok, decoded} = HuJSON.parse(raw)
      {:ok, parsed} = Validator.validate(decoded, org.overlay_prefix)

      listener = fn status ->
        %NodeService{
          id: UUIDv7.generate(),
          node_id: gateway,
          organization_id: org.id,
          kind: :gateway,
          port: 443,
          status: status
        }
      end

      compiled = fn status, opts ->
        Compiler.compile(
          parsed,
          Map.merge(
            %{grants: grants, services: [listener.(status)], platform_machines: MapSet.new()},
            opts
          )
        )
      end

      named = fn status ->
        Compiler.naming_the_gateway(parsed, %{
          grants: grants,
          services: [listener.(status)],
          platform_machines: MapSet.new()
        })
      end

      %{compiled: compiled, named: named, grants: grants, parsed: parsed, listener: listener}
    end

    @gateway "fd06:6e7:0:1::1/128"
    @laptop "fd06:6e7:0:1::2/128"
    @server "fd06:6e7:0:1::3/128"

    # The ports the laptop is given at an address.
    defp given(edges, to),
      do: for({@laptop, ^to, 6, {port, port}} <- edges, uniq: true, do: port) |> Enum.sort()

    for status <- [:declared, :approved] do
      test "by a tag, a group, an alias, a range, its label or its address, while its listener " <>
             "is #{status}",
           %{compiled: compiled} do
        edges = compiled.(unquote(status), %{})

        # Nothing at the gateway. At the server, every port that an entry
        # naming it too asks for: the tag, the two ranges, the grant.
        assert given(edges, @gateway) == []
        assert given(edges, @server) == [1, 4, 7, 8]
      end
    end

    # A rule from the gateway is not this rule's business.
    test "and a rule whose source is the gateway is compiled as it was", %{compiled: compiled} do
      for status <- [:declared, :approved] do
        assert {@gateway, @server, 6, {22, 22}} in compiled.(status, %{})
      end
    end

    # What a rule from the gateway is given that no other source is, a port
    # only the gateway may reach, it is given as the gateway whose listener is
    # approved. A node whose listener is only declared is kept out of every
    # destination by this rule and is given nothing by it.
    test "and a rule from a gateway that is only declared is not given a port that is the " <>
           "gateway's alone",
         ctx do
      [_gateway, _laptop, server] = Enum.map(ctx.grants, & &1.node_id)

      runner = %NodeService{
        id: UUIDv7.generate(),
        node_id: server,
        organization_id: hd(ctx.grants).organization_id,
        kind: :vmrunner,
        port: 22,
        status: :approved
      }

      from_gateway = fn status ->
        ctx.parsed
        |> Compiler.compile(%{
          grants: ctx.grants,
          services: [ctx.listener.(status), runner],
          platform_machines: MapSet.new()
        })
        |> Enum.filter(&match?({@gateway, @server, 6, {22, 22}}, &1))
      end

      assert from_gateway.(:approved) == [{@gateway, @server, 6, {22, 22}}]
      assert from_gateway.(:declared) == []
    end

    # An export leaves the gateway out as a rule does, from the moment its
    # listener is declared.
    test "an export that names it exports nothing of it, while its listener is declared or " <>
           "approved",
         ctx do
      [gateway, laptop, server] = Enum.map(ctx.grants, & &1.node_id)
      org = hd(ctx.grants).organization

      {:ok, decoded} =
        HuJSON.parse("""
        {
          "tagOwners": { "tag:edge": ["*"] },
          "exports": [
            { "to": "consumer", "ip": ["tcp:8"],
              "dst": ["gateway", "tag:edge", "fd06:6e7:0:1::1", "fd06:6e7:0:1::/80"] }
          ]
        }
        """)

      {:ok, parsed} = Validator.validate(decoded, org.overlay_prefix)

      exported = fn status ->
        parsed
        |> Compiler.compile_exports("consumer", %{
          grants: ctx.grants,
          platform_machines: MapSet.new(),
          services: [ctx.listener.(status)]
        })
        |> Map.keys()
        |> Enum.sort()
      end

      others = Enum.sort([laptop, server])

      assert exported.(:declared) == others
      assert exported.(:approved) == others
      assert exported.(:removed) == Enum.sort([gateway | others])
    end

    test "once its listener is removed the node is a node like any other", ctx do
      assert given(ctx.compiled.(:removed, %{}), @gateway) == [1, 2, 3, 4, 5, 6, 7, 8]
      assert ctx.named.(:removed) == []
    end

    # What the report compiles against: as releases before the rule did. An
    # approved gateway was given what a rule asked for by any name but `*`,
    # and one that was only declared was no gateway at all.
    test "`:gateway_as_named` compiles as releases before the rule did", %{compiled: compiled} do
      for status <- [:declared, :approved] do
        before = compiled.(status, %{gateway_as_named: true})
        assert given(before, @gateway) == [1, 2, 3, 4, 5, 6, 7, 8]
        assert given(before, @server) == [1, 4, 7, 8]
        assert before -- compiled.(status, %{}) == Enum.filter(before, &(elem(&1, 1) == @gateway))
        assert compiled.(status, %{}) -- before == []
      end
    end

    # To those releases a node whose listener was only declared was no
    # gateway, and `*` reached it as it reached any node. The report does not
    # ask for that, since it compiles a network as it is rendered, but the
    # option is what they did and not what the report asks.
    test "`:gateway_as_named` has `*` reach a node whose gateway listener is only declared",
         ctx do
      org = hd(ctx.grants).organization

      {:ok, decoded} =
        HuJSON.parse(~s({ "acls": [ { "action": "accept", "proto": "tcp",
                           "src": ["laptop"], "dst": ["*:9"] } ] }))

      {:ok, parsed} = Validator.validate(decoded, org.overlay_prefix)

      at_gateway = fn status, opts ->
        parsed
        |> Compiler.compile(
          Map.merge(
            %{
              grants: ctx.grants,
              services: [ctx.listener.(status)],
              platform_machines: MapSet.new()
            },
            opts
          )
        )
        |> given(@gateway)
      end

      assert at_gateway.(:declared, %{gateway_as_named: true}) == [9]
      assert at_gateway.(:approved, %{gateway_as_named: true}) == []
      assert at_gateway.(:declared, %{}) == []
      assert at_gateway.(:approved, %{}) == []
    end

    test "`naming_the_gateway/2` lists each entry that names it, with what a destination loses",
         %{named: named} do
      for status <- [:declared, :approved] do
        lost = fn port -> [{@laptop, @gateway, 6, {port, port}}] end

        assert named.(status) == [
                 %{
                   path: "$.acls[0].dst[0]",
                   selector: "tag:edge",
                   side: :dst,
                   others: 1,
                   at_gateway: lost.(1)
                 },
                 %{
                   path: "$.acls[0].dst[1]",
                   selector: "group:edge",
                   side: :dst,
                   others: 0,
                   at_gateway: lost.(2)
                 },
                 %{
                   path: "$.acls[0].dst[2]",
                   selector: "door",
                   side: :dst,
                   others: 0,
                   at_gateway: lost.(3)
                 },
                 %{
                   path: "$.acls[0].dst[3]",
                   selector: "all",
                   side: :dst,
                   others: 2,
                   at_gateway: lost.(4)
                 },
                 %{
                   path: "$.acls[0].dst[4]",
                   selector: "gateway",
                   side: :dst,
                   others: 0,
                   at_gateway: lost.(5)
                 },
                 %{
                   path: "$.acls[0].dst[5]",
                   selector: "fd06:6e7:0:1::1/128",
                   side: :dst,
                   others: 0,
                   at_gateway: lost.(6)
                 },
                 %{
                   path: "$.acls[0].dst[6]",
                   selector: "fd06:6e7:0:1::/80",
                   side: :dst,
                   others: 2,
                   at_gateway: lost.(7)
                 },
                 %{
                   path: "$.acls[1].src[0]",
                   selector: "gateway",
                   side: :src,
                   others: 0,
                   at_gateway: []
                 },
                 %{
                   path: "$.grants[0].dst[0]",
                   selector: "door",
                   side: :dst,
                   others: 0,
                   at_gateway: lost.(8)
                 }
               ]
      end
    end
  end

  describe "Tester.run/3" do
    test "passes and fails inline tests including synthetic users/hosts before devices enroll" do
      org = org_fixture(1)

      raw = """
      {
        "groups": { "group:eng": ["ada@example.com"] },
        "hosts": { "staging-db": "fd06:6e7:0:1::12" },
        "acls": [
          { "action": "accept", "proto": "tcp", "src": ["group:eng"], "dst": ["staging-db:5432"] }
        ],
        "tests": [
          { "src": "ada@example.com", "accept": ["staging-db:5432"], "deny": ["staging-db:22"] },
          { "src": "bob@example.com", "deny": ["staging-db:5432"] }
        ]
      }
      """

      {:ok, decoded} = HuJSON.parse(raw)
      {:ok, parsed} = Validator.validate(decoded, org.overlay_prefix)

      assert {:ok, 2} =
               Tester.run(parsed, org, %{
                 grants: [],
                 claims: %{},
                 platform_machines: MapSet.new(),
                 services: [],
                 subjects_by_handle: %{}
               })

      bad_raw = """
      {
        "groups": { "group:eng": ["ada@example.com"] },
        "hosts": { "staging-db": "fd06:6e7:0:1::12" },
        "acls": [
          { "action": "accept", "proto": "tcp", "src": ["group:eng"], "dst": ["staging-db:5432"] }
        ],
        "tests": [
          { "src": "bob@example.com", "accept": ["staging-db:5432"] }
        ]
      }
      """

      {:ok, bad_decoded} = HuJSON.parse(bad_raw)
      {:ok, bad_parsed} = Validator.validate(bad_decoded, org.overlay_prefix)

      assert {:error, [%{path: "$.tests[0].accept"}]} =
               Tester.run(bad_parsed, org, %{
                 grants: [],
                 claims: %{},
                 platform_machines: MapSet.new(),
                 services: [],
                 subjects_by_handle: %{}
               })
    end
  end

  describe "Policies ledger, ETag concurrency, and rebuild" do
    test "set, ETag check, clear, and ledger rebuild round-trip cleanly" do
      org =
        %Network{
          id: UUIDv7.generate(),
          name: "Policy Org",
          slug: "policy-org-#{System.unique_integer([:positive])}",
          overlay_prefix: Prefix.for_index(100 * 0x10000)
        }
        |> Repo.insert!()

      actor = Actor.new(:user, id: UUIDv7.generate(), display: "Ada")
      assert %NetworkPolicy{raw_policy: nil, etag: "empty", revision: 0} = Policies.get(org.id)

      raw1 = """
      {
        // allow self
        "acls": [
          { "action": "accept", "src": ["autogroup:member"], "dst": ["autogroup:self:*"] }
        ]
      }
      """

      assert {:error, :etag_mismatch} = Policies.set(actor, org, raw1, expected_etag: "wrong")

      assert {:ok, %NetworkPolicy{revision: 1, etag: etag1, raw_policy: ^raw1},
              %{tests_passed: 0}} =
               Policies.set(actor, org, raw1, expected_etag: "empty")

      assert {:error, :etag_mismatch} = Policies.set(actor, org, raw1, expected_etag: "empty")

      assert {:ok, %NetworkPolicy{revision: 2, raw_policy: nil, etag: "empty"}} =
               Policies.clear(actor, org, expected_etag: etag1)

      # Rebuild projection from ledger events
      Repo.delete_all(NetworkPolicy)

      assert {:ok, %NetworkPolicy{revision: 2, raw_policy: nil, etag: "empty"}} =
               Ledger.rebuild(NetworkPolicyEvent.ledger_spec(), org.id, organization_id: org.id)
    end

    test "Subject handle uniqueness ignores removed subjects" do
      {:ok, tenant, _cred} =
        Tenants.create("policy-handle-test-#{System.unique_integer([:positive])}")

      tenant_id = tenant.id
      id1 = UUIDv7.generate()
      id2 = UUIDv7.generate()

      assert {:ok, s1} =
               Subjects.put(%{
                 id: id1,
                 kind: "user",
                 label: "ada",
                 handle: "Ada@Example.COM",
                 tenant_id: tenant_id
               })

      assert s1.handle == "ada@example.com"

      # Duplicate live handle in same tenant fails
      assert {:error, %Ecto.Changeset{}} =
               Subjects.put(%{
                 id: id2,
                 kind: "user",
                 label: "ada2",
                 handle: "ada@example.com",
                 tenant_id: tenant_id
               })

      # Removing s1 frees the handle
      assert {:ok, removed} = Subjects.remove(s1)
      assert is_nil(removed.handle)

      assert {:ok, s2} =
               Subjects.put(%{
                 id: id2,
                 kind: "user",
                 label: "ada2",
                 handle: "ada@example.com",
                 tenant_id: tenant_id
               })

      assert s2.handle == "ada@example.com"
    end
  end
end
