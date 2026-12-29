defmodule Sixnet.GeneratedInstallation do
  @moduledoc """
  An installation made from a seed, for asking a question of every node in it.

  Two tenants. The first has seven organizations:

    * `acme`, whose policy has a rule for every kind of selector at each end
      of a rule (`kinds` below), and rules drawn at random on top of them;
    * `partner`, which exports two of its devices to `acme` over a link, and
      `vendor`, which exports one more over another;
    * `side`, with a policy of its own, where one of `acme`'s devices has a
      second place;
    * `plain`, with no policy, a service and a path to it;
    * `waiting` and `closing`, each with a policy, for `later`.

  The second tenant has `far`, with a policy, where a laptop that joined
  `acme` by a real enrolment is attached: one node, claimed by two tenants.

  ## `kinds`

  A selector covers devices, and a rule is written between the devices its two
  selectors cover. `kinds` is a list of one rule each, on a port no other rule
  of `acme` names:

      %{kind: "a prefix", end: :dst, port: 20012,
        covered: "fd06:…::7", uncovered: "fd06:…::21"}

  `covered` is the address of a device the selector at that end of the rule
  covers, and `uncovered` one of a device, in `acme` too, that it does not.
  Whoever asks a question of this installation can check that both are so
  (`covers?/3`), and so that the question was asked of a selector with
  something inside it and something outside.

  ## `gateway`

  `acme`'s gateway, named by every kind of selector that can name it, one rule
  each at each end, on a port no other rule names:

      %{kind: "a tag it carries", end: :dst, port: 22011,
        opened: ["fd06:…::1b"], shut: ["fd06:…::1", "fd06:…::12"]}

  `opened` are addresses the rule opens at that end and `shut` addresses it
  does not: the gateway's own where it is a destination, since no rule opens
  anything at an organization's gateway, and a device the selector does not
  name. Two things about the gateway are put there by hand, for no door of an
  organization's makes them: a tag on its place, and a person's claim on its
  node, by which that person's id and handle name it and `autogroup:self`
  would count it among the person's devices.

  The other organizations name their gateways too: `waiting` and `closing`
  each by label, alias and range, and `side` both its own and `acme`'s, which
  has a second place there: a machine of the platform's that is not `side`'s
  gateway, so `side`'s policy gives nothing at it and nothing from it.

  ## `shared`

  The device of `acme` that has a second place in `side`: one node, two
  addresses, a policy at each.

  ## `credentials`

  Each organization's id with its tenant's credential, for whoever asks a
  question at the API's own door: saving a policy, or having one checked.

  ## `later`

  What an installation looks like some time on. Call it once, after the first
  question: `waiting`'s gateway is away, `closing` is closed, one person has
  left `acme` and taken a device with them, another's claim on a device has
  lapsed, `vendor`'s link is revoked, one device's only place is ended, and
  one of the devices `partner` exports has lost its place in `partner`. It
  queues the renders those owe and runs none.

  ## Rendering

  Building renders nothing but what an enrolment's own jobs render. Nothing
  here depends on a node holding a World.
  """

  import Ecto.Query
  import ExUnit.Assertions
  import Plug.Conn
  import Sixnet.OverlayFixtures
  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.Overlay
  alias Sixnet.Overlay.ClaimExpiry
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaim
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.OrgLinks
  alias Sixnet.Overlay.Policies
  alias Sixnet.Overlay.ReachGrant
  alias Sixnet.Overlay.Render
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Repo
  alias Sixnet.Tenants
  alias SixnetWeb.OverlayRouter

  @day 86_400
  @past "2020-01-01T00:00:00.000000Z"

  # The gateway's alone, on the device `acme` runs it on.
  @runner_port 7470

  @doc """
  The installation of `seed`. `scale: n` gives every organization `n` times
  the machines, for a question that wants it larger.
  """
  def build(seed, opts \\ []) when is_integer(seed) do
    :rand.seed(:exsss, {seed, seed + 1, seed + 2})
    scale = Keyword.get(opts, :scale, 1)
    platform!()

    one = tenant!()
    two = tenant!()

    acme = acme!(one, scale)
    side = side!(one, acme, scale)
    plain = plain!(one, scale)
    waiting = small!(one, "waiting", scale)
    closing = small!(one, "closing", scale)
    far = far!(two, one, acme)

    organizations = %{
      acme: acme.id,
      partner: acme.partner,
      vendor: acme.vendor,
      side: side,
      plain: plain,
      waiting: waiting,
      closing: closing,
      far: far
    }

    %{
      seed: seed,
      organizations: organizations,
      nodes: nodes(Map.values(organizations)),
      kinds: acme.kinds,
      gateway: acme.gateway_kinds,
      gateway_node: acme.gateway,
      shared: acme.shared,
      credentials:
        Map.new(organizations, fn
          {:far, id} -> {id, two.credential}
          {_name, id} -> {id, one.credential}
        end),
      later: fn -> later(one, acme, waiting, closing) end
    }
  end

  @doc """
  What `Sixnet.Overlay.Render.filters_v2_for/1` is given for every
  organization with a policy at once, and no node: every edge of every policy.
  Add `:node_id` for one node's.

  It is loaded as a render loads it: the live places of each such
  organization, a lapsed claim's read as inactive, the services a policy
  reads, the claims and the links.
  """
  def policy_input(now \\ DateTime.utc_now()) do
    policies =
      Network
      |> where([organization], is_nil(organization.closed_at))
      |> select([organization], organization.id)
      |> Repo.all()
      |> Policies.parsed_by_org()

    organizations = Map.keys(policies)

    grants =
      NodeGrant
      |> where([grant], grant.organization_id in ^organizations and grant.status == :active)
      |> preload(:organization)
      |> Repo.all()
      |> ClaimExpiry.view(now)

    services =
      NodeService
      |> where([service], service.organization_id in ^organizations)
      |> where(^NodeService.read_by_policy())
      |> preload(:organization)
      |> Repo.all()

    links = Map.new(organizations, &{&1, OrgLinks.consumer_link_context(&1)})

    %{
      reach_grants: [],
      grants: grants,
      services: services,
      policies: policies,
      claims: Map.new(organizations, &{&1, Policies.claims_with_handles(&1)}),
      platform_machines: Policies.platform_machines(organizations),
      links_by_org: Map.new(links, fn {id, context} -> {id, context.links_by_id} end),
      link_ceilings_by_org: Map.new(links, fn {id, context} -> {id, context.link_ceilings} end),
      now: now
    }
  end

  @doc "The addresses a node has in `input`, each as an edge writes it."
  def own_cidrs(input, node_id) do
    for grant <- input.grants,
        grant.node_id == node_id,
        grant.status == :active,
        into: MapSet.new() do
      Render.address(grant) <> "/128"
    end
  end

  @doc """
  Whether, of the TCP rules that name the kind's port, one has the address at
  the kind's end of it.
  """
  def covers?(filters, %{end: side, port: port}, address) do
    key = if side == :src, do: "src", else: "dst"

    Enum.any?(filters, fn filter ->
      filter[key] == address <> "/128" and filter["protos"] == [6] and
        Enum.any?(filter["port_ranges"], fn [first, last] -> first <= port and port <= last end)
    end)
  end

  # ── Tenants and people ────────────────────────────────────────────────────

  defp tenant! do
    name = "tenant-#{unique()}"
    {:ok, tenant, credential} = Tenants.create(name, login_origin: "https://#{name}.example")
    %{id: tenant.id, credential: credential}
  end

  defp person!(tenant, networks) do
    id = UUIDv7.generate()
    handle = "p#{unique()}@example.com"
    call!(tenant.credential, :put, "/people/#{id}", 200, %{label: "Person", handle: handle})
    for network <- networks, do: call!(tenant.credential, :put, members(network, id), 200)
    %{id: id, handle: handle}
  end

  defp members(network, person), do: "/networks/#{network}/members/#{person}"

  defp organization!(tenant) do
    id = network!(tenant.credential)
    admin = person!(tenant, [id])
    gateway = gateway_fixture(Actor.new(:user, id: admin.id, network_id: id, role: :manage))
    %{id: id, admin: admin, gateway: gateway.node.id}
  end

  defp machines!(tenant, network, count),
    do: for(_ <- 1..count, do: machine_node!(tenant.credential, network))

  defp devices!(network, person, count),
    do: for(_ <- 1..count, do: node!(network, %{user_id: person.id}))

  defp tag!(tenant, network, node, tags) do
    path = "/networks/#{network}/nodes/#{node}/tags"
    call!(tenant.credential, :put, path, 200, %{tags: tags})
  end

  # The gateway is the platform's machine, and no door of an organization's
  # tags it or gives a person a claim on it: both rows are made here.
  defp tag_gateway!(network, node, tags) do
    place = from(grant in NodeGrant, where: grant.node_id == ^node)
    {1, _} = Repo.update_all(where(place, organization_id: ^network), set: [tags: tags])
    :ok
  end

  defp claim_gateway!(network, node, person) do
    Repo.insert!(%NodeClaim{
      id: UUIDv7.generate(),
      node_id: node,
      tenant_id: Repo.get!(Network, network).tenant_id,
      user_id: person.id,
      name: "gateway",
      claimed_at: DateTime.utc_now()
    })
  end

  defp policy!(tenant, network, policy) do
    text = Jason.encode!(policy, pretty: true)
    answer = call(tenant.credential, :put, "/networks/#{network}/policy", %{policy: text})

    assert answer.status == 200,
           "the generated policy was refused: #{answer.resp_body}\n#{text}"

    :ok
  end

  # ── acme ──────────────────────────────────────────────────────────────────

  defp acme!(tenant, scale) do
    acme = organization!(tenant)
    id = acme.id

    ada = person!(tenant, [id])
    bob = person!(tenant, [id])
    cy = person!(tenant, [id])
    dee = person!(tenant, [id])

    [a1, a2, _a3] = ada_devices = devices!(id, ada, 3)
    [b2] = devices!(id, bob, 1)
    [c1] = devices!(id, cy, 1)
    [d1] = devices!(id, dee, 1)
    laptop = join!(tenant, id, bob, %{label: "laptop"})
    lapsing = join!(tenant, id, cy, %{label: "lapsing", claim_expires_in: 180 * @day})

    # Enough machines that a /124 has devices outside it.
    [m1, m2, m3, m4, m5, m6, m7, m8, m9 | _] =
      machines = machines!(tenant, id, 8 * scale + 12 + :rand.uniform(6))

    extras = for _ <- 1..(scale + :rand.uniform(2)), do: person!(tenant, [id])
    for person <- extras, do: devices!(id, person, :rand.uniform(3))

    for node <- [m1, m2], do: tag!(tenant, id, node, ["tag:db"])
    for node <- [m3, a2], do: tag!(tenant, id, node, ["tag:web"])

    for node <- Enum.drop(machines, 9),
        :rand.uniform(3) == 1,
        do: tag!(tenant, id, node, ["tag:spare"])

    tag!(tenant, id, m9, ["tag:gw"])
    tag_gateway!(id, acme.gateway, ["tag:gw"])

    gail = person!(tenant, [id])
    [g1, g2] = devices!(id, gail, 2)
    claim_gateway!(id, acme.gateway, gail)

    # A port that is the gateway's alone, and an ordinary one somebody shared.
    {:ok, _runner} =
      Overlay.declare_service(Actor.system(:test, network_id: id), Repo.get!(Node, m4), %{
        organization_id: id,
        kind: :vmrunner,
        port: @runner_port,
        destination: nil
      })

    web = service!(tenant.credential, id, m5, 8080)
    reach!(tenant, id, %{node_id: b2, service_id: web, expires_at: in_an_hour()})

    partner = provider!(tenant, acme, 2, ["tcp:5432-5440", "udp:53"])
    vendor = provider!(tenant, acme, 1, ["tcp:6000-6010"])
    [h1, h2] = partner.hosts

    address = &address!(id, &1)
    label = &Repo.get_by!(NodeGrant, node_id: &1, organization_id: id).dns_label
    outside = &outside(id, address.(&1), [acme.gateway | machines] ++ ada_devices)
    whole = cidr(Repo.get!(Network, id).overlay_prefix)

    # A selector, a device it covers and one it does not. `:both` is asked at
    # each end of a rule, `:src` and `:dst` at that end alone.
    selectors = [
      {"everybody", :both, "*", m1, acme.gateway},
      {"every person's device", :both, "autogroup:member", a1, m1},
      {"a group", :both, "group:eng", b2, c1},
      {"a group of one named by id", :both, "group:ops", c1, d1},
      {"a tag", :both, "tag:db", m1, m3},
      {"a person by id", :both, "user:#{dee.id}", d1, c1},
      {"a person by handle", :both, bob.handle, laptop.id, a1},
      {"a device by name", :both, label.(m4), m4, m5},
      {"the gateway by name", :src, label.(acme.gateway), acme.gateway, m1},
      {"a host of one address", :both, "box", m5, m6},
      {"a host that is a prefix", :both, "lab", m6, outside.(m6)},
      {"an address", :both, address.(m7), m7, m5},
      {"a prefix", :both, prefix(address.(m2), 124), m2, outside.(m2)},
      {"the organization's whole prefix", :both, whole, m1, h1}
    ]

    ports = Stream.iterate(20_000, &(&1 + 1))

    {kinds, acls} =
      selectors
      |> Enum.flat_map(fn
        {kind, :both, selector, covered, uncovered} ->
          [{kind, :src, selector, covered, uncovered}, {kind, :dst, selector, covered, uncovered}]

        one_end ->
          [one_end]
      end)
      |> Enum.zip(ports)
      |> Enum.map(fn {{kind, side, selector, covered, uncovered}, port} ->
        rule =
          case side do
            :src -> acl([selector], ["#{label.(m8)}:#{port}"], "tcp")
            :dst -> acl(["user:#{cy.id}"], ["#{bracketed(selector)}:#{port}"], "tcp")
          end

        {%{
           kind: kind,
           end: side,
           port: port,
           covered: address.(covered),
           uncovered: address.(uncovered)
         }, rule}
      end)
      |> Enum.unzip()

    # What can stand at one end only, or needs the other end to be something.
    particular = [
      {%{
         kind: "a person's other devices",
         end: :dst,
         port: 21_000,
         covered: address.(a2),
         uncovered: address.(c1)
       }, acl(["group:eng"], ["autogroup:self:21000"], "tcp")},
      {%{
         kind: "a person's own devices, at both ends",
         end: :src,
         port: 21_001,
         covered: address.(a1),
         uncovered: address.(m1)
       }, acl(["autogroup:self"], ["autogroup:self:21001"], "tcp")},
      {%{
         kind: "one device a link brings",
         end: :dst,
         port: 5433,
         covered: address.(h1),
         uncovered: address.(h2)
       }, grant(["group:eng"], ["link:#{partner.slug}/#{partner.label.(h1)}"], ["tcp:5433"])},
      {%{
         kind: "every device a link brings",
         end: :dst,
         port: 5434,
         covered: address.(h2),
         uncovered: address.(m1)
       }, grant(["*"], ["link:#{partner.slug}/*"], ["tcp:5434", "udp:53"])}
    ]

    # Wider than the provider's export, which is then the most it can be; and
    # the gateway as a destination, of which nothing is asserted.
    unasserted = [
      grant(["tag:web"], ["link:#{partner.slug}/*"], ["5436-6000"]),
      grant(["tag:web"], ["link:#{vendor.slug}/*"], ["tcp:6000-6005"]),
      acl(["tag:web"], ["#{label.(acme.gateway)}:21500"], "tcp")
    ]

    gw = acme.gateway
    near = inside(id, address.(gw), ada_devices ++ machines)
    far = outside.(gw)

    # A selector that names the gateway, the other devices it names that are
    # asked about, and a device it does not name.
    gateway_selectors = [
      {"its address", address.(gw), [], m7},
      {"a range it is in", prefix(address.(gw), 124), [near], far},
      {"a host that is its address", "door", [], m7},
      {"a host that is a range it is in", "porch", [near], far},
      {"its label", label.(gw), [], m7},
      {"a tag it carries", "tag:gw", [m9], m7},
      {"a group with its label in it", "group:gwlabel", [b2], m7},
      {"a group with its address in it", "group:gwaddress", [], m7},
      {"a group with a host that is it in it", "group:gwhost", [m5], m7},
      {"the organization's whole prefix", whole, [m1, m9], h1},
      {"the id of a person with a claim on it", "user:#{gail.id}", [g1], m7},
      {"the handle of a person with a claim on it", gail.handle, [g1], m7}
    ]

    gateway_ports = Stream.iterate(22_000, &(&1 + 1))

    gateway_rules =
      gateway_selectors
      |> Enum.flat_map(fn selector -> [{:src, selector}, {:dst, selector}] end)
      |> Enum.zip(gateway_ports)
      |> Enum.map(fn
        {{:src, {kind, selector, others, not_named}}, port} ->
          # A rule from the gateway stays a rule from the gateway.
          {%{
             kind: kind,
             end: :src,
             port: port,
             opened: Enum.map([gw | others], address),
             shut: [address.(not_named)]
           }, acl([selector], ["#{label.(m8)}:#{port}"], "tcp")}

        {{:dst, {kind, selector, others, not_named}}, port} ->
          # Nothing is opened at the gateway; what else is named is opened.
          {%{
             kind: kind,
             end: :dst,
             port: port,
             opened: Enum.map(others, address),
             shut: Enum.map([gw, not_named], address)
           }, acl(["user:#{cy.id}"], ["#{bracketed(selector)}:#{port}"], "tcp")}
      end)

    gateway_grants = [
      {%{
         kind: "its label, its tag and its host in one grant",
         end: :dst,
         port: 22_900,
         opened: [address.(m9)],
         shut: [address.(gw), address.(m7)]
       }, grant(["group:eng"], [label.(gw), "tag:gw", "door"], ["tcp:22900"])},
      {%{
         kind: "its label, in a grant",
         end: :src,
         port: 22_901,
         opened: [address.(gw)],
         shut: [address.(m7)]
       }, grant([label.(gw)], ["tag:db"], ["tcp:22901"])}
    ]

    # `autogroup:self` is each device with the others its person has. The
    # gateway is not one of those, whoever has a claim on its node; where the
    # rule's sources name it, it is still a source.
    gateway_self = [
      {[
         %{
           kind: "the other devices of a person with a claim on it",
           end: :dst,
           port: 22_950,
           opened: [address.(g1), address.(g2)],
           shut: [address.(gw), address.(m7)]
         },
         %{
           kind: "it, a source to the other devices of a person with a claim on it",
           end: :src,
           port: 22_950,
           opened: [address.(gw), address.(g1)],
           shut: [address.(m7)]
         }
       ], acl(["user:#{gail.id}"], ["autogroup:self:22950"], "tcp")},
      {[
         %{
           kind: "a person's own devices at both ends, the person with a claim on it",
           end: :dst,
           port: 22_951,
           opened: [address.(g1), address.(g2)],
           shut: [address.(gw), address.(m7)]
         },
         %{
           kind: "a person's own devices at both ends, the person with a claim on it",
           end: :src,
           port: 22_951,
           opened: [address.(g1), address.(g2)],
           shut: [address.(gw), address.(m7)]
         }
       ], acl(["autogroup:self"], ["autogroup:self:22951"], "tcp")}
    ]

    named = [label.(gw), "tag:gw", "door", "porch", "group:gwlabel", "user:#{gail.id}"]

    pool = %{
      src:
        ["*", "autogroup:member", "group:eng", "tag:db", "tag:web", "tag:spare", bob.handle] ++
          ["user:#{dee.id}", label.(m4), "box", "lab", whole] ++ named,
      dst:
        ["*", "autogroup:member", "group:eng", "tag:db", "tag:web", "tag:spare", bob.handle] ++
          ["user:#{dee.id}", label.(m4), "box", "lab", "link:#{vendor.slug}/*"] ++ named
    }

    policy!(tenant, id, %{
      "groups" => %{
        "group:eng" => [ada.handle, bob.handle],
        "group:ops" => ["user:#{cy.id}"],
        "group:gwlabel" => [label.(gw), bob.handle],
        "group:gwaddress" => [address.(gw)],
        "group:gwhost" => ["door", "box"]
      },
      "tagOwners" => %{
        "tag:db" => ["*"],
        "tag:web" => ["*"],
        "tag:spare" => ["*"],
        "tag:gw" => ["*"]
      },
      "hosts" => %{
        "box" => address.(m5),
        "lab" => prefix(address.(m6), 124),
        "door" => address.(gw),
        "porch" => prefix(address.(gw), 124)
      },
      "acls" =>
        acls ++
          Enum.map(gateway_rules ++ gateway_self, &elem(&1, 1)) ++
          for({_kind, %{"action" => _} = rule} <- particular, do: rule) ++
          for(%{"action" => _} = rule <- unasserted, do: rule) ++
          random(pool, 6, &random_acl/1),
      "grants" =>
        Enum.map(gateway_grants, &elem(&1, 1)) ++
          for({_kind, %{"ip" => _} = rule} <- particular, do: rule) ++
          for(%{"ip" => _} = rule <- unasserted, do: rule) ++
          random(pool, 6, &random_grant/1)
    })

    %{
      id: id,
      partner: partner.id,
      vendor: vendor.id,
      vendor_link: vendor.link,
      shared: a1,
      ada: ada,
      dee: dee,
      laptop: laptop,
      lapsing: lapsing,
      placeless: List.last(machines),
      exported: h2,
      gateway: gw,
      gail: gail,
      gateway_kinds:
        Enum.map(gateway_rules ++ gateway_grants, &elem(&1, 0)) ++
          Enum.flat_map(gateway_self, &elem(&1, 0)),
      kinds: kinds ++ Enum.map(particular, &elem(&1, 0))
    }
  end

  # An organization that exports `count` of its devices to `consumer`, and the
  # link the consumer accepted.
  defp provider!(tenant, consumer, count, ip) do
    provider = organization!(tenant)
    id = provider.id
    slug = Repo.get!(Network, consumer.id).slug
    hosts = machines!(tenant, id, count)
    others = machines!(tenant, id, 2)
    for host <- hosts, do: tag!(tenant, id, host, ["tag:shared"])

    policy!(tenant, id, %{
      "tagOwners" => %{"tag:shared" => ["*"]},
      "exports" => [%{"to" => slug, "dst" => ["tag:shared"], "ip" => ip}],
      "acls" => [acl(["*"], ["tag:shared:5432"], "tcp")]
    })

    %{"link" => %{"id" => link}, "token" => token} =
      call!(tenant.credential, :post, "/networks/#{id}/links", 201, %{consumer_slug: slug})

    call!(tenant.credential, :post, "/networks/#{consumer.id}/links/accept", 200, %{token: token})

    %{
      id: id,
      slug: Repo.get!(Network, id).slug,
      link: link,
      hosts: hosts,
      others: others,
      label: &Repo.get_by!(NodeGrant, node_id: &1, organization_id: id).dns_label
    }
  end

  # ── The other organizations ───────────────────────────────────────────────

  # One of acme's devices has a second place here, and the policy has rules
  # for it at its address here.
  defp side!(tenant, acme, scale) do
    side = organization!(tenant)
    id = side.id

    for person <- [acme.ada, acme.gail],
        do: call!(tenant.credential, :put, members(id, person.id), 200)

    [s1, s2 | _] = machines!(tenant, id, 3 * scale + :rand.uniform(3))
    tag!(tenant, id, s1, ["tag:side"])

    {:ok, _place} =
      Overlay.grant_address(
        Actor.system(:test, network_id: id),
        Repo.get!(Node, acme.shared),
        Repo.get!(Network, id)
      )

    {:ok, _place} =
      Overlay.grant_address(
        Actor.system(:test, network_id: id),
        Repo.get!(Node, acme.gateway),
        Repo.get!(Network, id)
      )

    visiting = address!(id, acme.gateway)
    own = Repo.get_by!(NodeGrant, node_id: side.gateway, organization_id: id).dns_label

    policy!(tenant, id, %{
      "tagOwners" => %{"tag:side" => ["*"]},
      "acls" => [
        # Another organization's gateway is a machine of the platform's that
        # is not the gateway here: neither of these two rules gives anything.
        acl(["*"], ["#{bracketed(visiting)}:9300"], "tcp"),
        acl([visiting], ["tag:side:9301"], "tcp"),
        # Nor do a rule of every protocol at it, and a rule from it to every
        # port.
        acl(["tag:side"], ["#{bracketed(visiting)}:9305"], nil),
        acl([visiting], ["*:*"], "tcp"),
        acl(
          ["*"],
          ["#{own}:9302", "#{bracketed(prefix(address!(id, side.gateway), 124))}:9303"],
          "tcp"
        ),
        acl([own], ["tag:side:9304"], "tcp"),
        acl(["*"], ["*:22,443"], nil),
        acl([acme.ada.handle], ["tag:side:53"], "udp"),
        acl(["tag:side"], ["#{bracketed(address!(id, acme.shared))}:9000-9010"], "tcp"),
        acl([address!(id, s2)], ["autogroup:member:*"], "icmpv6")
      ]
    })

    id
  end

  # No policy: a World of the first shape, with a path somebody shared.
  defp plain!(tenant, scale) do
    plain = organization!(tenant)
    id = plain.id
    [p1, p2 | _] = machines!(tenant, id, 2 * scale + 1)
    person = person!(tenant, [id])
    [device] = devices!(id, person, 1)
    web = service!(tenant.credential, id, p1, 8080)
    ssh = service!(tenant.credential, id, p1, 22, "ssh")
    reach!(tenant, id, %{node_id: p2, service_id: web, expires_at: in_an_hour()})
    reach!(tenant, id, %{node_id: device, service_id: ssh, expires_at: in_an_hour()})
    id
  end

  # A policy, a few devices, a path somebody shared.
  defp small!(tenant, _name, scale) do
    small = organization!(tenant)
    id = small.id
    [w1, w2 | _] = machines!(tenant, id, 2 * scale + 1)
    person = person!(tenant, [id])
    [device] = devices!(id, person, 1)
    tag!(tenant, id, w1, ["tag:db"])
    web = service!(tenant.credential, id, w1, 8080)
    reach!(tenant, id, %{node_id: device, service_id: web, expires_at: in_an_hour()})

    gateway = Repo.get_by!(NodeGrant, node_id: small.gateway, organization_id: id).dns_label
    around = prefix(address!(id, small.gateway), 124)

    policy!(tenant, id, %{
      "tagOwners" => %{"tag:db" => ["*"]},
      "hosts" => %{"door" => address!(id, small.gateway)},
      "acls" => [
        acl(["*"], ["#{gateway}:22", "door:23"], "tcp"),
        acl([gateway], ["tag:db:5433", "*:8080"], "tcp"),
        acl(["tag:db"], ["#{bracketed(around)}:9100"], "tcp"),
        acl([around], ["*:9200"], "tcp"),
        acl(["*"], ["*:22"], nil),
        acl([person.handle], ["tag:db:5432"], "tcp"),
        acl(["tag:db"], ["#{bracketed(address!(id, w2))}:9000"], "tcp")
      ]
    })

    id
  end

  # Another tenant's organization, where the laptop that joined acme is
  # attached: one node, with a place in each tenant.
  defp far!(tenant, _one, acme) do
    far = organization!(tenant)
    id = far.id
    person = person!(tenant, [id])
    [f1 | _] = machines!(tenant, id, 3)
    tag!(tenant, id, f1, ["tag:far"])
    attach!(tenant, id, person, acme.laptop, acme.id)

    policy!(tenant, id, %{
      "tagOwners" => %{"tag:far" => ["*"]},
      "acls" => [
        acl(["*"], ["*:443"], "tcp"),
        acl([person.handle], ["tag:far:8000-8100"], nil),
        acl(["tag:far"], ["autogroup:member:22"], "tcp")
      ]
    })

    id
  end

  # ── Later ─────────────────────────────────────────────────────────────────

  defp later(tenant, acme, waiting, closing) do
    Repo.update_all(
      from(service in NodeService,
        where: service.organization_id == ^waiting and service.kind == :gateway
      ),
      set: [status: :declared]
    )

    {:ok, _jobs} = RenderWorker.enqueue_organization(waiting)

    call!(tenant.credential, :put, "/networks/#{closing}/closure", 200)
    call!(tenant.credential, :delete, members(acme.id, acme.dee.id), 200)

    expiry = "/nodes/#{acme.lapsing.id}/claim-expiry"
    call!(tenant.credential, :put, expiry, 200, %{expires_at: @past, shorten: true})

    link = "/networks/#{acme.vendor}/links/#{acme.vendor_link}"
    call!(tenant.credential, :delete, link, 200)

    # A device whose only place is ended, and one that loses its place at
    # home while it is still exported.
    for {organization, node} <- [{acme.id, acme.placeless}, {acme.partner, acme.exported}] do
      place = Repo.get_by!(NodeGrant, node_id: node, organization_id: organization)
      {:ok, _ended} = Grants.deactivate(Actor.system(:test), place, "generated")
    end

    :ok
  end

  # ── Rules ─────────────────────────────────────────────────────────────────

  defp acl(src, dst, nil), do: %{"action" => "accept", "src" => src, "dst" => dst}
  defp acl(src, dst, proto), do: Map.put(acl(src, dst, nil), "proto", proto)

  defp grant(src, dst, ip), do: %{"src" => src, "dst" => dst, "ip" => ip}

  defp random(pool, count, rule), do: for(_ <- 1..count, do: rule.(pool))

  # Below the ports the kinds' rules are on, so that a rule on one of those
  # ports is that kind's rule and no other.
  @ranges ["22", "80,443", "8000-8100", "8050-8200", "7000-8000", "1-5000"]

  defp random_acl(pool) do
    case Enum.random([nil, nil, "tcp", "udp", "sctp", 47, "icmpv6"]) do
      "icmpv6" ->
        acl(some(pool.src), Enum.map(some(pool.dst), &"#{bracketed(&1)}:*"), "icmpv6")

      proto ->
        acl(some(pool.src), Enum.map(some(pool.dst), &"#{bracketed(&1)}:#{range()}"), proto)
    end
  end

  defp random_grant(pool) do
    ip =
      for _ <- 1..:rand.uniform(3) do
        case Enum.random([nil, "tcp", "udp", "sctp", "icmpv6"]) do
          nil -> range()
          "icmpv6" -> "icmpv6:*"
          proto -> "#{proto}:#{range()}"
        end
      end

    grant(some(pool.src), some(pool.dst), ip)
  end

  defp some(selectors), do: Enum.take_random(selectors, :rand.uniform(2))
  defp range, do: Enum.random(@ranges)

  # An address or a prefix in an `acls` destination is in square brackets.
  defp bracketed(selector) do
    [address | _length] = String.split(selector, "/")

    case :inet.parse_address(String.to_charlist(address)) do
      {:ok, _address} -> "[#{selector}]"
      {:error, _not_one} -> selector
    end
  end

  # ── A device that joins as a device does ──────────────────────────────────

  defp join!(tenant, network, person, body) do
    path = members(network, person.id) <> "/enrollments"
    %{"enrollment" => material} = call!(tenant.credential, :post, path, 201, body)
    device = Map.put(register!(material), :credential, nil)
    run_jobs()
    exchange = Map.take(material, ~w(enrollment_id nonce))

    assert {200, %{"node_credential" => credential}} =
             as_device(device, network, :post, "/overlay/enroll/exchange", exchange)

    %{device | credential: credential}
  end

  defp attach!(tenant, network, person, device, from) do
    path = members(network, person.id) <> "/enrollments"
    %{"enrollment" => material} = call!(tenant.credential, :post, path, 201, %{label: "work"})
    material = Map.take(material, ~w(enrollment_id nonce))
    assert {200, _attached} = as_device(device, from, :post, "/overlay/enroll/attach", material)
    run_jobs()
  end

  defp run_jobs, do: Oban.drain_queue(queue: :overlay, with_recursion: true, with_safety: false)

  defp as_device(device, network, method, path, body) do
    conn =
      Plug.Test.conn(method, path, Jason.encode!(body))
      |> put_req_header("content-type", "application/json")
      |> put_req_header("x-overlay-peer", address!(network, device.id))
      |> put_req_header("x-node-capver", "2")

    conn =
      if device.credential,
        do: put_req_header(conn, "authorization", "Bearer " <> device.credential),
        else: conn

    conn = OverlayRouter.call(conn, OverlayRouter.init([]))
    {conn.status, if(conn.resp_body != "", do: Jason.decode!(conn.resp_body))}
  end

  defp reach!(tenant, network, body) do
    %{"id" => id} = call!(tenant.credential, :post, "/networks/#{network}/reach", 201, body)
    assert Repo.get!(ReachGrant, id)
    id
  end

  # ── Addresses ─────────────────────────────────────────────────────────────

  # The prefix of this length the address is in.
  defp prefix(address, length) do
    {:ok, tuple} = address |> String.to_charlist() |> :inet.parse_address()
    <<kept::bitstring-size(^length), _rest::bitstring>> = bits(tuple)
    masked = <<kept::bitstring, 0::size(128 - length)>>
    "#{masked |> groups() |> :inet.ntoa()}/#{length}"
  end

  defp bits(tuple), do: for(group <- Tuple.to_list(tuple), into: <<>>, do: <<group::16>>)
  defp groups(bits), do: for(<<group::16 <- bits>>, do: group) |> List.to_tuple()

  defp cidr(%Postgrex.INET{address: address, netmask: netmask}),
    do: "#{:inet.ntoa(address)}/#{netmask}"

  # One of these devices whose address is inside the /124 of `address`.
  defp inside(network, address, nodes) do
    around = prefix(address, 124)

    found = Enum.find(nodes, &(prefix(address!(network, &1), 124) == around))
    assert found, "no other device of the organization is inside #{around}"
    found
  end

  # One of these devices whose address is outside the /124 of `address`.
  defp outside(network, address, nodes) do
    inside = prefix(address, 124)

    found = Enum.find(nodes, &(prefix(address!(network, &1), 124) != inside))
    assert found, "every device of the organization is inside #{inside}"
    found
  end

  defp nodes(organizations) do
    Repo.all(
      from(grant in NodeGrant,
        where: grant.organization_id in ^organizations,
        distinct: true,
        select: grant.node_id
      )
    )
  end

  defp unique, do: System.unique_integer([:positive])
end
