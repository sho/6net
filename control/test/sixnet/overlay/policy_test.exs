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

      edges = Compiler.compile(parsed, %{grants: grants, claims: claims, services: services})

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
