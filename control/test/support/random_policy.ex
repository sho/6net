defmodule Sixnet.RandomPolicy do
  @moduledoc """
  A small network and a policy for it, made at random and in memory, for
  holding one way of reading a policy to another.

  Both are of what goes wrong when edges are reckoned and not built: rules
  that overlap and rules that are written twice, an entry that names one
  device by several names and another that names itself, groups in which one
  person is there by two names, a handle that is another device's name, the
  gateway and other machines of the platform's among the sources and the
  destinations, services that shut a port to everybody or to all but the
  gateway, a person's own devices, and devices there by a link, under a
  ceiling that overlaps itself, whose addresses the prefixes and the `hosts`
  hold and which carry tags as any device does.

  Ports are few, so that rules meet. The policy is what the validator makes of
  a document, and `document` is that document. In some, the groups have a
  `link:` selector put among their members after that. The validator takes none
  there, and what reads a policy is held to the same whatever a stored one has
  in it.
  """

  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.Policy.Validator
  alias Sixnet.Overlay.Prefix

  @people for n <- 1..4,
              do: %{
                user_id: "0195f3a0-0000-7000-8000-00000000000#{n}",
                handle: "p#{n}@example.com"
              }
  @tags ~w(tag:a tag:b tag:c)
  @slug "partner"

  @doc "The network and the policy of `seed`: `network`, `opts`, `document` and `policy`."
  @spec build(integer()) :: map()
  def build(seed) do
    :rand.seed(:exsss, {seed, 7, 11})

    network = %Network{
      id: UUIDv7.generate(),
      slug: "acme",
      name: "acme",
      overlay_prefix: Prefix.for_index(2 * 0x10000)
    }

    link = UUIDv7.generate()
    places = for index <- 1..:rand.uniform(9), do: place(network, index, link)
    document = document(network)
    {:ok, policy} = Validator.validate(document, network.overlay_prefix)
    policy = if chance(2), do: with_a_link_in_a_group(policy), else: policy
    %{network: network, opts: opts(places, link), document: document, policy: policy}
  end

  @doc "An address in the network, as a rule writes it."
  @spec address(Network.t(), pos_integer()) :: String.t()
  def address(network, index) do
    %Postgrex.INET{address: address} = Prefix.address(network.overlay_prefix, index)
    "#{:inet.ntoa(address)}"
  end

  # ── The network ───────────────────────────────────────────────────────────

  defp place(network, index, link) do
    link = if chance(5), do: link
    # A device's name may be a person's handle, and then it is not found by it.
    name = if chance(8), do: "p1", else: "d#{index}"

    grant = %NodeGrant{
      id: UUIDv7.generate(),
      node_id: UUIDv7.generate(),
      organization_id: network.id,
      organization: network,
      host_index: index,
      dns_label: if(link, do: "#{name}.#{@slug}", else: name),
      tags: some(@tags),
      link_id: link,
      status: if(chance(10), do: :inactive, else: :active)
    }

    # `p1` is somebody's handle here now and then, so a name is both.
    claim =
      case :rand.uniform(6) do
        1 -> nil
        2 -> %{user_id: hd(@people).user_id, handle: Enum.random(["p1", nil])}
        _ -> Enum.random(@people)
      end

    {grant, claim}
  end

  defp opts(places, link) do
    grants = Enum.map(places, &elem(&1, 0))
    nodes = Enum.map(grants, & &1.node_id)
    gateway = if not chance(4), do: Enum.random(nodes)

    listener =
      if gateway,
        do: [service(gateway, :gateway, 8443, Enum.random([:approved, :approved, :declared]))],
        else: []

    services =
      for node <- nodes, chance(2), _ <- 1..:rand.uniform(2) do
        {kind, reach} = Enum.random([{:site_runtime, nil}, {:vmrunner, nil}, {:later, nil}])
        port = Enum.random([2, 3, 5, 22])
        %{service(node, kind, port, Enum.random([:approved, :declared, :removed])) | reach: reach}
      end

    %{
      grants: grants,
      claims: for({grant, %{} = claim} <- places, into: %{}, do: {grant.node_id, claim}),
      services: listener ++ services,
      platform_machines:
        MapSet.new(for(node <- nodes, chance(8), do: node) ++ List.wrap(gateway)),
      links_by_id: %{link => %{provider_slug: @slug}},
      link_ceilings:
        for(
          %{link_id: ^link} = grant <- grants,
          not chance(5),
          into: %{},
          do: {{link, grant.node_id}, for(_ <- 1..:rand.uniform(4), do: ceiling())}
        ),
      subjects_by_handle: Map.new(@people, &{&1.handle, %{id: &1.user_id}}),
      link_places: []
    }
  end

  defp service(node, kind, port, status) do
    %NodeService{
      id: UUIDv7.generate(),
      node_id: node,
      kind: kind,
      port: port,
      status: status
    }
  end

  defp ceiling do
    first = :rand.uniform(6)
    {Enum.random([nil, 6, 6, 17]), {first, first + :rand.uniform(4) - 1}}
  end

  # ── The policy ────────────────────────────────────────────────────────────

  defp document(network) do
    document = %{
      "groups" => %{
        "group:one" => some(["p1@example.com", "p1", "user:#{hd(@people).user_id}"]),
        "group:two" => ["p2@example.com", "P2@example.com", "d3", "nobody@example.com"]
      },
      "hosts" => %{"h" => address(network, 2), "ring" => "#{address(network, 4)}/126"},
      "tagOwners" => Map.new(@tags, &{&1, ["*"]}),
      "acls" => many(5, fn -> acl(network) end),
      "grants" => many(3, fn -> grant(network) end),
      "tests" => many(3, fn -> test(network) end)
    }

    # A rule written twice opens nothing more, and is counted twice.
    if chance(3), do: Map.update!(document, "acls", &(&1 ++ Enum.take(&1, 1))), else: document
  end

  defp with_a_link_in_a_group(policy) do
    member = Enum.random(["link:#{@slug}/*", "link:#{@slug}/d2"])
    update_in(policy["groups"], &Map.new(&1, fn {name, all} -> {name, all ++ [member]} end))
  end

  defp acl(network) do
    proto = Enum.random([nil, "tcp", "tcp", "udp", "icmp"])
    {sources, destination} = ends(network)
    ports = fn -> if proto == "icmp", do: "*", else: ports() end

    Map.reject(
      %{
        "action" => "accept",
        "proto" => proto,
        "src" => sources,
        "dst" => many(3, fn -> "#{bracketed(destination.())}:#{ports.()}" end)
      },
      fn {_key, value} -> value == nil end
    )
  end

  defp grant(network) do
    {sources, destination} = ends(network)

    %{
      "src" => sources,
      "dst" => many(3, destination),
      "ip" => many(3, fn -> Enum.random(["*", "tcp:*", "tcp:#{ports()}", "udp:#{ports()}"]) end)
    }
  end

  # `autogroup:self` as a source is to `autogroup:self` and to nothing else.
  defp ends(network) do
    if chance(6),
      do: {["autogroup:self" | some(names(network))], fn -> "autogroup:self" end},
      else: {sources(network), fn -> destination(network) end}
  end

  defp sources(network) do
    named = many(3, fn -> source(network) end)
    if chance(4), do: named ++ named, else: named
  end

  defp source(network) do
    Enum.random(["*", "autogroup:member", "group:one", "group:two" | names(network)])
  end

  defp destination(network) do
    if chance(3),
      do: Enum.random(["link:#{@slug}/*", "link:#{@slug}/d2", "autogroup:self"]),
      else: source(network)
  end

  defp names(network) do
    index = :rand.uniform(9)

    ["h", "ring", "p1", "d#{index}", "nobody", address(network, index)] ++
      ["#{:inet.ntoa(network.overlay_prefix.address)}/80", "#{address(network, index)}/125"] ++
      ["user:#{Enum.random(@people).user_id}", Enum.random(@people).handle | @tags]
  end

  defp test(network) do
    proto = Enum.random(["tcp", "tcp", "udp", "icmp"])

    target = fn ->
      target =
        if chance(4),
          do: Enum.random(["link:#{@slug}/*", "link:#{@slug}/d2"]),
          else: Enum.random(names(network))

      "#{bracketed(target)}:#{if proto == "icmp", do: "*", else: :rand.uniform(9)}"
    end

    %{
      "src" => Enum.random(names(network)),
      "proto" => proto,
      "accept" => many(3, target),
      "deny" => many(3, target)
    }
  end

  defp ports, do: Enum.random(["2", "3", "2,4,5", "1-4,3-6", "1-3,4", "22", "*", "7"])

  defp bracketed(name) do
    if name =~ ~r/^[0-9a-f]+:.*:/ and not String.starts_with?(name, "user:"),
      do: "[#{name}]",
      else: name
  end

  defp many(most, make), do: for(_ <- 1..:rand.uniform(most), do: make.())
  defp some(list), do: Enum.filter(list, fn _ -> chance(3) end)
  defp chance(one_in), do: :rand.uniform(one_in) == 1
end
