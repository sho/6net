defmodule Sixnet.Overlay.PolicyGroupMembersTest do
  @moduledoc """
  What a group may hold: people, and no group, autogroup, tag or link.

  A member is checked as it is stored, without the space around it. A stored
  policy is read by the same rule: whatever reads one reads a member that a
  group cannot hold as if it were not there, and looks up no more than the
  entries of its rules and the members of the groups they name.
  """

  use SixnetWeb.ConnCase, async: true

  import Sixnet.OrgLinkFixtures
  import SixnetWeb.ApiHelpers

  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.NetworkPolicy
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.Policies
  alias Sixnet.Overlay.Policy.Compiler
  alias Sixnet.Overlay.Policy.Tester
  alias Sixnet.Overlay.Policy.Validator
  alias Sixnet.Overlay.Prefix
  alias Sixnet.Overlay.Render
  alias Sixnet.Repo

  @nested "nested groups are not supported"
  @no_person "group members must be user identifiers"

  # What a group cannot hold, and what it is refused with.
  @refused %{
    "group:g" => @nested,
    "group:other" => @nested,
    "autogroup:member" => @no_person,
    "autogroup:self" => @no_person,
    "tag:a" => @no_person,
    "link:prov/*" => @no_person,
    "link:prov/d9" => @no_person
  }

  @prefix Prefix.for_index(2 * 0x10000)
  @network %Network{id: UUIDv7.generate(), slug: "acme", name: "a", overlay_prefix: @prefix}
  @link UUIDv7.generate()
  @ada %{user_id: UUIDv7.generate(), handle: "ada@example.com"}
  @bob %{user_id: UUIDv7.generate(), handle: "bob@example.com"}

  # Far more than reading any policy here holds.
  setup do
    Process.flag(:max_heap_size, %{size: 50_000_000, kill: true, error_logger: false})
    :ok
  end

  # ── A document ────────────────────────────────────────────────────────────

  test "a member is refused with space around it as without, at a save and at a check" do
    credential = credential!()
    path = "/networks/#{network!(credential)}/policy"

    for {member, message} <- @refused,
        written <- [member, " #{member}", "#{member} ", "\t#{member}\n"] do
      policy = Jason.encode!(%{"groups" => %{"group:g" => ["ada@example.com", written]}})

      for {method, path} <- [{:put, path}, {:post, path <> "/validate"}] do
        answer = call!(credential, method, path, 422, %{policy: policy})

        assert %{
                 "error" => "invalid_policy",
                 "diagnostics" => [
                   %{
                     "path" => "$.groups.group:g[1]",
                     "code" => "invalid",
                     "message" => ^message
                   }
                 ]
               } = answer
      end
    end

    assert %{"policy" => nil, "revision" => 0} = call!(credential, :get, path, 200)
  end

  test "a person is stored without the space around them" do
    document = %{"groups" => %{"group:g" => [" ada@example.com\t", "\nuser:x ", " * "]}}

    assert {:ok, %{"groups" => %{"group:g" => ["ada@example.com", "user:x", "*"]}}} =
             Validator.validate(document, @prefix)
  end

  test "a test's source is checked as it is stored" do
    for src <- ["*", "group:g", "autogroup:member", "autogroup:self", "link:prov/*"],
        written <- [src, " #{src}", "#{src}\n"] do
      document = %{
        "groups" => %{"group:g" => ["ada@example.com"]},
        "tests" => [%{"src" => written, "accept" => ["d1:22"]}]
      }

      assert {:error,
              [%{path: "$.tests[0].src", message: "test src must name a specific" <> _rest}]} =
               Validator.validate(document, @prefix)
    end
  end

  # ── A stored policy ───────────────────────────────────────────────────────

  # Two devices of Ada's, two of Bob's, one of nobody's with the tag, and one
  # that a link brings.
  defp devices do
    [
      device(1, @ada),
      device(2, @ada),
      device(3, @bob),
      device(4, @bob),
      device(5, nil, tags: ["tag:a"]),
      device(9, nil, link_id: @link, dns_label: "d9.prov")
    ]
  end

  defp device(index, claim, fields \\ []) do
    grant = %NodeGrant{
      id: UUIDv7.generate(),
      node_id: UUIDv7.generate(),
      organization_id: @network.id,
      organization: @network,
      host_index: index,
      dns_label: "d#{index}",
      tags: [],
      status: :active
    }

    {struct!(grant, fields), claim}
  end

  defp opts(devices) do
    grants = Enum.map(devices, &elem(&1, 0))
    guest = List.last(grants)

    %{
      grants: grants,
      claims: for({grant, %{} = claim} <- devices, into: %{}, do: {grant.node_id, claim}),
      services: [],
      platform_machines: MapSet.new(),
      links_by_id: %{@link => %{provider_slug: "prov"}},
      link_ceilings: %{{@link, guest.node_id} => [{nil, {0, 65_535}}]},
      subjects_by_handle: Map.new([@ada, @bob], &{&1.handle, %{id: &1.user_id}}),
      link_places: []
    }
  end

  # The group as a source, as a destination of each kind of rule and in an
  # export, as the policy is stored.
  defp stored(members) do
    ports = [[22, 22]]
    ips = [%{"proto" => 6, "port_ranges" => ports}]

    tests =
      for {side, device} <- [
            {"accept", "d1"},
            {"deny", "d3"},
            {"deny", "d5"},
            {"deny", "link:prov/d9"}
          ] do
        target = %{"raw" => "#{device}:22", "target" => device, "port" => 22}

        Map.merge(%{"src" => "d2", "proto" => 6, "accept" => [], "deny" => []}, %{
          side => [target]
        })
      end

    %{
      "groups" => %{"group:g" => members, "group:other" => [@bob.handle]},
      "hosts" => %{},
      "tagOwners" => %{"tag:a" => ["*"]},
      "acls" => [
        %{
          "action" => "accept",
          "proto" => 6,
          "src" => ["group:g"],
          "dst" => [%{"target" => "group:g", "port_ranges" => ports}]
        }
      ],
      "grants" => [%{"src" => ["*"], "dst" => ["group:g"], "ip" => ips}],
      "exports" => [%{"to" => "other", "dst" => ["group:g"], "ip" => ips}],
      "tests" => tests
    }
  end

  # Everything that is read from a policy.
  defp read(policy, opts) do
    rendered = fn node_id ->
      Render.filters_v2_for(%{
        reach_grants: [],
        grants: opts.grants,
        services: [],
        policies: %{@network.id => policy},
        claims: %{@network.id => opts.claims},
        platform_machines: %{@network.id => opts.platform_machines},
        links_by_org: %{@network.id => opts.links_by_id},
        link_ceilings_by_org: %{@network.id => opts.link_ceilings},
        node_id: node_id,
        now: DateTime.utc_now()
      })
    end

    %{
      edges: policy |> Compiler.compile(opts) |> Enum.sort(),
      count: Compiler.count(policy, opts),
      exports: Compiler.compile_exports(policy, "other", opts),
      tests: Tester.run(policy, @network, opts),
      map: rendered.(nil),
      rules: Map.new(opts.grants, &{&1.node_id, rendered.(&1.node_id)})
    }
  end

  for member <- Map.keys(@refused) do
    test "a stored policy reads #{member} in a group as nobody" do
      opts = opts(devices())
      without = read(stored([@ada.handle]), opts)

      assert without.tests == {:ok, 4}
      assert without.count > 0
      assert map_size(without.exports) == 2

      # Before the person, after them, and on both sides.
      for members <- [
            [unquote(member), @ada.handle],
            [@ada.handle, unquote(member)],
            [unquote(member), @ada.handle, unquote(member)]
          ] do
        assert read(stored(members), opts) == without
      end

      assert %{edges: [], count: 0, map: []} = read(stored([unquote(member)]), opts)
    end
  end

  # Or there would be nothing to leave out above.
  test "each of them names a device where it is an entry of a rule" do
    opts = opts(devices())
    ada = read(stored([@ada.handle]), opts)

    for selector <- ["group:other", "autogroup:member", "autogroup:self", "tag:a", "link:prov/*"] do
      policy = put_in(stored([@ada.handle]), ["grants", Access.at(0), "dst"], [selector])
      assert Enum.any?(Compiler.compile(policy, opts), &(&1 not in ada.edges)), selector
    end
  end

  test "what a policy looks up is its rules' entries and their groups' members" do
    opts = opts(devices())
    people = [@ada.handle, @bob.handle]

    groups = %{
      "group:one" => ["group:two", "group:three" | people],
      "group:two" => ["group:three" | people],
      "group:three" => people
    }

    rule = %{
      "src" => ["group:one", "group:two"],
      "dst" => ["d5"],
      "ip" => [%{"proto" => 6, "port_ranges" => [[22, 22]]}]
    }

    cidrs = MapSet.new(opts.grants, &"#{Render.address(&1)}/128")
    asked = %{from: cidrs, to: cidrs, proto: 6, ports: [22]}

    looked_up = fn groups ->
      steps = :counters.new(1, [])
      step = fn -> :counters.add(steps, 1, 1) end

      opened =
        %{stored([]) | "groups" => groups, "acls" => [], "grants" => [rule]}
        |> Compiler.prepare(opts)
        |> Compiler.opened_from(%{grants: [], claims: %{}}, asked, step)

      assert [{[{22, 22}], [_the_tagged_device]}] = opened
      :counters.get(steps, 1)
    end

    assert looked_up.(groups) ==
             looked_up.(Map.new(groups, fn {name, _held} -> {name, people} end))
  end

  test "a network whose stored policy holds each of them is rendered, and drawn, by the rest" do
    ctx = linked!()
    slug = ctx.partner_org.slug
    bobs = node!(ctx.acme, %{user_id: member!(ctx.cred, ctx.acme)})
    settle()

    guests = for guest <- ctx.guests, do: "#{guest_address(guest)}/128"

    # Between the devices of whom the group names, and from them to every one.
    grant = %{
      "src" => ["group:g"],
      "dst" => ["group:g"],
      "ip" => [%{"proto" => 6, "port_ranges" => [[5432, 5432]]}]
    }

    read = fn members ->
      policy = %{
        "groups" => %{"group:g" => members},
        "hosts" => %{},
        "tagOwners" => %{},
        "acls" => [],
        "grants" => [grant, %{grant | "dst" => ["*"]}],
        "exports" => [],
        "tests" => []
      }

      NetworkPolicy
      |> Repo.get_by!(organization_id: ctx.acme)
      |> Ecto.Changeset.change(parsed_policy: policy)
      |> Repo.update!()

      for id <- [bobs, ctx.ada_laptop | ctx.hosts], do: render(id)
      base = "/networks/#{ctx.acme}"

      %{
        admitted:
          for {node, place} <- [{bobs, bobs}, {hd(ctx.hosts), hd(ctx.hosts)}] do
            admits(node, address!(ctx.acme, place))
          end,
        map: call!(ctx.cred, :get, base <> "/map", 200)["connections"],
        checks:
          for to <- [bobs | ctx.hosts], from <- [ctx.ada_laptop, bobs], from != to do
            asked = "/check?from=#{from}&to=#{to}&port=5432&proto=tcp"
            call!(ctx.cred, :get, base <> asked, 200)["allowed"]
          end,
        to_the_links: Policies.edges_to(ctx.acme_org, guests)
      }
    end

    without = read.(["ada@acme.test"])
    assert without.checks == [true, false, false]
    assert [[_from_ada], []] = without.admitted
    assert without.to_the_links == {:ok, []}
    assert without.map != []

    held = ["group:g", "autogroup:member", "autogroup:self", "tag:a", "link:#{slug}/*"]
    assert read.(["ada@acme.test" | held]) == without
    assert read.(held ++ ["ada@acme.test"]) == without
  end
end
