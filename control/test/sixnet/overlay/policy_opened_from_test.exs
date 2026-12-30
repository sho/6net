defmodule Sixnet.Overlay.PolicyOpenedFromTest do
  @moduledoc """
  `Sixnet.Overlay.Policy.Compiler.opened_from/4` against `compile/2`.

  The first answers which ports a policy opens from some addresses to others,
  from a reading made once, for a few devices more each time, and builds no
  edge. What it answers is what the edges of the second say, compiled with
  those devices among its grants and claims. So the second is the comparison,
  over a generated installation (`Sixnet.GeneratedInstallation`), and nothing
  here says what a selector covers.

  The devices added are the ones that could change what a rule names: one of a
  person who has devices already, one that carries a tag others carry, one at a
  set address, one in another's name, and one of a person whose handle is
  another device's name, which takes the name from that device.
  """

  use SixnetWeb.ConnCase, async: false

  alias Sixnet.GeneratedInstallation
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.Policies
  alias Sixnet.Overlay.Policy.Compiler
  alias Sixnet.Overlay.Render
  alias Sixnet.Repo

  @moduletag timeout: 300_000

  for seed <- [1, 2] do
    test "what is open from a set of addresses is what the whole compile opens (seed #{seed})" do
      GeneratedInstallation.build(unquote(seed))
      input = GeneratedInstallation.policy_input()

      compared =
        for {organization, policy} <- input.policies,
            opts = opts(input, organization),
            policy = with_rules(policy, opts, organization),
            prepared = Compiler.prepare(policy, opts),
            {kind, added} <- added(opts, organization) do
          every =
            Compiler.compile(policy, %{
              opts
              | grants: added.grants ++ opts.grants,
                claims: Map.merge(opts.claims, added.claims)
            })

          to = MapSet.new(added.grants ++ opts.grants, &cidr/1)

          for from <- sets(added.grants ++ opts.grants), proto <- [6, 17, 1] do
            asked = %{from: from, to: to, proto: proto, ports: ports(every)}
            assert {kind, open(prepared, added, asked)} == {kind, expected(every, asked)}
          end

          {organization, kind, length(every)}
        end

      # Not an empty agreement: each kind of device changes some organization's
      # edges.
      none = for {organization, "none", count} <- compared, into: %{}, do: {organization, count}
      others = Enum.reject(compared, &(elem(&1, 1) == "none"))
      kinds = Enum.group_by(others, &elem(&1, 1))
      assert map_size(kinds) == 5

      for {kind, rows} <- kinds do
        assert Enum.any?(rows, fn {organization, _kind, count} -> count != none[organization] end),
               "#{kind} changed no organization's edges"
      end
    end
  end

  # The name is a device's until a device's person has it for a handle. The
  # sources asked for are the first device alone, which the rule no longer
  # names: picked before the name was resolved, it would still be a source.
  test "a name is resolved among every device, not among the sources asked for" do
    installation = GeneratedInstallation.build(3)
    input = GeneratedInstallation.policy_input()
    organization = installation.organizations.acme
    opts = opts(input, organization)
    [named, other | _] = plain(opts)

    policy = parsed!(organization, [rule([named.dns_label], ["*:41000"])])
    prepared = Compiler.prepare(policy, opts)
    none = %{grants: [], claims: %{}}

    asked = %{
      from: MapSet.new([cidr(named)]),
      to: MapSet.new([cidr(other)]),
      proto: 6,
      ports: [41_000]
    }

    assert open(prepared, none, asked) == MapSet.new([{cidr(other), 41_000}])

    person = person(opts, organization, %{user_id: UUIDv7.generate(), handle: named.dns_label})
    assert open(prepared, person, asked) == MapSet.new()

    # And the reading is as it was: a device added to one question is in no
    # other.
    assert open(prepared, none, asked) == MapSet.new([{cidr(other), 41_000}])
  end

  test "where nothing is asked, nothing is open" do
    installation = GeneratedInstallation.build(4)
    input = GeneratedInstallation.policy_input()
    organization = installation.organizations.acme
    prepared = Compiler.prepare(input.policies[organization], opts(input, organization))
    every = Compiler.compile(input.policies[organization], opts(input, organization))
    all = MapSet.new(opts(input, organization).grants, &cidr/1)
    asked = %{from: all, to: all, proto: 6, ports: ports(every)}
    none = %{grants: [], claims: %{}}

    assert MapSet.size(open(prepared, none, asked)) > 0

    for nothing <- [%{from: MapSet.new()}, %{to: MapSet.new()}, %{ports: []}] do
      assert Compiler.opened_from(prepared, none, Map.merge(asked, nothing), fn -> :ok end) == []
    end
  end

  # ── What is asked ─────────────────────────────────────────────────────────

  # Each address and port that is answered open, of the ports asked about.
  defp open(prepared, added, asked) do
    opened = Compiler.opened_from(prepared, added, asked, fn -> :ok end)

    # An address is answered once, and only one that was asked about.
    at = Enum.flat_map(opened, &elem(&1, 1))
    assert at == Enum.uniq(at)
    assert MapSet.subset?(MapSet.new(at), asked.to)

    for {ranges, at} <- opened,
        port <- asked.ports,
        within?(ranges, port),
        to <- at,
        into: MapSet.new() do
      {to, port}
    end
  end

  # The same, of the edges.
  defp expected(edges, asked) do
    for {src, dst, proto, range} <- edges,
        src in asked.from and dst in asked.to,
        proto == asked.proto or (is_nil(proto) and asked.proto in [6, 17, 58]),
        port <- asked.ports,
        within?([range], port),
        into: MapSet.new(),
        do: {dst, port}
  end

  defp within?(ranges, port), do: Enum.any?(ranges, fn {a, b} -> a <= port and port <= b end)

  # Both ends of every range there is, and the ports beside them.
  defp ports(edges) do
    for({_src, _dst, _proto, {a, b}} <- edges, port <- [a - 1, a, b, b + 1], do: port)
    |> Enum.uniq()
    |> Enum.filter(&(&1 in 0..65_535))
  end

  # Each device's address, two at once, and every one at once.
  defp sets(grants) do
    each = Enum.map(grants, &MapSet.new([cidr(&1)]))

    two =
      each |> Enum.chunk_every(2, 5, :discard) |> Enum.map(fn [a, b] -> MapSet.union(a, b) end)

    each ++ two ++ [MapSet.new(grants, &cidr/1)]
  end

  # The organization's rules, and one to and from everything a device could be
  # added as.
  defp with_rules(policy, opts, organization) do
    [named | _] = plain(opts)

    rules = [
      rule(["*"], ["*:41000"]),
      rule([named.dns_label], ["*:41001"]),
      rule(["*"], ["#{named.dns_label}:41002"]),
      rule(["autogroup:self"], ["autogroup:self:41003"]),
      rule([vacant(opts, organization)], ["*:41004"]),
      rule(["*"], ["[#{vacant(opts, organization)}]:41005"])
    ]

    acls = parsed!(organization, rules)["acls"]
    Map.update(policy, "acls", acls, &(&1 ++ acls))
  end

  defp added(opts, organization) do
    [named | _] = plain(opts)
    tag = opts.grants |> Enum.flat_map(&(&1.tags || [])) |> List.first()

    claimed =
      Enum.find_value(opts.grants, fn grant ->
        claim = opts.claims[grant.node_id]
        if is_nil(grant.link_id) and claim[:user_id], do: Map.take(claim, [:user_id, :handle])
      end)

    [
      {"none", %{grants: [], claims: %{}}},
      {"a device in another's name", device(opts, organization, %{dns_label: named.dns_label})},
      {"a device at a set address", device(opts, organization, %{host_index: 0xFFFE_0000})},
      {"a person whose handle is a device's name",
       person(opts, organization, %{user_id: UUIDv7.generate(), handle: named.dns_label})}
    ] ++
      if(tag, do: [{"a device with a tag", device(opts, organization, %{tags: [tag]})}], else: []) ++
      if(claimed, do: [{"a person's device", person(opts, organization, claimed)}], else: [])
  end

  defp device(opts, organization, attrs) do
    %{organization: network} = Enum.find(opts.grants, &(&1.organization_id == organization))

    grant =
      struct!(
        %NodeGrant{
          id: UUIDv7.generate(),
          node_id: UUIDv7.generate(),
          organization_id: organization,
          organization: network,
          host_index: 0xFFFF_0000,
          dns_label: "added",
          tags: [],
          status: :active
        },
        attrs
      )

    %{grants: [grant], claims: %{}}
  end

  defp person(opts, organization, claim) do
    %{grants: [grant]} = added = device(opts, organization, %{})
    %{added | claims: %{grant.node_id => claim}}
  end

  # The organization's own devices that are nobody's, carry no tag and are not
  # the gateway.
  defp plain(opts) do
    Enum.reject(opts.grants, fn grant ->
      not is_nil(grant.link_id) or grant.tags not in [nil, []] or grant.status != :active or
        opts.claims[grant.node_id][:user_id] != nil or
        MapSet.member?(opts.platform_machines, grant.node_id) or
        Enum.any?(opts.services, &(&1.node_id == grant.node_id and &1.kind == :gateway))
    end)
  end

  defp vacant(opts, organization) do
    %{grants: [grant]} = device(opts, organization, %{host_index: 0xFFFE_0000})
    Render.address(grant)
  end

  defp rule(src, dst), do: %{"action" => "accept", "proto" => "tcp", "src" => src, "dst" => dst}

  defp cidr(grant), do: Render.address(grant) <> "/128"

  # Rules as the parser holds them.
  defp parsed!(organization, rules) do
    network = Repo.get!(Network, organization)
    text = Jason.encode!(%{"acls" => rules})
    {:ok, %{parsed: parsed}} = Policies.validate(network, text)
    parsed
  end

  # What the renderer hands the compiler for one organization.
  defp opts(input, organization) do
    %{
      grants: Enum.filter(input.grants, &(&1.organization_id == organization)),
      services: Enum.filter(input.services, &(&1.organization_id == organization)),
      claims: Map.fetch!(input.claims, organization),
      platform_machines: Map.fetch!(input.platform_machines, organization),
      links_by_id: Map.fetch!(input.links_by_org, organization),
      link_ceilings: Map.fetch!(input.link_ceilings_by_org, organization)
    }
  end
end
