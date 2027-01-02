defmodule Sixnet.Overlay.Render do
  @moduledoc """
  The two documents the overlay is made of, rendered from facts already loaded.

  `world_for/6` is what the head serves a node (master §2.4) and `config_for/6`
  is what the node pulls for itself (master §2.5). Both are **pure**: they
  issue no query, read no application config, and take no clock of their own.
  Everything they need arrives in their arguments, which is what makes a World
  reproducible from a set of rows and testable with plain structs.

  Every key in both documents is a **string**. The rendered map is stored as
  JSON and compared byte-for-byte against the previous revision to decide
  whether a revision is worth writing at all, so it may not depend on the
  ordering of atom keys.

  ## The arguments are the loaded facts, not the answer

  `grants`, `services` and `reach_grants` are the rows this render needs —
  this node's, and the far end of every path it touches. Each renderer selects
  what its own document wants out of them: `addresses`, `names` and the config's
  `grants` are this node's rows, while a filter's two ends, every service's
  `address` and the config's `egress.via` are read out of the same lists by node
  and organization. `Sixnet.Overlay.RenderWorker` therefore loads one set of
  inputs and renders both documents from it, and a caller cannot hand the two
  renderers facts that disagree.

  Rows must arrive preloaded: a `NodeGrant`'s `:organization` (for its slug and
  its `/80`) and a `NodeService`'s `:organization` (for its slug, and for the
  `/80` the config orders its services by). An address is never stored — it is
  the organization's prefix plus the grant's `host_index`, rendered here through
  `Sixnet.Overlay.Prefix.address/2` and nowhere else.

  A row this render needs and was not handed is a **loader that did not load
  it**, and it raises: `fetch_grant!/3` and `fetch_service!/2` name the
  endpoint that is missing and nothing else. That is a different thing entirely
  from a row that is present and dead, which renders nothing.

  ## Filters, and the two gates on them

  **Every edge comes from `reach_grants` and from nothing else** (design §8:
  the renderer has no implicit edges). That is a rule about what may ADD a
  path, not about which tables are read — `filters_for/1` also reads
  `node_grants` for the two addresses an edge runs between and `node_services`
  for the port and the status. Two gates close over the rows it reads:

    * **approval** — a service is rendered only while its status is `approved`.
      A path pointing at a still-`declared` listener renders nothing, which is
      why `Sixnet.Overlay.ReachGrants.grant/2` happily accepts a declared
      service: approval is what the renderer waits for, not what opening a path
      waits for.
    * **liveness** — a path is rendered only while it is `:active` *and* its
      `expires_at` has not passed. The expiry sweeper is S5's, so until it
      lands a lapsed path keeps an `:active` row; the clock is what keeps it out
      of a filter either way. `Sixnet.Overlay.ReachGrants.active_for_org/2`
      applies the same predicate in SQL when the worker loads, and the renderer
      applies it again on the rows it was handed — a row is only as fresh as
      the job that last swept it.

  An endpoint whose grant is `:inactive` renders no edge for the same reason
  `Sixnet.Overlay.Grants.deactivate/3` gives: a deactivated grant leaves no
  address to render the path from.

  ### The service is the authority on its own organization

  `reach_grants.organization_id` is **copied** from the service the path points
  at (`Sixnet.Overlay.ReachGrants.grant/2` reads it off the row), so both
  ends of an edge are looked up under `service.organization_id` and never under
  the path's own copy of it. A path whose copy disagrees with its service is a
  replicated column that has drifted from its source — corruption, not a
  policy — so it renders nothing and **raises**, naming the path. Rendering it
  under the path's own organization would draw a filter in a tenant the
  listener does not live in, which is exactly the leak a node holding grants in
  two organizations would exploit. `reach_grants_service_org_fkey` is the
  database saying the same thing one layer down; this is the renderer refusing
  to paper over a row that somehow got past it.

  ### Both directions, always

  Master §2.4's example lists a rule whose `src` is the node's own address, so a
  World carries the rules where its node is the **source**. A Tailscale client
  enforces its packet filter on **inbound** traffic, so a World must also carry
  the rules where its node is the **destination**, or default-deny is enforced
  nowhere. `world_for/6` renders the union: every path where the node is the
  grantee, plus every path whose service lives on the node.

  ### The platform's own edges are rows like any other

  Design §8's three platform edges — every node → the gateway on 443, the
  gateway → every approved service in the organization on its declared port,
  the gateway → every node's `api` port — are persisted `platform_default`
  grants written by `Sixnet.Overlay.Grants.derive_platform_defaults/3`, not
  a special case in here. Re-confirmed against design §8 while writing this:
  "every approved service" is **every kind**, `db` and `egress` included, so
  the gateway holds a path to a customer's database listener and to their
  egress relay as soon as either is approved. That is as designed — the
  gateway is the mothership's one door onto the overlay and `Sixnet.DB` and
  the relay's own admit call are the second boundary in front of each (design
  §8 invariant 5) — and it is written down here because it is the edge a
  reviewer is most likely to read as an accident.

  ## `services` is what a node hosts; `leasable` is what the gateway may reach

  Two lists, and the separation is the point. `services` means *this node's own
  listeners* in every document, exactly as v1 meant it. `leasable` is the
  gateway's directory: every approved service of another node's on the far end
  of a live path it holds as grantee, which are filters `world_for/6` renders
  too. The gateway's lease API resolves a `node_service_id` to an
  address and a port (`node/internal/gateway/lease.go`), and a document naming
  only the gateway's own listener resolves every other node to a 404 — which is
  what S4's Task 7 found, and why the fix is here rather than in Go.

  Merging the two would have been shorter and is the thing not to do. The lease
  surface would then be *whatever `services` happens to contain*, so a renderer
  bug that over-populated a node's own list would widen what a lease authorises;
  and the gateway's own listener, which is in `services` and must never be
  leasable, would need an exception rather than simply not being in the other
  list. Two lists means the Go side reads `leasable` and only `leasable`, and
  nothing a bug does to `services` can be leased.

  `leasable` is `[]` for every node that is not the gateway. Every other node
  dials by the addresses its World's filters and its DNS answers already carry.
  `gateways/1` is the test — an approved listener of kind `gateway` on this
  node — because the kind is the identity (design §8).

  Five conditions gate an entry: the path is live, the service is approved, the
  node hosting it is `:active`, both ends hold an active grant in its
  organization, and the service is not on the gateway's own node. The first,
  second and fourth are `edge/4`'s, so the directory cannot name what the
  filters would drop. The third is redundant against a database nothing has broken — a revoked
  node's grants and services go with it in one transaction — and it is here
  because this list is the one that authorises a connection. The fifth is
  because a lease is a connection to another node: what the gateway hosts is in
  its `services` and never here, whatever its kind and whatever path is held to
  it.

  ## A default path to a service is the gateway's

  `Sixnet.Overlay.Grants.derive_platform_defaults/3` writes a
  `platform_default` path for two things only: a node's own way to the
  gateway's listener, and the gateway's way to an approved service, with the
  organization's gateway as its grantee. The second is drawn, in the filters
  and in `leasable`, only while its grantee is the node with the
  organization's approved gateway listener (`gateways/1`), whatever row a node
  holds: a machine of the platform's that is not the gateway reaches no
  service of a tenant's. While an organization has no approved gateway no such
  path is drawn, and a node that waits for one holds its World less that rule
  (`Sixnet.Overlay.RenderWorker`, `:awaiting_gateway`).

  ## A path to a Sites computer or a runner's door is its own gateway's

  A `site_runtime` or `vmrunner` service is drawn, in the filters and in
  `leasable`, only for a `platform_default` path held by the gateway of its own
  organization as it stands now. A node that was the gateway there and is no
  longer, or is one in another organization only, draws nothing whatever row it
  still holds. This is
  `Sixnet.Overlay.ReachGrants`' rule asked again of the rows in hand, because
  the gateway can move after a path was written.

  Entries in both lists have the same shape, including `address`: the HOST's
  address in the service's organization, a node's own in `services` and the far
  node's in `leasable`. That is what a lease dials; `grants[]` answers a
  different question and only ever about this node. It is a field the pinned Go
  decoder already knows (`config.Service.Address`), so one struct decodes both
  lists — and an empty address there is `ErrNotReachable`, which is what a
  half-rendered document should be.

  ## A device that is there by a link takes no service

  A node's place in an organization is its own or a link's
  (`NodeGrant.link_id`), one row, never both. Where it is a link's, the node
  is the provider's, and what reaches it there is the consumer's policy cut
  down to the provider's export (docs/policy.md, "Links between
  organisations"; `Sixnet.Overlay.Policy.Compiler`). A service of that
  organization on that node would be a second way in that the export does not
  bound, so it is not one:

    * a path to it draws no edge (`edge/4`), in either end's World, so
      `check` refuses it and no lease is answered for it;
    * it is in no gateway's `leasable` (`leasable?/4`);
    * it is not among the node's own `services`, so the device is not told to
      listen for it (`own_services/3`);
    * selected as the organization's relay, it is no node's `egress`.

  And the link goes one way: the provider's devices are given nothing in the
  consumer. So a path that such a node holds there draws no edge either
  (`edge/4`), to the organization's gateway or to anything else, and no
  service is leasable to it (`leasable?/4`).

  `Sixnet.Overlay.Services`, `Sixnet.Overlay.Refusals` and
  `Sixnet.Overlay.ReachGrants` refuse to write such a service or such a
  path. This is the same rule asked of the rows in hand, for one written
  before those doors refused it or by a writer that goes round them: the row
  stays as it is and renders nothing, so a link that is revoked and made
  again, or an export that changes, brings nothing of it back.
  `Sixnet.Release.link_guest_services_report/0` lists the rows.

  What the policy and the export allow is untouched: that is a compiled edge,
  not a path, and it names no service.

  ## Sixnet owns the node's name, and the head is told what it is

  A node's fully-qualified overlay name is composed **here**, out of the
  label on its grant, the organization's slug and `opts.base_domain`, and it
  is carried on every `names[]` entry as `fqdn` — `<label>.<slug>.<base>.`,
  trailing dot and all. The World carries `base_domain` at the top level too,
  because the head needs the name space itself to build the search domains it
  hands a client, and deriving it back out of an `fqdn` would be a second
  answer to what the base domain is.

  The alternative was the head composing the name from its own
  `dns.base_domain`, which is what the fork did: one identity owned by two
  systems, agreeing only for as long as two configurations happen to match. A
  node's name is a fact about the grant it is named by, so it is rendered
  beside the address that grant gives it and the head is a consumer of both.

  Label and slug are rendered exactly as stored — each is already lowercase by
  its own constraint — so a name in a document is the one a query for those
  rows would predict.

  ## Peers are derived, not listed

  Master §2.4 carries no `peers` array. The head derives the visible peer set
  from `filters` — every address appearing as `src` or `dst`, minus the node's
  own — and reads each peer's own World for its addresses and names. Nothing
  peer-shaped is added here.

  ## Ordering is part of the contract

  Organizations come out in prefix-index order everywhere they appear — the
  World's `addresses`, `names` and `dns`, and the config's `grants` and
  `services`. Not string order: `…:10::` sorts before `…:2::` as text and that
  is not the order an operator reading two organizations expects, and not slug
  order either, or one document would carry two. Filters are collapsed per
  `{src, dst}` with a sorted, deduped `ports` list and then sorted by
  `{src, dst, ports}`; services by `{organization prefix index, port, id}`. Two
  renders of one set of facts are therefore the same bytes, and a revision is
  written only when something really moved.
  """

  alias Sixnet.Overlay.Egress.Allowlist
  alias Sixnet.Overlay.Kinds
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.OrgEgress
  alias Sixnet.Overlay.Policy.Compiler
  alias Sixnet.Overlay.Prefix
  alias Sixnet.Overlay.ReachGrant

  @renderer_version 1
  @world_v2_version 2

  @doc """
  The version of the document shapes this module renders.

  It is a property of the renderer rather than of a row, which is why
  `Sixnet.Overlay.Render.Store` takes it as an argument instead of reaching
  for it: a rebuild of an old revision is stamped with the version that wrote
  it.
  """
  @spec renderer_version() :: pos_integer()
  def renderer_version, do: @renderer_version

  @doc "The renderer version used for World documents carrying v2 port-range/proto filters."
  @spec world_v2_version() :: pos_integer()
  def world_v2_version, do: @world_v2_version

  @doc """
  The World document the head serves for this node — master §2.4, v1.

  `opts` carries what the renderer may not read for itself:

    * `:revision` — the number `Sixnet.Overlay.Render.Store` allocated;
    * `:platform_hostname` and `:gateway_addresses` — the `dns` records. The
      hostname is one string; the addresses are a map from organization id to
      that organization's gateway address, and it must carry every organization
      this node holds a live grant in. One missing is a loader that did not
      load it, and raises.
    * `:base_domain` — the overlay's own name space. It is what every
      `names[]` entry is qualified under and what the document carries at the
      top level; see the moduledoc for why Sixnet composes the name rather
      than the head.
    * `:public_records` — `{name, ip_address}` pairs mirroring the public
      DNS for names under the base domain; see "Public records" below.
    * `:derp_map` — rendered verbatim, it is configuration;
    * `:now` — the clock the liveness gate is judged against;
    * `:awaited` — the organizations the node is live in that have no gateway,
      where there are any. Then this is not a World to write: it has no
      platform record for those, and `within/3` cuts the World the node holds
      down to it. Without the key a gateway that is missing raises, as above.

  `org_egress` is not read. It is in the signature so the worker holds one
  input tuple for both documents: an egress path is an ordinary reach grant
  with basis `org_egress_selection`, so it is already in `reach_grants`, and
  the World carries no egress material of its own.

  ## One name, one record per organization

  `dns` carries **one record per live grant this node holds**: the same
  platform hostname, resolving to a different gateway in each organization's
  own `/80`. Several answers for one name is the point rather than a
  duplication — `tsnode`'s `SourceFor` (`node/internal/tsnode/addr.go`) picks
  the source address by the DESTINATION's `/80` and has no fallback, so each
  answer is dialled from the address of the organization it belongs to, and the
  gateway's filter admits it. A single record would send every dial out of one
  tenant's `/80` and the other tenant's gateway would drop it.

  The record has a **name and an address and no type** (design §13): the pinned
  client ignores an extra record whose type is non-empty, and the fork's
  `Type string` field is `json:",omitempty"`, so the absent key decodes to `""`.
  The v0 fork emitted `"AAAA"` here and the records were silently dropped.

  ## Public records

  A joined node routes the whole base domain to 6net's resolver, so a public
  name under it — the 6net.io website — would not resolve there at all.
  `:public_records` mirrors those names: each is rendered once per World, after
  the platform records, with the same name-and-address shape. An address is
  IPv4 or IPv6 and the client tells which from the value, so a name with both
  an A and an AAAA record is two pairs. Anything that is not one whole address
  would be dropped by the client without a word, and a name outside the base
  domain would never be asked of 6net's resolver, so either is a
  misconfiguration and raises.

  ## A computer's own node

  `"computer"` is `true` on the World of a computer's own node
  (`Sixnet.Overlay.ComputerNodes`, passed as `:computer`) and absent from
  every other. Head refuses any other node on a session that came through the
  computer listener.
  """
  @spec world_for(
          Node.t(),
          [NodeGrant.t()],
          [NodeService.t()],
          [ReachGrant.t()],
          OrgEgress.t() | nil,
          map()
        ) :: map()
  def world_for(%Node{} = node, grants, services, reach_grants, _org_egress, opts) do
    own = own_grants(grants, node.id)
    own_direct = Enum.filter(own, &is_nil(&1.link_id))
    services_by_id = by_id(services)
    policies = Map.get(opts, :policies, %{})
    claims = Map.get(opts, :claims, %{})
    platform_machines = Map.get(opts, :platform_machines, %{})
    links_by_org = Map.get(opts, :links_by_org, %{})
    link_ceilings_by_org = Map.get(opts, :link_ceilings_by_org, %{})
    touching_reach = Enum.filter(reach_grants, &touches?(&1, node.id, services_by_id))

    {version, filters} =
      if map_size(policies) == 0 do
        {@renderer_version,
         filters_for(%{
           reach_grants: touching_reach,
           grants: grants,
           services: services,
           now: opts.now
         })}
      else
        {@world_v2_version,
         filters_v2_for(%{
           reach_grants: touching_reach,
           grants: grants,
           services: services,
           policies: policies,
           claims: claims,
           platform_machines: platform_machines,
           links_by_org: links_by_org,
           link_ceilings_by_org: link_ceilings_by_org,
           node_id: node.id,
           now: opts.now
         })}
      end

    link_dns = link_dns_records(own_direct, grants, filters, links_by_org, opts.base_domain)

    %{
      "renderer_version" => version,
      "revision" => opts.revision,
      "head_node_id" => node.head_node_id,
      "base_domain" => opts.base_domain,
      "addresses" => Enum.map(own, &address/1),
      "names" => Enum.map(own, &name(&1, opts.base_domain)),
      "dns" =>
        (own_direct
         |> Enum.reject(&(&1.organization_id in Map.get(opts, :awaited, [])))
         |> Enum.map(
           &%{
             "name" => opts.platform_hostname,
             "addr" => fetch_gateway!(opts.gateway_addresses, &1.organization_id)
           }
         )) ++ Enum.map(opts.public_records, &public_record!(&1, opts.base_domain)) ++ link_dns,
      "filters" => filters,
      "derp_map" => opts.derp_map
    }
    |> computer(opts.computer)
  end

  @doc """
  A World as it was rendered, cut down to what `now` carries: the World
  `world_for/6` makes of the node today. Nothing is added to it.

  For `Sixnet.Overlay.RenderWorker` when it cannot render the node whole. A
  node goes on holding the World it was last given, and that World must not
  admit what has ended since. Section by section:

    * `addresses` and `names` — those `now` has. They are the node's live
      places, a place it holds as a guest through a link among them.
    * `filters` — of each rule, the ports `now` has a rule for between the
      same two ends. A rule left with none goes. This is where a peer is
      taken away too: the head tells a node of a peer by the rules of its
      World, and has nothing else to go by.
    * `dns` — the records `now` has: the platform's name in each
      organization, the public records, and a linked organization's names,
      which `now` writes only where a rule reaches them.

  Everything else is configuration and stays as it was: the relay map, the
  base domain, the node's id on the head, whether it is a computer's.

  ## What cannot be asked of `now`

  `spared` are the gateways the node is waiting for: the address of each in
  an organization that has no approved one, with the ports of its listener
  there (`Sixnet.Overlay.RenderWorker`, `:awaiting_gateway`). `now` has no
  record for such a gateway and no rule to it: a path to a gateway is one to
  its approved listener, and there is none. So two things stay that `now`
  does not have:

    * a record that resolves to one of those addresses;
    * of a rule to one of those addresses, the listener's ports, for every
      protocol the rule is for.

  That is the way back to the mothership, which a node keeps through a
  gateway's replacement. Nothing else to that address is kept for being to
  it: a rule to another port there is cut like any other, to what `now` has
  between the same two ends. A rule *from* a gateway is not spared at all:
  its paths to a node's listeners are default paths, which `now` draws only
  for the organization's approved gateway ("A default path to a service is
  the gateway's"). A node that waits loses them, and is given the paths of
  the gateway that is placed.

  ## Two shapes of rule

  The held World and `now` may be of different versions, since a policy can
  come or go while a node waits. A rule is compared as what it lets through.
  One with no `protos` lets every protocol through, so it keeps a port only
  where `now` has a rule with none; one with `protos` keeps what `now` lets
  each of them through, by a rule for that protocol or by one for all. The
  rule that is left is in the shape it was held in. A rule in neither shape
  stays only if `now` has the same one.
  """
  @spec within(map(), map(), %{String.t() => [pos_integer()]}) :: map()
  def within(held, now, spared \\ %{}) do
    live = MapSet.new(Map.get(now, "addresses", []))
    addresses = Map.get(held, "addresses", [])
    names = Map.get(held, "names", [])
    records = MapSet.new(Map.get(now, "dns", []))

    names =
      if length(names) == length(addresses),
        do: for({address, name} <- Enum.zip(addresses, names), address in live, do: name),
        else: []

    Map.merge(held, %{
      "addresses" => Enum.filter(addresses, &(&1 in live)),
      "names" => names,
      "dns" =>
        Enum.filter(Map.get(held, "dns", []), &(&1 in records or is_map_key(spared, &1["addr"]))),
      "filters" => cut(Map.get(held, "filters", []), Map.get(now, "filters", []), spared)
    })
  end

  defp cut(held, now, spared) do
    passes = passes(now)

    Enum.flat_map(held, fn rule ->
      between = Map.get(passes, {rule["src"], rule["dst"]}, %{})
      cut_rule(rule, listening(between, rule, spared), now)
    end)
  end

  # What is let through to a spared address, with its listener's ports on
  # top, for every protocol.
  defp listening(passes, %{"dst" => dst}, spared) when is_binary(dst) do
    ports = for port <- Map.get(spared, dst |> String.split("/") |> hd(), []), do: {port, port}
    Map.update(passes, nil, ports, &(&1 ++ ports))
  end

  defp listening(passes, _rule, _spared), do: passes

  # What `now` lets through between each two ends: by protocol, and under
  # `nil` for every protocol, the ranges of ports.
  defp passes(rules) do
    for rule <- rules, ranges = ranges(rule), proto <- rule["protos"] || [nil], reduce: %{} do
      passes ->
        Map.update(passes, {rule["src"], rule["dst"]}, %{proto => ranges}, fn by_proto ->
          Map.update(by_proto, proto, ranges, &(&1 ++ ranges))
        end)
    end
  end

  defp ranges(%{"port_ranges" => ranges}) when is_list(ranges),
    do: for([first, last] <- ranges, do: {first, last})

  defp ranges(%{"ports" => ports}) when is_list(ports), do: Enum.map(ports, &{&1, &1})
  defp ranges(_rule), do: nil

  defp cut_rule(%{"ports" => ports} = rule, passes, _now) when is_list(ports) do
    let = let_through(rule, passes)

    case Enum.filter(ports, fn port -> Enum.any?(let, fn {a, b} -> port in a..b//1 end) end) do
      [] -> []
      left -> [%{rule | "ports" => left}]
    end
  end

  defp cut_rule(%{"port_ranges" => held} = rule, passes, _now) when is_list(held) do
    let = let_through(rule, passes)

    left =
      for [first, last] <- held,
          {a, b} <- let,
          max(first, a) <= min(last, b),
          do: {max(first, a), min(last, b)}

    case Compiler.merge_port_ranges(left) do
      [] -> []
      left -> [%{rule | "port_ranges" => Enum.map(left, fn {a, b} -> [a, b] end)}]
    end
  end

  defp cut_rule(rule, _passes, now), do: if(rule in now, do: [rule], else: [])

  # The ranges every protocol of the rule is let through on.
  defp let_through(rule, passes) do
    every = Map.get(passes, nil, [])

    case rule["protos"] do
      protos when is_list(protos) and protos != [] ->
        protos
        |> Enum.map(&Compiler.merge_port_ranges(every ++ Map.get(passes, &1, [])))
        |> Enum.reduce(fn ranges, let ->
          for {a, b} <- ranges, {c, d} <- let, max(a, c) <= min(b, d), do: {max(a, c), min(b, d)}
        end)

      _every_protocol ->
        Compiler.merge_port_ranges(every)
    end
  end

  @doc """
  A World as it was rendered, less the node's places at the addresses `gone`.
  `kept` are the addresses it still has a place at.

  For `Sixnet.Overlay.RenderWorker` when it cannot render the node whole and
  the World it holds names a place the node has lost. Out go the addresses,
  the names they answered to, every filter rule one of them is an end of, and
  the records of an organization the node is in no more, which are the ones
  that resolve into its `/80`. Nothing else is touched.

  It reads the sections `world_for/6` writes. One it does not know would be
  left as it is, so a section that can name an address belongs here too.
  """
  @spec without(map(), [String.t()], [String.t()]) :: map()
  def without(world, gone, kept) do
    gone = MapSet.new(gone)
    left = MapSet.difference(MapSet.new(gone, &net80/1), MapSet.new(kept, &net80/1))
    addresses = Map.get(world, "addresses", [])
    names = Map.get(world, "names", [])

    # A name per address, in the same order. A World that is not so is one
    # this cannot pair, and keeps no name.
    names =
      if length(names) == length(addresses),
        do: for({address, name} <- Enum.zip(addresses, names), address not in gone, do: name),
        else: []

    Map.merge(world, %{
      "addresses" => Enum.reject(addresses, &(&1 in gone)),
      "names" => names,
      "dns" =>
        Enum.reject(
          Map.get(world, "dns", []),
          &(&1["addr"] in gone or net80(&1["addr"]) in left)
        ),
      "filters" => Enum.reject(Map.get(world, "filters", []), &end_of?(&1, gone))
    })
  end

  @doc """
  A World of either version in the shape of the second: each rule's `ports` as
  the `port_ranges` they are, and the version it then is.

  Which version a World is written in is decided by whether any organization
  the node is in has a policy, so it is not one tenant's to read off a node
  another tenant has too (`Sixnet.Overlay.TenantView`). A rule the first
  version writes is the rule `filters_v2_for/1` writes for the same paths.
  """
  @spec ranged(map()) :: map()
  def ranged(%{} = world) do
    world = Map.put(world, "renderer_version", @world_v2_version)

    case world do
      %{"filters" => rules} when is_list(rules) ->
        %{world | "filters" => Enum.map(rules, &ranged_rule/1)}

      _no_rules ->
        world
    end
  end

  defp ranged_rule(%{"ports" => ports} = rule) when is_list(ports) do
    ranges =
      ports
      |> Enum.map(&{&1, &1})
      |> Compiler.merge_port_ranges()
      |> Enum.map(fn {first, last} -> [first, last] end)

    rule |> Map.delete("ports") |> Map.put("port_ranges", ranges)
  end

  defp ranged_rule(rule), do: rule

  defp end_of?(rule, gone) do
    (List.wrap(rule["src"]) ++ List.wrap(rule["dst"]))
    |> Enum.any?(&(is_binary(&1) and hd(String.split(&1, "/")) in gone))
  end

  # The `/80` an overlay address is in, and the text itself for anything
  # else, which is then in no organization's.
  defp net80(text) when is_binary(text) do
    case text |> String.split("/") |> hd() |> String.to_charlist() |> :inet.parse_address() do
      {:ok, {a, b, c, d, e, _f, _g, _h}} -> {a, b, c, d, e}
      _other -> text
    end
  end

  defp net80(other), do: other

  # Canonical provider FQDN aliases (`<source_label>.<provider_slug>.<base>`)
  # pointing at the consumer-org guest `/128` for every linked target this node
  # has a filter edge to, omitted when this node already holds a direct grant in
  # that provider org (preventing DNS collision with the direct `/80`).
  defp link_dns_records(_own_direct, _grants, _filters, links_by_org, _base_domain)
       when map_size(links_by_org) == 0,
       do: []

  defp link_dns_records(own_direct, grants, filters, links_by_org, base_domain) do
    direct_org_ids = MapSet.new(own_direct, & &1.organization_id)

    visible_dsts =
      filters
      |> Enum.map(& &1["dst"])
      |> MapSet.new()

    grants
    |> Enum.filter(&(&1.status == :active and not is_nil(&1.link_id)))
    |> Enum.flat_map(fn grant ->
      org_links = Map.get(links_by_org, grant.organization_id, %{})

      case Map.get(org_links, grant.link_id) do
        %{provider_org_id: provider_org_id} ->
          addr = address(grant)

          if MapSet.member?(visible_dsts, "#{addr}/128") and
               not MapSet.member?(direct_org_ids, provider_org_id) do
            # `grant.dns_label` is already "<source_label>.<provider_slug>".
            [%{"name" => "#{grant.dns_label}.#{base_domain}", "addr" => addr}]
          else
            []
          end

        nil ->
          []
      end
    end)
    |> Enum.uniq()
    |> Enum.sort_by(&{&1["name"], &1["addr"]})
  end

  # Written only when true: a `false` on every World would move every World.
  defp computer(world, true), do: Map.put(world, "computer", true)
  defp computer(world, false), do: world

  @doc """
  The config document the node pulls for itself — master §2.5, v1.

  `opts` carries `:revision`, `:capver_floor` (`Sixnet.Overlay.Capver.floor/0`,
  passed rather than read so this stays pure), `:now` — the same clock the
  World's liveness gate is judged against — `:gateway`, a map of `:address`,
  `:port` and `:ca_pem`, the last of which is S4's internal CA and is `nil`
  until it lands, `:update`, a map of `:latest_version`, `:min_version` and
  `:manifest_url` — and `:nodes`, the nodes hosting the services this render was
  handed. Those are loaded rows rather than configuration, and they travel in
  `opts` for the reason `:gateway_addresses` does in `world_for/6`: one document
  reads them, and widening both signatures for one of them would put a list in
  the World's arguments that the World never looks at.

  ## `services` is this node's own; `leasable` is the gateway's directory

  See the moduledoc. `services` is what this node hosts, in every document, and
  every entry carries the `address` its host listens on; an approved `vmrunner`
  or `site_runtime` entry, and no other, also carries `"forwardable": true`, the
  listeners the node's connector may hand to a local socket (T-642 D3, N-4).
  `leasable` is the far
  end of every live path the GATEWAY holds as grantee — what its lease API may
  resolve — and `[]` in every other node's document. `opts.nodes` is the rows
  `leasable?/4` reads the host's status from, and a service whose node was not
  loaded raises like any other missing row.

  ## The World is the authority, and this document never argues with it

  `org_egress` is the organization's policy — which relay it selected, and what
  the relay's preflight will show — and `reach_grants` is what says **this
  node** may use it. `"egress"` is rendered only where this node holds a live
  `org_egress_selection` path to the selected service, which is the same row
  `world_for/6` turns into the filter that carries the traffic. So the config
  never advertises a relay the filter would drop: a node told about an egress
  it may not reach spends its requests on a connection the destination's
  packet filter discards, and reports a network fault for a policy decision.

  The relay carries two allow lists, both drawn from the org's `allowed_hosts`
  and neither the whole of it. `preflight_allow` is the hostnames and wildcards,
  and is UX only — the node's local preflight proxy uses it to refuse a doomed
  request fast and legibly in the sandbox (§10), while the relay's admit call
  stays the sole authority. `literal_allow` is the IP-literal entries, and is
  NOT UX: design §6 refuses an IP-literal CONNECT target unless it was
  allowlisted *as a literal*, so the relay reads this list to know which
  literals it may dial at all — without it every allowlisted IP the org wrote is
  silently refused. `Allowlist.literal?/1` draws the line between the two.

  `"egress" => nil` is a **refusal and not a default** — an organization that
  has selected no relay has no egress, and does not fall back to the
  mothership. It is `nil` for a missing `org_egress`, a row selecting nothing,
  a relay that is not approved, a relay whose own grant is no longer active
  or is a link's and not its own, a node holding no path to it, and the node that **hosts** the selected relay: a
  relay does not exit through itself.

  ## Where its owner signs in

  `origin` is the sign-in address of the tenant that enrolled the node
  (`opts.origin`), and is left out where there is none to name. The node keeps
  the first one it is given and refuses a document that names another, so it
  never becomes a second tenant's. `opts.origins`, sign-in addresses by
  organization id, is given for a node more than one tenant has had: each of its
  `grants` then names its own tenant's. A node one tenant has gets no such key.

  ## What a lapse takes out

  `opts.claim_expiries` is when each tenant's claim on the node lapses, by
  tenant id, for the claims that have an expiry
  (`Sixnet.Overlay.ClaimExpiry`). Each of the node's `grants` in such a
  tenant's network carries `expires_at`. `opts.lapsed` is the node's places a
  lapse has taken out of `grants`, and `lapsed` names them, each with its
  `org`, `org_id` and the `expired_at` it lapsed at, so the node can say which
  network to sign in to again. Both keys are left out where there is nothing
  to say, so the document of a node no claim on has an expiry is the one it
  always was.

  ## The gateway of each organization

  `gateway` is one gateway, the home organization's (`home_for/6`). A node
  with a place in more than one organization has a gateway in each, and a
  port that is the gateway's alone is its own organization's gateway's. So
  each of the node's `grants` that is a place of its own carries
  `gateway_address`, the address of that organization's gateway there, from
  `opts.gateway_addresses`: the map the World's `dns` records are written from
  (`world_for/6`). The home's is the address `gateway` names.

  It is left out, not written as `nil`, where the map has no address for the
  organization, and on a place held through a link, whose organization's
  gateway is not this node's. `Sixnet.Overlay.RenderWorker` writes no config
  while an organization the node has a place of its own in has no gateway, so
  in a document it stores every such place carries one.

  The key came after nodes were in the field. A node that does not know it
  reads past it, and a node that does reads a document without it as one that
  names no gateway but the home's.

  Every other key is present even where its value is `nil`. The node decodes against
  `renderer_version`, and a missing key is indistinguishable from a renderer
  that broke.
  """
  @spec config_for(
          Node.t(),
          [NodeGrant.t()],
          [NodeService.t()],
          [ReachGrant.t()],
          OrgEgress.t() | nil,
          map()
        ) :: map()
  def config_for(%Node{} = node, grants, services, reach_grants, org_egress, opts) do
    grants_by_place = by_place(grants)
    origins = opts[:origins] || %{}
    expiries = opts[:claim_expiries] || %{}
    gateways = opts[:gateway_addresses] || %{}

    %{
      "renderer_version" => @renderer_version,
      "revision" => opts.revision,
      "capver_floor" => opts.capver_floor,
      "node_id" => node.id,
      "grants" => Enum.map(own_grants(grants, node.id), &place(&1, origins, expiries, gateways)),
      "services" => own_services(services, grants_by_place, node.id),
      "leasable" => leasable(node, services, grants_by_place, reach_grants, opts),
      "update" => %{
        "latest_version" => opts.update.latest_version,
        "min_version" => opts.update.min_version,
        "manifest_url" => opts.update.manifest_url,
        "checksums" => opts.update.checksums
      }
    }
    |> Map.merge(home_for(node, grants, services, reach_grants, org_egress, opts))
    |> then(fn config ->
      if opts[:origin], do: Map.put(config, "origin", opts.origin), else: config
    end)
    |> then(fn config ->
      case lapsed(opts[:lapsed] || [], expiries) do
        [] -> config
        lapsed -> Map.put(config, "lapsed", lapsed)
      end
    end)
  end

  @doc """
  The `gateway` and `egress` of `config_for/6`, which is where that document
  gets them, from the rows those two keys read and no more: the gateway's
  `opts.gateway`, and for the relay `org_egress`, its selected service, that
  service's host's grant and the node's own paths. `opts.now` is the clock.

  For `Sixnet.Overlay.RenderWorker.home_alone/2`, which answers what these two
  would be without loading what the rest of the document is rendered from.
  """
  @spec home_for(
          Node.t(),
          [NodeGrant.t()],
          [NodeService.t()],
          [ReachGrant.t()],
          OrgEgress.t() | nil,
          map()
        ) :: %{String.t() => map() | nil}
  def home_for(%Node{} = node, grants, services, reach_grants, org_egress, opts) do
    %{
      "egress" =>
        egress(node, by_place(grants), by_id(services), reach_grants, org_egress, opts.now),
      "gateway" => %{
        "address" => opts.gateway.address,
        "port" => opts.gateway.port,
        "ca_pem" => opts.gateway.ca_pem
      }
    }
  end

  defp place(%NodeGrant{} = grant, origins, expiries, gateways) do
    place = %{
      "org" => grant.organization.slug,
      "org_id" => grant.organization_id,
      "address" => address(grant),
      "label" => grant.dns_label
    }

    place =
      case Map.get(origins, grant.organization_id) do
        nil -> place
        origin -> Map.put(place, "origin", origin)
      end

    place =
      case Map.get(expiries, grant.organization.tenant_id) do
        nil -> place
        expires_at -> Map.put(place, "expires_at", DateTime.to_iso8601(expires_at))
      end

    case gateway_of(grant, gateways) do
      nil -> place
      address -> Map.put(place, "gateway_address", address)
    end
  end

  # The address of the organization's gateway there, for a place the node
  # holds itself. A place held through a link is a guest's: the organization's
  # gateway is not this node's, and the place names none.
  defp gateway_of(%NodeGrant{link_id: nil, organization_id: org_id}, gateways),
    do: Map.get(gateways, org_id)

  defp gateway_of(%NodeGrant{}, _gateways), do: nil

  # The places a lapse took out, in the order `grants` lists the rest.
  defp lapsed(places, expiries) do
    places
    |> Enum.sort_by(&org_index(&1.organization))
    |> Enum.map(fn %NodeGrant{} = grant ->
      %{
        "org" => grant.organization.slug,
        "org_id" => grant.organization_id,
        "expired_at" => DateTime.to_iso8601(Map.fetch!(expiries, grant.organization.tenant_id))
      }
    end)
  end

  @doc """
  The single filter builder: reach grants in, master §2.4 `filters` out.

  There is one of these and every caller uses it — `world_for/6` for the
  document, and S9's `net_check` and isolation ratchet for the question "which
  paths exist right now", which must be answered by the code that renders them
  or it is answering about a different network.

  The input is one map so the function stays self-contained: `:reach_grants`
  are the paths to consider, `:grants` and `:services` the rows their two ends
  and their ports are read from, `:now` the clock the liveness gate uses. See
  the moduledoc for the two gates and for why an absent grant raises where an
  inactive one renders nothing.
  """
  @spec filters_for(%{
          reach_grants: [ReachGrant.t()],
          grants: [NodeGrant.t()],
          services: [NodeService.t()],
          now: DateTime.t()
        }) :: [map()]
  def filters_for(%{reach_grants: reach_grants, grants: grants, services: services, now: now}) do
    grants_by_place = by_place(grants)
    services_by_id = by_id(services)
    gateways = gateways(services)

    reach_grants
    |> Enum.filter(&live?(&1, now))
    |> Enum.flat_map(&edge(&1, grants_by_place, services_by_id, gateways))
    |> collapse()
  end

  @doc """
  World v2 filter builder: unions live `reach_grants` with compiled per-org
  JSON ACL policies into `{src, dst, port_ranges, protos?}` maps.

  When `:node_id` is provided in the input map, ACL edges are narrowed to those
  whose source or destination is one of that node's active addresses.
  """
  @spec filters_v2_for(map()) :: [map()]
  def filters_v2_for(
        %{reach_grants: reach_grants, grants: grants, services: services, now: now} = input
      ) do
    grants_by_place = by_place(grants)
    services_by_id = by_id(services)
    gateways = gateways(services)
    policies = Map.get(input, :policies, %{})
    claims = Map.get(input, :claims, %{})
    platform_machines = Map.get(input, :platform_machines, %{})
    links_by_org = Map.get(input, :links_by_org, %{})
    link_ceilings_by_org = Map.get(input, :link_ceilings_by_org, %{})
    node_id = Map.get(input, :node_id)

    reach_edges =
      reach_grants
      |> Enum.filter(&live?(&1, now))
      |> Enum.flat_map(&edge(&1, grants_by_place, services_by_id, gateways))
      |> Enum.map(fn {src, dst, port} -> {src, dst, nil, {port, port}} end)

    policy_edges =
      compile_policy_edges(
        policies,
        grants,
        services,
        claims,
        platform_machines,
        links_by_org,
        link_ceilings_by_org,
        node_id
      )

    (reach_edges ++ policy_edges)
    |> collapse_v2()
  end

  defp compile_policy_edges(
         policies,
         _grants,
         _services,
         _claims,
         _machines,
         _links,
         _ceilings,
         _id
       )
       when map_size(policies) == 0,
       do: []

  defp compile_policy_edges(
         policies,
         grants,
         services,
         claims,
         platform_machines,
         links_by_org,
         link_ceilings_by_org,
         node_id
       ) do
    grants_by_org = Enum.group_by(grants, & &1.organization_id)
    services_by_org = Enum.group_by(services, & &1.organization_id)

    own_cidrs =
      if node_id do
        grants
        |> own_grants(node_id)
        |> MapSet.new(&"#{address(&1)}/128")
      else
        nil
      end

    Enum.flat_map(policies, fn {org_id, parsed_policy} ->
      org_grants = Map.get(grants_by_org, org_id, [])
      org_services = Map.get(services_by_org, org_id, [])
      org_claims = Map.get(claims, org_id, %{})

      Compiler.compile(
        parsed_policy,
        touching(own_cidrs, %{
          grants: org_grants,
          services: org_services,
          claims: org_claims,
          # Fetched, not defaulted: a caller that loads a policy and not the
          # platform's machines in its organization is refused here.
          platform_machines: Map.fetch!(platform_machines, org_id),
          links_by_id: Map.get(links_by_org, org_id, %{}),
          link_ceilings: Map.get(link_ceilings_by_org, org_id, %{})
        })
      )
    end)
    |> filter_for_node(own_cidrs)
  end

  # A render keeps the edges with an end at one of the node's own addresses.
  # `filter_for_node/2` below is that rule, and the only place it is written
  # as one. `:touching` is the saving: the renderer tells the compiler which
  # addresses it will keep, and the compiler builds no pair without one
  # (`Sixnet.Overlay.Policy.Compiler.compile/2`).
  #
  # So the filter now finds nothing to drop, and it stays as the guard: if
  # the compiler ever builds more than it was asked, a World still holds only
  # its own node's rules. It is no guard the other way. A compiler that
  # builds less is a World missing a rule, and only the comparison of the
  # narrowed compile with the whole one says so (`render_touching_test.exs`),
  # which also says that the filter has nothing left to drop.
  #
  # With no node there is no set, and every edge is compiled.
  defp touching(nil, opts), do: opts
  defp touching(own_cidrs, opts), do: Map.put(opts, :touching, own_cidrs)

  defp filter_for_node(edges, nil), do: edges

  defp filter_for_node(edges, own_cidrs) do
    Enum.filter(edges, fn {src, dst, _proto, _range} ->
      MapSet.member?(own_cidrs, src) or MapSet.member?(own_cidrs, dst)
    end)
  end

  defp collapse_v2(edges) do
    edges
    |> Enum.group_by(fn {src, dst, proto, _range} -> {src, dst, proto} end, fn {_src, _dst,
                                                                                _proto, range} ->
      range
    end)
    |> Enum.map(fn {{src, dst, proto}, ranges} ->
      merged =
        ranges
        |> Compiler.merge_port_ranges()
        |> Enum.map(fn {first, last} -> [first, last] end)

      base = %{"src" => src, "dst" => dst, "port_ranges" => merged}
      if proto, do: Map.put(base, "protos", [proto]), else: base
    end)
    |> Enum.sort_by(&{&1["src"], &1["dst"], &1["protos"] || [], &1["port_ranges"]})
  end

  # Both halves of Reading 1's union, asked of one path.
  defp touches?(%ReachGrant{} = reach, node_id, services_by_id) do
    reach.grantee_node_id == node_id or
      fetch_service!(services_by_id, reach.service_id).node_id == node_id
  end

  # Status and the clock. A missing `expires_at` is only ever one of
  # `ReachGrant.unbounded_bases/0`, which are bounded by grants and services
  # rather than by time — `reach_grants_expiry_unless_unbounded` says so in the
  # database, and naming the bases here means a row that got past it renders
  # nothing instead of living forever.
  defp live?(%ReachGrant{status: :active, basis: basis, expires_at: nil}, _now),
    do: basis in ReachGrant.unbounded_bases()

  defp live?(%ReachGrant{status: :active, expires_at: %DateTime{} = expires_at}, now),
    do: DateTime.compare(expires_at, now) == :gt

  defp live?(%ReachGrant{}, _now), do: false

  # One path, as zero or one `{src, dst, port}`. Both ends are looked up in the
  # SERVICE's organization — see the moduledoc: the path's own copy of it is a
  # replication of that one, and a copy that disagrees is corruption.
  defp edge(%ReachGrant{} = reach, grants_by_place, services_by_id, gateways) do
    service = fetch_service!(services_by_id, reach.service_id)

    if reach.organization_id != service.organization_id do
      raise "overlay render: reach grant #{reach.id} names org #{reach.organization_id}, " <>
              "its service names org #{service.organization_id}"
    end

    src = fetch_grant!(grants_by_place, reach.grantee_node_id, service.organization_id)
    dst = fetch_grant!(grants_by_place, service.node_id, service.organization_id)

    # Neither end by a link: see the moduledoc, "A device that is there by a
    # link takes no service".
    if service.status == :approved and src.status == :active and dst.status == :active and
         not by_link?(dst) and not by_link?(src) and
         permitted_source?(service, reach, gateways) do
      [{"#{address(src)}/128", "#{address(dst)}/128", service.port}]
    else
      []
    end
  end

  defp collapse(edges) do
    edges
    |> Enum.group_by(fn {src, dst, _port} -> {src, dst} end, fn {_src, _dst, port} -> port end)
    |> Enum.map(fn {{src, dst}, ports} ->
      %{"src" => src, "dst" => dst, "ports" => ports |> Enum.uniq() |> Enum.sort()}
    end)
    |> Enum.sort_by(&{&1["src"], &1["dst"], &1["ports"]})
  end

  # This node's live places, in organization prefix order — the order both
  # documents list a node's organizations in.
  defp own_grants(grants, node_id) do
    grants
    |> Enum.filter(&(&1.node_id == node_id and &1.status == :active))
    |> Enum.sort_by(&org_index(&1.organization))
  end

  # Declared and approved, never removed: the node has to know what it
  # advertised, and it may not serve what was withdrawn. And only where its
  # grant in that organization is still live, for the reason `edge/4` drops an
  # inactive endpoint: a deactivated grant leaves no address to serve on. And
  # only where that grant is its own: where it is there by a link it takes no
  # service (the moduledoc), so it is told of none.
  defp own_services(services, grants_by_place, node_id) do
    services
    |> Enum.filter(&(&1.node_id == node_id and &1.status != :removed))
    |> Enum.filter(fn service ->
      place = fetch_grant!(grants_by_place, node_id, service.organization_id)
      place.status == :active and not by_link?(place)
    end)
    |> Enum.sort_by(&{org_index(&1.organization), &1.port, &1.id})
    |> Enum.map(&own_service(&1, grants_by_place))
  end

  # A runner's door and a Sites computer's are the listeners a node's connector
  # may hand to a local socket (T-642 D3 N-4), and the document says so on those
  # entries alone, once approved: `"forwardable": true`, written only where it is
  # true, so every other node's document stays as it was and a connector reads
  # an absent key as false. Never on `leasable`, which is the gateway's
  # directory and not a node's own listeners.
  # Which kinds those are is `Sixnet.Overlay.Kinds`'s `carry`.
  defp own_service(%NodeService{status: :approved} = service, grants_by_place) do
    entry = service(service, grants_by_place)
    if Kinds.forwardable?(service), do: Map.put(entry, "forwardable", true), else: entry
  end

  defp own_service(%NodeService{} = service, grants_by_place),
    do: service(service, grants_by_place)

  # The far end of every path this node holds as grantee, for the one node that
  # is the platform's door — and `[]` for every other node. See the moduledoc:
  # a lease resolves a service id, and only a document that carries the service
  # can resolve it.
  defp leasable(%Node{} = node, services, grants_by_place, reach_grants, opts) do
    gateways = gateways(services)

    if node.id in Map.values(gateways) do
      services_by_id = by_id(services)
      nodes_by_id = by_id(opts.nodes)

      reach_grants
      |> Enum.filter(&(&1.grantee_node_id == node.id and live?(&1, opts.now)))
      |> Enum.map(&{&1, fetch_service!(services_by_id, &1.service_id)})
      |> Enum.filter(fn {reach, service} -> permitted_source?(service, reach, gateways) end)
      |> Enum.map(fn {_reach, service} -> service end)
      |> Enum.filter(&leasable?(&1, node.id, grants_by_place, nodes_by_id))
      |> Enum.sort_by(&{org_index(&1.organization), &1.port, &1.id})
      |> Enum.map(&service(&1, grants_by_place))
    else
      []
    end
  end

  # See the moduledoc, "A path to a Sites computer or a runner's door is its
  # own gateway's".
  #
  # A path to a service of a kind this release has no row for renders
  # nowhere, whoever holds it (`Sixnet.Overlay.Kinds`).
  defp permitted_source?(%NodeService{} = service, reach, gateways) do
    gateways? = Map.get(gateways, service.organization_id) == reach.grantee_node_id

    case Kinds.reach(service) do
      :gateway ->
        reach.basis == :platform_default and gateways?

      :closed ->
        false

      # A default path is a node's own to the gateway's listener, or the
      # gateway's to a service: see the moduledoc, "A default path to a
      # service is the gateway's".
      _open_or_owner ->
        reach.basis != :platform_default or service.kind == :gateway or gateways?
    end
  end

  # What makes a node the platform's door in an organization is that it hosts
  # the approved listener of kind `gateway` there — the kind IS the identity
  # (`Sixnet.Overlay.Grants.gateway_service/1` asks the same question of the
  # database, and asks the machine's tenancy on top of it). By organization;
  # `node_services_one_gateway_per_org` says there is at most one in each.
  defp gateways(services) do
    for %NodeService{kind: :gateway, status: :approved} = service <- services,
        into: %{},
        do: {service.organization_id, service.node_id}
  end

  # `edge/4`'s three conditions, asked of a path this node holds — the listener
  # is approved and both ends still have an address to be reached at — and two
  # more: the host is another node, and it is live. A revoked node's grants are
  # deactivated and its services removed in the same transaction
  # (`Sixnet.Overlay.Nodes.revoke/3`), so its liveness can only disagree with
  # `edge/4`'s three where something has gone wrong; a lease is
  # what this list authorises, and it is the list to be paranoid on. For the
  # same reason each end's place must be its own and not a link's, which is
  # `edge/4`'s too (the moduledoc, "A device that is there by a link takes no
  # service").
  defp leasable?(%NodeService{} = service, node_id, grants_by_place, nodes_by_id) do
    host = fetch_grant!(grants_by_place, service.node_id, service.organization_id)
    holder = fetch_grant!(grants_by_place, node_id, service.organization_id)

    service.node_id != node_id and service.status == :approved and
      fetch_node!(nodes_by_id, service.node_id).status == :active and
      host.status == :active and not by_link?(host) and
      holder.status == :active and not by_link?(holder)
  end

  # One service, as both lists spell it. `address` is the HOST's address in the
  # service's organization — its own for a node's own listener — because that
  # is what a lease dials; the node's `grants[]` answer a different question and
  # only about itself.
  defp service(%NodeService{} = service, grants_by_place) do
    %{
      "id" => service.id,
      "kind" => to_string(service.kind),
      "org" => service.organization.slug,
      "port" => service.port,
      "state" => to_string(service.status),
      "address" =>
        address(fetch_grant!(grants_by_place, service.node_id, service.organization_id))
    }
  end

  defp egress(_node, _grants_by_place, _services_by_id, _reach_grants, nil, _now), do: nil

  defp egress(
         _node,
         _grants_by_place,
         _services_by_id,
         _reach_grants,
         %OrgEgress{selected_service_id: nil},
         _now
       ),
       do: nil

  defp egress(
         %Node{} = node,
         grants_by_place,
         services_by_id,
         reach_grants,
         %OrgEgress{} = org_egress,
         now
       ) do
    service = fetch_service!(services_by_id, org_egress.selected_service_id)
    grant = fetch_grant!(grants_by_place, service.node_id, service.organization_id)

    cond do
      service.node_id == node.id -> nil
      service.status != :approved -> nil
      grant.status != :active -> nil
      # A relay on a device that is there by a link is no service: the moduledoc.
      by_link?(grant) -> nil
      not selects?(reach_grants, node.id, org_egress.selected_service_id, now) -> nil
      true -> relay(service, grant, org_egress)
    end
  end

  # The org's allowlist, split by `Allowlist.literal?/1` into the two lists the
  # node reads differently. `preflight_allow` is the hostnames and wildcards and
  # is display/preflight only; `literal_allow` is the IP-literal entries and is
  # the permission the relay's `CheckTarget` reads to dial a literal at all
  # (design §6, Task 2's amendment). Order within each list is the org's own, so
  # two renders of one allowlist are the same bytes.
  defp relay(%NodeService{} = service, %NodeGrant{} = grant, %OrgEgress{} = org_egress) do
    {literal_allow, preflight_allow} =
      Enum.split_with(org_egress.allowed_hosts, &Allowlist.literal?/1)

    %{
      "org" => service.organization.slug,
      "via" => address(grant),
      "port" => service.port,
      "preflight_allow" => preflight_allow,
      "literal_allow" => literal_allow
    }
  end

  # The one path that carries an organization's egress, held by THIS node: the
  # same row `world_for/6` turns into the filter the relay's packets travel on.
  defp selects?(reach_grants, node_id, service_id, now) do
    Enum.any?(reach_grants, fn %ReachGrant{} = reach ->
      reach.grantee_node_id == node_id and
        reach.service_id == service_id and
        reach.basis == :org_egress_selection and
        live?(reach, now)
    end)
  end

  @doc """
  The address a grant names, as both documents render it.

  The organization's `/80` plus the grant's host index, as a string. Public
  because the moduledoc's claim — an address is rendered *here and nowhere
  else* — has to survive its first caller outside a document:
  `Sixnet.Overlay.RenderWorker` builds `opts.gateway_addresses` out of the
  gateway's own grant, and a second `:inet.ntoa/1` there would be a second
  answer to what a grant's address is.

  The grant's `:organization` must be loaded, and the error tuple
  `Prefix.address/2` answers a bad index with is not a value to render.
  """
  @spec address(NodeGrant.t()) :: String.t()
  def address(%NodeGrant{organization: organization, host_index: host_index}) do
    %Postgrex.INET{address: address} = Prefix.address(organization.overlay_prefix, host_index)
    address |> :inet.ntoa() |> to_string()
  end

  # One place, as the name it answers to. `fqdn` is `hostname/2` with the
  # trailing dot a DNS record carries.
  defp name(%NodeGrant{} = grant, base_domain) do
    %{
      "org" => grant.organization.slug,
      "label" => grant.dns_label,
      "fqdn" => hostname(grant, base_domain) <> "."
    }
  end

  @doc """
  The name a grant answers to, `<label>.<slug>.<base_domain>`, with no trailing
  dot: what a person types after `ssh`.

  Composed HERE and nowhere else — see the moduledoc — from the label and slug
  exactly as they are stored, both of which are already lowercase by their own
  constraints. The grant's `organization` must be loaded.
  """
  @spec hostname(NodeGrant.t(), String.t()) :: String.t()
  def hostname(%NodeGrant{} = grant, base_domain),
    do: "#{grant.dns_label}.#{grant.organization.slug}.#{base_domain}"

  defp org_index(%{overlay_prefix: overlay_prefix}) do
    {:ok, index} = Prefix.index_of(overlay_prefix)
    index
  end

  # Whether a place is one a link gave, and not the node's own in that
  # organization. A node has one place in an organization, so never both.
  defp by_link?(%NodeGrant{link_id: link_id}), do: not is_nil(link_id)

  defp by_id(rows), do: Map.new(rows, &{&1.id, &1})

  # A grant is looked up by the PAIR — a node holds one grant per organization
  # and its address is the organization's, so `node_id` alone is not a key.
  defp by_place(grants), do: Map.new(grants, &{{&1.node_id, &1.organization_id}, &1})

  # The three "the loader did not load it" raises. Each names the endpoint it
  # was asked for and nothing else: a `Map.fetch!` here inspects the whole map,
  # which on these maps is every organization's prefix and every service's row
  # in one line nobody can read.
  defp fetch_grant!(grants_by_place, node_id, org_id) do
    case Map.fetch(grants_by_place, {node_id, org_id}) do
      {:ok, grant} -> grant
      :error -> raise "overlay render: no grant loaded for node #{node_id} in org #{org_id}"
    end
  end

  defp fetch_node!(nodes_by_id, node_id) do
    case Map.fetch(nodes_by_id, node_id) do
      {:ok, node} -> node
      :error -> raise "overlay render: no node loaded for #{node_id}"
    end
  end

  defp fetch_service!(services_by_id, service_id) do
    case Map.fetch(services_by_id, service_id) do
      {:ok, service} -> service
      :error -> raise "overlay render: no service loaded for #{service_id}"
    end
  end

  defp public_record!({name, addr} = record, base_domain) do
    case public_record_faults(record, base_domain) do
      [] -> %{"name" => name, "addr" => addr}
      [fault | _more] -> raise "overlay render: public record #{name} #{fault}"
    end
  end

  @doc """
  What is wrong with a public record, each said so as to follow its name, and
  `[]` where a World can have it. No World is rendered while one of
  `:public_records` has a fault.

  The name and the base domain are compared as they are written, their case and
  a final dot included. That is stricter than
  `Sixnet.Overlay.PlatformName.under?/2`.
  """
  @spec public_record_faults({String.t(), String.t()}, String.t()) :: [String.t()]
  def public_record_faults({name, addr}, base_domain) do
    address? = match?({:ok, _}, :inet.parse_strict_address(String.to_charlist(addr)))
    inside? = name == base_domain or String.ends_with?(name, "." <> base_domain)

    if(address?, do: [], else: ["has an invalid IP address #{inspect(addr)}"]) ++
      if(inside?, do: [], else: ["is outside the base domain #{inspect(base_domain)}"])
  end

  defp fetch_gateway!(gateway_addresses, org_id) do
    case Map.fetch(gateway_addresses, org_id) do
      {:ok, address} -> address
      :error -> raise "overlay render: no gateway address loaded for org #{org_id}"
    end
  end
end
