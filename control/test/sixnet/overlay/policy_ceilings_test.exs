defmodule Sixnet.Overlay.PolicyCeilingsTest do
  @moduledoc """
  What a link lets through: of the ports a policy opens at a device that is
  there by a link, those the device's own organization exports.

  That holds however a rule comes to name the device. Only a `link:` selector
  in a rule names one. A stored policy may have one in a group too, where it
  names nobody.

  The comparison is the long way: every opening of the rules met with every
  entry of what is exported. On random policies the renderer's rules are the
  long way's, entry for entry and in the same order; the count is how many
  edges the long way has; and a test is answered as they answer it.

  A compile and the tests of a policy merge the ranges of each side before the
  two meet, and the count is worked out from the ranges' ends, so the last
  tests count work: it goes with what the two sides hold and not with the one
  times the other, nor with the devices times what is not exported.
  """

  use ExUnit.Case, async: true

  import Bitwise

  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.Policy.Compiler
  alias Sixnet.Overlay.Policy.Tester
  alias Sixnet.Overlay.Policy.Validator
  alias Sixnet.Overlay.Prefix
  alias Sixnet.Overlay.Render

  @prefix Prefix.for_index(2 * 0x10000)
  @network %Network{id: UUIDv7.generate(), slug: "acme", name: "a", overlay_prefix: @prefix}
  @link UUIDv7.generate()

  # The devices of the organization's own, and those there by the link. They
  # are in the same prefixes, and some of either carry the same tag.
  @indices [1, 2, 7, 8, 255, 256, 0x10000]
  @guests [500, 501, 502]

  defp device(index, link_id \\ nil) do
    %NodeGrant{
      id: UUIDv7.generate(),
      node_id: UUIDv7.generate(),
      organization_id: @network.id,
      organization: @network,
      host_index: index,
      dns_label: if(link_id, do: "d#{index}.prov", else: "d#{index}"),
      tags: if(link_id || index in [2, 256], do: ["tag:t"], else: []),
      link_id: link_id,
      status: :active
    }
  end

  defp tuple(%{host_index: index}) do
    %Postgrex.INET{address: address} = Prefix.address(@prefix, index)
    address
  end

  defp cidr(device), do: "#{:inet.ntoa(tuple(device))}/128"

  defp parsed!(document) do
    {:ok, policy} = Validator.validate(document, @prefix)
    policy
  end

  defp rendered(policy, devices, ceilings, node, claims \\ %{}) do
    Render.filters_v2_for(%{
      reach_grants: [],
      grants: devices,
      services: [],
      policies: %{@network.id => policy},
      claims: %{@network.id => claims},
      platform_machines: %{@network.id => MapSet.new()},
      links_by_org: %{@network.id => %{@link => %{provider_slug: "prov"}}},
      link_ceilings_by_org: %{@network.id => ceilings},
      node_id: node && node.node_id,
      now: DateTime.utc_now()
    })
  end

  defp opts(devices, ceilings) do
    %{
      grants: devices,
      claims: %{},
      services: [],
      platform_machines: MapSet.new(),
      links_by_id: %{@link => %{provider_slug: "prov"}},
      link_ceilings: ceilings
    }
  end

  # The policy as the validator makes it, with members in its group that the
  # validator does not take.
  defp stored(policy, members), do: update_in(policy["groups"]["group:g"], &(&1 ++ members))

  # ── The long way ──────────────────────────────────────────────────────────

  # Every edge, as often as the rules and the exports give it. A guest is no
  # source, by whatever name.
  defp the_long_way(policy, devices, ceilings) do
    for rule <- policy["acls"] ++ policy["grants"],
        src <- rule["src"] |> Enum.flat_map(&named(&1, policy, devices)) |> Enum.uniq(),
        is_nil(src.link_id),
        {target, caps} <- openings(rule),
        dst <- target |> named(policy, devices) |> Enum.uniq(),
        src != dst,
        cap <- caps,
        {proto, range} <- let_through(cap, dst, ceilings),
        do: {{cidr(src), cidr(dst), proto}, range}
  end

  # A node's rules of them, or every node's, as a render writes them.
  defp rules(edges, node) do
    edges
    |> Enum.filter(fn {{src, dst, _proto}, _range} ->
      is_nil(node) or cidr(node) in [src, dst]
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.map(fn {{src, dst, proto}, ranges} ->
      ports = for {first, last} <- Compiler.merge_port_ranges(ranges), do: [first, last]
      rule = %{"src" => src, "dst" => dst, "port_ranges" => ports}
      if proto, do: Map.put(rule, "protos", [proto]), else: rule
    end)
    |> Enum.sort_by(&{&1["src"], &1["dst"], &1["protos"] || [], &1["port_ranges"]})
  end

  defp openings(%{"ip" => ips, "dst" => dsts}) do
    caps =
      for %{"proto" => proto, "port_ranges" => ranges} <- ips,
          [a, b] <- ranges,
          do: {proto, {a, b}}

    for dst <- dsts, do: {dst, caps}
  end

  defp openings(%{"proto" => proto, "dst" => dsts}) do
    for %{"target" => target, "port_ranges" => ranges} <- dsts,
        do: {target, for([a, b] <- ranges, do: {proto, {a, b}})}
  end

  defp named("*", _policy, devices), do: Enum.filter(devices, &is_nil(&1.link_id))
  defp named("link:prov/*", _policy, devices), do: Enum.filter(devices, & &1.link_id)

  defp named("link:prov/" <> label, _policy, devices),
    do: Enum.filter(devices, &(&1.dns_label == "#{label}.prov"))

  defp named("group:" <> _ = group, policy, devices),
    do:
      policy["groups"][group]
      |> Enum.reject(&String.starts_with?(&1, ["group:", "autogroup:", "tag:", "link:"]))
      |> Enum.flat_map(&named(&1, policy, devices))

  defp named("tag:" <> _ = tag, _policy, devices),
    do: Enum.filter(devices, &(is_nil(&1.link_id) and tag in &1.tags))

  defp named(prefix, policy, devices) do
    {:ok, network, mask} = Validator.parse_ipv6_cidr(policy["hosts"][prefix] || prefix)
    Enum.filter(devices, &(is_nil(&1.link_id) and covers?(network, mask, tuple(&1))))
  end

  # A prefix covers an address where their first `mask` bits are the same.
  defp covers?(network, mask, address),
    do: bxor(number(network), number(address)) >>> (128 - mask) == 0

  defp number(address),
    do: address |> Tuple.to_list() |> Enum.reduce(0, &(&2 <<< 16 ||| &1))

  # Every opening with every entry of the ceiling.
  defp let_through(cap, %{link_id: nil}, _ceilings), do: [cap]

  defp let_through({proto, {a1, a2}}, dst, ceilings) do
    for {theirs, {b1, b2}} <- Map.get(ceilings, {@link, dst.node_id}, []),
        max(a1, b1) <= min(a2, b2),
        out <- both(proto, theirs),
        do: {out, {max(a1, b1), min(a2, b2)}}
  end

  # No protocol is TCP, UDP and ICMPv6.
  defp both(proto, proto), do: [proto]
  defp both(nil, proto) when proto in [6, 17, 58], do: [proto]
  defp both(proto, nil) when proto in [6, 17, 58], do: [proto]
  defp both(_one, _other), do: []

  # ── Random policies ───────────────────────────────────────────────────────

  defp prefix do
    address = :inet.ntoa(tuple(%{host_index: Enum.random(@indices ++ @guests)}))
    Enum.random(["#{address}", "#{address}/#{Enum.random(108..128)}"])
  end

  defp source, do: Enum.random(["*", "group:g", "h1", "h2", "tag:t", prefix(), prefix()])

  # Every guest or one of them, so that two entries of a rule name different
  # ones.
  defp target,
    do:
      Enum.random([
        "link:prov/*",
        "link:prov/d500",
        "link:prov/d501",
        "group:g",
        source(),
        source()
      ])

  # Ports close together, so that ranges overlap, touch and repeat.
  defp ports do
    Enum.random([
      "*",
      "#{Enum.random(1..12)}",
      "#{Enum.random(1..6)}-#{Enum.random(6..12)}",
      "#{Enum.random(1..12)},#{Enum.random(1..12)}"
    ])
  end

  defp ip, do: Enum.random(["", "tcp:", "udp:", "6:", "132:", "99:"]) <> ports()
  defp some(range, make), do: for(_ <- 1..Enum.random(range), do: make.())

  defp ipv6?(target), do: target |> String.graphemes() |> Enum.count(&(&1 == ":")) > 1

  defp document do
    grant = fn ->
      %{"src" => some(1..3, &source/0), "dst" => some(1..3, &target/0), "ip" => some(1..5, &ip/0)}
    end

    dst = fn ->
      target = target()
      if ipv6?(target), do: "[#{target}]:#{ports()}", else: "#{target}:#{ports()}"
    end

    acl = fn ->
      %{
        "action" => "accept",
        "proto" => Enum.random([nil, "tcp", "udp", "sctp"]),
        "src" => some(1..3, &source/0),
        "dst" => some(1..3, dst)
      }
    end

    %{
      # A group's members are kept as they are written, bits past the mask too.
      "groups" => %{"group:g" => some(1..3, &prefix/0)},
      "hosts" => %{"h1" => prefix(), "h2" => prefix()},
      "tagOwners" => %{"tag:t" => ["*"]},
      "acls" => some(1..3, acl),
      "grants" => some(1..3, grant)
    }
  end

  defp exported!(guest) do
    ips = %{
      "exports" => [
        %{"to" => "acme", "dst" => ["*"], "ip" => some(1..6, &ip/0)},
        %{"to" => "acme", "dst" => ["*"], "ip" => some(1..6, &ip/0)}
      ]
    }

    opts = opts([%{guest | link_id: nil}], %{})

    %{caps: caps} =
      ips |> parsed!() |> Compiler.compile_exports("acme", opts) |> Map.fetch!(guest.node_id)

    caps
  end

  # What a stored group may have among its members, of every kind that names a
  # device, or nothing.
  defp members do
    Enum.random([
      [],
      ["tag:t"],
      ["link:prov/*"],
      ["link:prov/d500", "link:prov/d502"],
      ["*", "link:prov/d501"]
    ])
  end

  # A policy, the organization's own devices, and three guests: two with
  # something exported and one with nothing.
  defp random do
    own = Enum.map(@indices, &device/1)
    guests = [one, two, _unexported] = Enum.map(@guests, &device(&1, @link))

    ceilings = %{
      {@link, one.node_id} => exported!(one),
      {@link, two.node_id} => exported!(two)
    }

    {document() |> parsed!() |> stored(members()), own, guests, ceilings}
  end

  for seed <- 1..4 do
    test "a render's rules and the count are the long way's (seed #{seed})" do
      :rand.seed(:exsss, {unquote(seed), 0, 0})

      seen =
        for _ <- 1..150 do
          {policy, own, guests, ceilings} = random()
          devices = own ++ guests
          edges = the_long_way(policy, devices, ceilings)

          assert Compiler.count(policy, opts(devices, ceilings)) == length(edges), inspect(policy)

          # Every node's at once, which is what the network's map is read from.
          assert rendered(policy, devices, ceilings, nil) == rules(edges, nil), inspect(policy)

          for node <- [Enum.random(own) | guests] do
            rules = rendered(policy, devices, ceilings, node)
            assert rules == rules(edges, node), inspect(policy)
            {is_nil(node.link_id), rules != []}
          end ++ [{:by_a_group, to_a_link_in_a_group?(policy)}]
        end

      # Not an empty agreement, at either kind of device, nor for want of
      # rules to a group that has a `link:` in it.
      for {kind, least} <- [{true, 50}, {false, 50}, {:by_a_group, 15}] do
        some = seen |> List.flatten() |> Enum.count(&(&1 == {kind, true}))
        assert some > least, "#{kind}: #{some}"
      end
    end
  end

  # Whether a rule opens something to a group that has a `link:` among its
  # members.
  defp to_a_link_in_a_group?(policy) do
    targets = for rule <- policy["acls"] ++ policy["grants"], {to, _} <- openings(rule), do: to

    "group:g" in targets and
      Enum.any?(policy["groups"]["group:g"], &String.starts_with?(&1, "link:"))
  end

  test "a test of a policy is answered as the long way answers it" do
    :rand.seed(:exsss, {5, 0, 0})

    answers =
      for _ <- 1..600 do
        {policy, own, guests, ceilings} = random()
        devices = own ++ guests
        src = Enum.random(own)
        guest = Enum.random(guests)
        {name, proto} = Enum.random([{"tcp", 6}, {"udp", 17}, {"sctp", 132}, {"99", 99}])
        port = Enum.random(1..13)
        [label, _slug] = String.split(guest.dns_label, ".")

        tests = [
          %{"src" => cidr(src), "proto" => name, "accept" => ["link:prov/#{label}:#{port}"]}
        ]

        %{"tests" => tests} = parsed!(%{"tests" => tests})
        policy = %{policy | "tests" => tests}

        open? =
          policy
          |> the_long_way(devices, ceilings)
          |> Enum.any?(fn {{from, to, opened}, {first, last}} ->
            from == cidr(src) and to == cidr(guest) and port in first..last and
              (opened == proto or (is_nil(opened) and proto in [6, 17, 58]))
          end)

        assert match?({:ok, 1}, Tester.run(policy, @network, opts(devices, ceilings))) == open?,
               inspect(policy)

        open?
      end

    assert Enum.count(answers, & &1) > 50
    assert Enum.count(answers, &(not &1)) > 50
  end

  # Every other selector passes over a guest, though its address is in the
  # prefix, the `hosts` entry holds it, it carries the tag, the group has a
  # `link:` for a member, and the person whose device the source is has a claim
  # on it.
  test "a guest is held to its exports by whatever name a rule has it" do
    [source, guest] = devices = [device(1), device(500, @link)]
    rule = %{"src" => cidr(source), "dst" => cidr(guest)}
    open = Map.merge(rule, %{"port_ranges" => [[5432, 5432]], "protos" => [6]})
    near = "#{:inet.ntoa(tuple(guest))}/124"
    ada = %{user_id: UUIDv7.generate(), handle: "ada@example.com"}
    claims = Map.new(devices, &{&1.node_id, ada})

    base = %{
      "groups" => %{"group:g" => ["nobody"], "group:none" => []},
      "hosts" => %{"h1" => cidr(guest)},
      "tagOwners" => %{"tag:t" => ["*"]},
      "tests" => [
        %{"src" => cidr(source), "accept" => ["link:prov/d500:5432"]},
        %{"src" => cidr(source), "deny" => ["link:prov/d500:22", "link:prov/d500:5433"]}
      ]
    }

    names = [
      {"link:prov/*", true},
      {"link:prov/d500", true},
      {"group:g", false},
      {"group:none", false},
      {"*", false},
      {"autogroup:member", false},
      {"tag:t", false},
      {"h1", false},
      {cidr(guest), false},
      {near, false},
      {"d500.prov", false},
      {"d500", false},
      {"autogroup:self", false},
      {ada.handle, false},
      {"user:#{ada.user_id}", false}
    ]

    for {name, names?} <- names,
        rules <- [
          %{"grants" => [%{"src" => ["*"], "dst" => [name], "ip" => ["*"]}]},
          %{
            "acls" => [
              %{
                "action" => "accept",
                "src" => ["*"],
                "dst" => [if(ipv6?(name), do: "[#{name}]:*", else: "#{name}:*")]
              }
            ]
          }
        ],
        {exported, opened} <- [
          {[{6, {5432, 5432}}], if(names?, do: [open], else: [])},
          {[], []}
        ] do
      policy = base |> Map.merge(rules) |> parsed!() |> stored(["link:prov/*"])
      ceilings = %{{@link, guest.node_id} => exported}
      opts = %{opts(devices, ceilings) | claims: claims}
      about = "#{name}, #{inspect(rules)}, exported #{inspect(exported)}"

      for node <- [source, guest, nil] do
        to_guests =
          policy
          |> rendered(devices, ceilings, node, claims)
          |> Enum.filter(&(&1["dst"] == cidr(guest)))

        assert to_guests == opened, about
      end

      assert Compiler.count(policy, opts) == length(opened), about

      [accept, deny] = policy["tests"]
      passes? = &match?({:ok, 1}, Tester.run(%{policy | "tests" => [&1]}, @network, opts))
      assert passes?.(accept) == (opened != []), about
      assert passes?.(deny), about
    end
  end

  # The validator takes no `link:` as a source, of a rule or of a test, so both
  # are put in the policy past it.
  test "a `link:` as a stored rule's source opens nothing" do
    [own | guests] = devices = [device(1), device(500, @link), device(501, @link)]

    ceilings = Map.new(guests, &{{@link, &1.node_id}, [{nil, {0, 65_535}}]})
    opts = opts(devices, ceilings)
    target = &%{"raw" => "#{&1}:22", "target" => &1, "port" => 22}

    for {section, rule} <- [
          {"grants", %{"src" => ["*"], "dst" => ["*", "link:prov/*"], "ip" => ["*"]}},
          {"acls", %{"action" => "accept", "src" => ["*"], "dst" => ["*:*", "link:prov/*:*"]}}
        ] do
      policy = parsed!(%{section => [rule]})
      from = fn srcs -> put_in(policy, [section, Access.at(0), "src"], srcs) end

      # What each reader says is open from one device to another.
      read = fn policy, src, dst ->
        test = %{"src" => src, "proto" => 6, "accept" => [target.(dst)], "deny" => []}

        %{
          edges: length(Compiler.compile(policy, opts)),
          count: Compiler.count(policy, opts),
          rules: length(rendered(policy, devices, ceilings, nil)),
          open?: match?({:ok, 1}, Tester.run(%{policy | "tests" => [test]}, @network, opts))
        }
      end

      # From the organization's own device, to the two that the link brings.
      assert read.(policy, "d1", "link:prov/d500") == %{edges: 2, count: 2, rules: 2, open?: true}

      for src <- ["link:prov/*", "link:prov/d500"] do
        for dst <- [cidr(own), "link:prov/d501"] do
          assert read.(from.([src]), "link:prov/d500", dst) ==
                   %{edges: 0, count: 0, rules: 0, open?: false}
        end

        beside = from.([src, "*"])
        assert Compiler.compile(beside, opts) == Compiler.compile(policy, opts)

        for node <- devices do
          assert rendered(from.([src]), devices, ceilings, node) == []

          assert rendered(beside, devices, ceilings, node) ==
                   rendered(policy, devices, ceilings, node)
        end
      end
    end
  end

  # TCP comes through three ways here: as TCP of every protocol exported, as
  # one of every protocol opened, and as itself.
  test "a guest is opened its ports in as few ranges as hold them, or is not there" do
    [source, guest] = devices = [device(1), device(500, @link)]
    any = [cidr(source), cidr(guest)]

    policy =
      parsed!(%{
        "grants" => [
          %{"src" => ["*"], "dst" => ["link:prov/*"], "ip" => ["tcp:1-5", "tcp:4-9", "20-30"]}
        ]
      })

    ceilings = %{{@link, guest.node_id} => [{nil, {3, 6}}, {6, {5, 25}}]}
    opts = opts(devices, ceilings)

    edges = Compiler.compile(policy, opts)
    assert Compiler.compile(policy, Map.put(opts, :touching, MapSet.new(any))) == edges

    assert Enum.sort(edges) ==
             for(ports <- [{3, 9}, {20, 25}], do: List.to_tuple(any ++ [6, ports]))

    # And where it has the organization's gateway, what an entry that names it
    # would open there is held to the exports too.
    gateway = %NodeService{
      id: UUIDv7.generate(),
      node_id: guest.node_id,
      kind: :gateway,
      port: 8443,
      status: :approved
    }

    at_gateway = %{opts | services: [gateway], platform_machines: MapSet.new([guest.node_id])}
    assert [%{side: :dst, at_gateway: would}] = Compiler.naming_the_gateway(policy, at_gateway)
    assert Enum.sort(would) == Enum.sort(edges)

    opened = fn ceilings ->
      %{opts | link_ceilings: ceilings}
      |> then(&Compiler.prepare(policy, &1))
      |> Compiler.opened_from(
        %{grants: [], claims: %{}},
        %{from: MapSet.new(any), to: MapSet.new(any), proto: 6, ports: [22]},
        fn -> :ok end
      )
    end

    assert opened.(ceilings) == [{[{20, 25}], [cidr(guest)]}]
    assert opened.(%{}) == []
    assert opened.(%{{@link, guest.node_id} => [{6, {40, 50}}, {17, {22, 22}}]}) == []
  end

  # ── What it costs ─────────────────────────────────────────────────────────

  # Four times the openings and four times the exports are four times the
  # work. Each opening met with each export makes it sixteen.
  test "the work of a link goes with what the two policies hold, not with their product" do
    [source, guest] = devices = [device(1), device(500, @link)]
    [label, _slug] = String.split(guest.dns_label, ".")
    apart = fn count -> for at <- 1..count, do: "tcp:#{at * 2}" end

    shapes = %{
      "the same range each time" => {&List.duplicate("tcp:*", &1), &List.duplicate("tcp:*", &1)},
      "ranges apart" => {apart, apart},
      "everything, of ranges apart" => {&List.duplicate("*", &1), apart}
    }

    # In one rule, or a rule each.
    written = %{
      "one rule" => &[%{"src" => ["*"], "dst" => ["link:prov/*"], "ip" => &1}],
      "a rule each" =>
        &for(ip <- &1, do: %{"src" => ["*"], "dst" => ["link:prov/*"], "ip" => [ip]})
    }

    for {name, {opened, exported}} <- shapes, {as, rules} <- written do
      work = fn count ->
        exports =
          parsed!(%{"exports" => [%{"to" => "acme", "dst" => ["*"], "ip" => exported.(count)}]})

        caps =
          for %{"ip" => ips} <- exports["exports"],
              %{"proto" => p, "port_ranges" => [[a, b]]} <- ips,
              do: {p, {a, b}}

        policy =
          parsed!(%{
            "grants" => rules.(opened.(count)),
            "tests" => [%{"src" => cidr(source), "accept" => ["link:prov/#{label}:2"]}]
          })

        ceilings = %{{@link, guest.node_id} => caps}
        opts = opts(devices, ceilings)

        %{
          "a render" => fn -> [_rule] = rendered(policy, devices, ceilings, guest) end,
          "every node's rules" => fn -> [_rule] = rendered(policy, devices, ceilings, nil) end,
          "the count" => fn -> assert Compiler.count(policy, opts) >= count end,
          "a test" => fn -> assert Tester.run(policy, @network, opts) == {:ok, 1} end
        }
        |> Map.new(fn {part, run} -> {part, reductions(run)} end)
      end

      once = work.(60)

      for {part, more} <- work.(240) do
        assert more < 6 * once[part], "#{part}, #{name}, #{as}: #{once[part]}, then #{more}"
      end
    end
  end

  # A rule asks for so many ports at every guest, and none of them is exported.
  test "what is not exported is asked for once, and not once for each device" do
    [source | _] = own = Enum.map(@indices, &device/1)
    guests = Enum.map(500..599, &device(&1, @link))
    ceilings = Map.new(guests, &{{@link, &1.node_id}, [{6, {1, 1}}]})

    work = fn count, node ->
      ips = for at <- 1..count, do: "tcp:#{at * 2}"
      policy = parsed!(%{"grants" => [%{"src" => ["*"], "dst" => ["link:prov/*"], "ip" => ips}]})
      reductions(fn -> [] = rendered(policy, own ++ guests, ceilings, node) end)
    end

    for {what, node} <- [{"a device's rules", source}, {"every node's rules", nil}] do
      [once, more] = for count <- [60, 240], do: work.(count, node)
      assert more < 2 * once, "#{what}: #{once}, then #{more}"
    end
  end

  test "what is exported is read once for all the tests of a policy" do
    [source, guest] = devices = [device(1), device(500, @link)]
    [label, _slug] = String.split(guest.dns_label, ".")
    test = %{"src" => cidr(source), "accept" => ["link:prov/#{label}:2"]}

    # What so many more entries of the exports cost, with so many tests.
    of_exports = fn tests ->
      policy =
        parsed!(%{
          "grants" => [%{"src" => ["*"], "dst" => ["link:prov/*"], "ip" => ["tcp:2"]}],
          "tests" => List.duplicate(test, tests)
        })

      [few, many] =
        for count <- [1, 240] do
          exported = for at <- 1..count, do: {6, {at * 2, at * 2}}
          opts = opts(devices, %{{@link, guest.node_id} => exported})
          reductions(fn -> assert Tester.run(policy, @network, opts) == {:ok, tests} end)
        end

      many - few
    end

    [once, more] = Enum.map([1, 40], of_exports)
    assert more < 3 * once, "one test: #{once}, forty: #{more}"
  end

  defp reductions(run) do
    {:reductions, before} = Process.info(self(), :reductions)
    run.()
    {:reductions, later} = Process.info(self(), :reductions)
    later - before
  end
end
