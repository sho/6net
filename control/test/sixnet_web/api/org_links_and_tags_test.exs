defmodule SixnetWeb.Api.OrgLinksAndTagsTest do
  use SixnetWeb.ConnCase, async: true
  use Oban.Testing, repo: Sixnet.Repo

  import Sixnet.OverlayFixtures
  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.Render
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Repo

  setup do
    platform!()
    cred = credential!()
    acme = network!(cred)
    partner = network!(cred)

    acme_org = Repo.get!(Network, acme)
    partner_org = Repo.get!(Network, partner)

    ada_id = UUIDv7.generate()
    bob_id = UUIDv7.generate()
    ops_id = UUIDv7.generate()

    call!(cred, :put, "/people/#{ada_id}", 200, %{label: "ada", handle: "ada@acme.test"})
    call!(cred, :put, "/people/#{bob_id}", 200, %{label: "bob", handle: "bob@both.test"})
    call!(cred, :put, "/people/#{ops_id}", 200, %{label: "ops", handle: "ops@partner.test"})

    call!(cred, :put, "/networks/#{acme}/members/#{ada_id}", 200)
    call!(cred, :put, "/networks/#{acme}/members/#{bob_id}", 200)
    call!(cred, :put, "/networks/#{partner}/members/#{bob_id}", 200)
    call!(cred, :put, "/networks/#{partner}/members/#{ops_id}", 200)

    gateway_fixture(Actor.new(:user, id: ada_id, network_id: acme, role: :manage))
    gateway_fixture(Actor.new(:user, id: ops_id, network_id: partner, role: :manage))

    ada_laptop = node!(acme, %{user_id: ada_id})
    ada_phone = node!(acme, %{user_id: ada_id})
    bob_laptop = node!(acme, %{user_id: bob_id})
    # Give bob's laptop a direct grant in partner too (multi-org device)
    {:ok, _} =
      Sixnet.Overlay.Grants.grant(
        Actor.system(:test),
        Repo.get!(Sixnet.Overlay.Node, bob_laptop),
        partner_org
      )

    partner_db_machine = machine!(cred, partner)
    partner_db = node!(partner, %{machine_id: partner_db_machine})

    %{
      cred: cred,
      acme: acme,
      acme_slug: acme_org.slug,
      partner: partner,
      partner_slug: partner_org.slug,
      ada_id: ada_id,
      bob_id: bob_id,
      ops_id: ops_id,
      ada_laptop: ada_laptop,
      ada_phone: ada_phone,
      bob_laptop: bob_laptop,
      partner_db: partner_db
    }
  end

  test "orthogonal tags preserve user ownership, enforce tagOwners, and emit validation warnings",
       ctx do
    %{
      cred: cred,
      acme: acme,
      ada_id: ada_id,
      bob_id: bob_id,
      ada_laptop: ada_laptop,
      ada_phone: ada_phone
    } = ctx

    policy = """
    {
      "groups": {
        "group:ops": ["ada@acme.test"],
        "group:empty": [],
        "group:typo": ["ghost@acme.test"]
      },
      "tagOwners": {
        "tag:dev": ["group:ops"]
      },
      "grants": [
        { "src": ["autogroup:member"], "dst": ["autogroup:self"], "ip": ["tcp:22", "icmpv6:*"] },
        { "src": ["group:ops"], "dst": ["tag:dev"], "ip": ["tcp:8080"] }
      ],
      "tests": [
        { "src": "ada@acme.test", "proto": "tcp", "accept": ["tag:dev:8080"], "deny": ["tag:dev:9000"] }
      ]
    }
    """

    # Validate reports non-fatal warnings for empty group + unmatched handle
    val = call!(cred, :post, "/networks/#{acme}/policy/validate", 200, %{policy: policy})
    assert val["valid"] == true
    assert val["tests_passed"] == 1
    codes = Enum.map(val["warnings"], & &1["code"])
    assert "empty_group" in codes
    assert "unmatched_selector" in codes

    # Save policy
    saved = call!(cred, :put, "/networks/#{acme}/policy", 200, %{policy: policy})
    assert saved["revision"] == 1

    # Bob is NOT in group:ops -> 403 tag_not_allowed
    refused =
      call!(
        cred,
        :put,
        "/networks/#{acme}/nodes/#{ada_laptop}/tags",
        403,
        %{tags: ["tag:dev"]},
        acting(bob_id)
      )

    assert refused["error"] == "tag_not_allowed"

    # Ada IS in group:ops -> succeeds
    tagged =
      call!(
        cred,
        :put,
        "/networks/#{acme}/nodes/#{ada_laptop}/tags",
        200,
        %{tags: ["tag:dev"]},
        acting(ada_id)
      )

    assert tagged["tags"] == ["tag:dev"]

    # GET /networks/:id/nodes exposes org-scoped tags for each node
    %{"nodes" => nodes} = call!(cred, :get, "/networks/#{acme}/nodes", 200)
    laptop_entry = Enum.find(nodes, &(&1["node_id"] == ada_laptop))
    phone_entry = Enum.find(nodes, &(&1["node_id"] == ada_phone))
    assert laptop_entry["tags"] == ["tag:dev"]
    assert phone_entry["tags"] == []

    # Orthogonal ownership: ada_laptop is tagged AND STILL belongs to Ada (autogroup:self works!)
    self_check =
      call!(
        cred,
        :get,
        "/networks/#{acme}/check?from=#{ada_phone}&to=#{ada_laptop}&port=22&proto=tcp",
        200
      )

    assert self_check["allowed"] == true

    # Tag rule also works
    tag_check =
      call!(
        cred,
        :get,
        "/networks/#{acme}/check?from=#{ada_phone}&to=#{ada_laptop}&port=8080&proto=tcp",
        200
      )

    assert tag_check["allowed"] == true
  end

  test "bilateral org link projects guest grant, intersects export ceiling, provides MagicDNS, and revokes cleanly",
       ctx do
    %{
      cred: cred,
      acme: acme,
      acme_slug: acme_slug,
      partner: partner,
      partner_slug: partner_slug,
      ops_id: ops_id,
      ada_laptop: ada_laptop,
      bob_laptop: bob_laptop,
      partner_db: partner_db
    } = ctx

    # 1. Partner tags its DB node and configures exports ceiling (tcp:5432 ONLY) for acme
    partner_policy = """
    {
      "tagOwners": { "tag:shared-db": ["*"] },
      "exports": [
        { "to": "#{acme_slug}", "dst": ["tag:shared-db"], "ip": ["tcp:5432"] }
      ]
    }
    """

    saved_partner =
      call!(cred, :put, "/networks/#{partner}/policy", 200, %{policy: partner_policy})

    assert Enum.any?(saved_partner["warnings"], &(&1["code"] == "unlinked_export_target"))

    call!(
      cred,
      :put,
      "/networks/#{partner}/nodes/#{partner_db}/tags",
      200,
      %{tags: ["tag:shared-db"]},
      acting(ops_id)
    )

    # 2. Bilateral handshake: partner offers -> acme accepts
    %{"link" => %{"id" => link_id, "status" => "pending"}, "token" => token} =
      call!(cred, :post, "/networks/#{partner}/links", 201, %{consumer_slug: acme_slug})

    accepted = call!(cred, :post, "/networks/#{acme}/links/accept", 200, %{token: token})
    assert accepted["id"] == link_id
    assert accepted["status"] == "active"

    # Projected guest NodeGrant now exists in acme's /64
    guest_grant =
      NodeGrant
      |> Repo.get_by!(node_id: partner_db, organization_id: acme)
      |> Repo.preload(:organization)

    assert guest_grant.link_id == link_id
    assert guest_grant.status == :active
    assert String.ends_with?(guest_grant.dns_label, ".#{partner_slug}")
    guest_addr = Render.address(guest_grant)

    # 3. Acme grants `*` on `*` locally — guest grant MUST NOT match `*`!
    broad_acme = """
    {
      "grants": [
        { "src": ["*"], "dst": ["*"], "ip": ["*"] }
      ]
    }
    """

    call!(cred, :put, "/networks/#{acme}/policy", 200, %{policy: broad_acme})

    blocked_by_isolation =
      call!(
        cred,
        :get,
        "/networks/#{acme}/check?from=#{ada_laptop}&to=#{partner_db}&port=5432&proto=tcp",
        200
      )

    assert blocked_by_isolation["allowed"] == false

    # 4. Acme explicitly grants ada access to link:<partner>/* on tcp:5432 AND tcp:22
    #    Provider ceiling allows ONLY 5432 -> 5432 allowed, 22 denied!
    linked_acme = """
    {
      "grants": [
        {
          "src": ["ada@acme.test", "bob@both.test"],
          "dst": ["link:#{partner_slug}/*"],
          "ip": ["tcp:5432", "tcp:22"]
        }
      ]
    }
    """

    call!(cred, :put, "/networks/#{acme}/policy", 200, %{policy: linked_acme})

    allowed_5432 =
      call!(
        cred,
        :get,
        "/networks/#{acme}/check?from=#{ada_laptop}&to=#{partner_db}&port=5432&proto=tcp",
        200
      )

    assert allowed_5432["allowed"] == true
    assert allowed_5432["basis"] == "acl_policy"

    denied_22 =
      call!(
        cred,
        :get,
        "/networks/#{acme}/check?from=#{ada_laptop}&to=#{partner_db}&port=22&proto=tcp",
        200
      )

    assert denied_22["allowed"] == false

    # 5. Render worlds and check MagicDNS niceties
    assert :ok = perform_job(RenderWorker, %{node_id: ada_laptop})
    assert :ok = perform_job(RenderWorker, %{node_id: bob_laptop})
    assert :ok = perform_job(RenderWorker, %{node_id: partner_db})

    ada_world =
      call!(cred, :get, "/networks/#{acme}/nodes/#{ada_laptop}/world", 200)["world"]["rendered"]

    bob_world =
      call!(cred, :get, "/networks/#{acme}/nodes/#{bob_laptop}/world", 200)["world"]["rendered"]

    db_world =
      call!(cred, :get, "/networks/#{partner}/nodes/#{partner_db}/world", 200)["world"][
        "rendered"
      ]

    base_domain = ada_world["base_domain"]
    expected_alias = "#{guest_grant.dns_label}.#{base_domain}"

    # Ada (only in acme) gets the canonical provider FQDN alias pointing to acme's guest /128
    assert %{"name" => ^expected_alias, "addr" => ^guest_addr} =
             Enum.find(ada_world["dns"], &(&1["name"] == expected_alias))

    # Bob (directly in BOTH acme and partner) does NOT get a conflicting partner FQDN alias
    refute Enum.any?(bob_world["dns"], &(&1["name"] == expected_alias))

    # Provider DB node gets the guest address and acme-scoped FQDN in its World
    assert guest_addr in db_world["addresses"]

    assert Enum.any?(
             db_world["names"],
             &(&1["org"] == acme_slug and &1["label"] == guest_grant.dns_label)
           )

    # 6. Revoking the link from partner immediately deactivates the guest grant and drops access
    revoked = call!(cred, :delete, "/networks/#{partner}/links/#{link_id}", 200)
    assert revoked["status"] == "revoked"

    assert Repo.get!(NodeGrant, guest_grant.id).status == :inactive

    denied_after_revoke =
      call!(
        cred,
        :get,
        "/networks/#{acme}/check?from=#{ada_laptop}&to=#{partner_db}&port=5432&proto=tcp",
        200
      )

    assert denied_after_revoke["allowed"] == false
  end
end
