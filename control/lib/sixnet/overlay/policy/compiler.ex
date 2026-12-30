defmodule Sixnet.Overlay.Policy.Compiler do
  @moduledoc """
  Pure compiler from a validated per-organization JSON ACL policy (`acls` and
  `grants`, with orthogonal org-scoped tags and bilateral `link:` targets) to
  normalized overlay filter edges.

  Invariants enforced here:
    * Every edge stays strictly inside the organization's `/80`.
    * Tagging a device never erases its `user_id` ownership (`autogroup:self`
      and user selectors keep matching).
    * Link-guest grants (`not is_nil(grant.link_id)`) are excluded from `*`,
      `autogroup:member`, `autogroup:self`, `tag:*`, `group:*`, `hosts`, and
      ordinary `dns_label` selectors — they are matched ONLY by explicit
      `link:<provider-slug>/<label|*>` selectors, and every resulting edge is
      intersected with the provider organization's `exports` ceiling.
    * No rule opens anything at the organization's gateway, however the rule
      names it: by `*`, by its address or a range it is in, by a `hosts`
      alias, by its label, a tag or a group. The gateway is the platform's
      machine and what reaches it is the platform's to say, by a path it
      grants. It is the node of the organization's gateway listener from the
      moment the listener is declared until it is removed.
    * A machine of the platform's with a place in the organization and no
      gateway listener there is given nothing by the organization's policy,
      at either end and however a rule names it. That is the gateway's old
      node part way through a move: it keeps its place and its address while
      devices still hold a World that points at it, and it is on its way
      out. A rule written for "the gateway" by address or label would
      otherwise go on naming it. `:platform_machines` says which nodes those
      are. The platform's own organization is handed none: its machines are
      its own devices, and its own policy opens them.
    * Gateway-only service ports (`site_runtime`, `vmrunner`) are subtracted
      from every non-gateway source edge, and so is the port of a service
      whose kind this release has no row for; each from the moment the
      service is declared, approved or not (`closed_to_policy?/1`).
  """

  alias Sixnet.Overlay.Kinds
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.Policy.Validator
  alias Sixnet.Overlay.Prefix

  @type proto :: pos_integer() | nil
  @type port_range :: {non_neg_integer(), non_neg_integer()}
  @type edge :: {String.t(), String.t(), proto(), port_range()}
  @type cap :: {proto(), port_range()}

  @default_protos [6, 17, 58]

  @doc """
  Compiles `parsed_policy` (`acls` + `grants`) for one organization into
  `{src_cidr, dst_cidr, proto, {first, last}}` edges.

  Inputs in `opts`:
    * `:grants` — active `NodeGrant` structs in this organization (with `:organization` preloaded).
    * `:claims` — `%{node_id => %{user_id: uuid | nil, handle: String.t() | nil}}`.
    * `:services` — `NodeService` structs in this org: at least the ones
      `Sixnet.Overlay.NodeService.read_by_policy/0` names.
    * `:platform_machines` — the ids of the nodes with a place in this
      organization that are machines of the platform's
      (`Sixnet.Overlay.Policies.platform_machines/1`), the gateway among
      them. Required, and an empty set for the platform's own organization: a
      caller that leaves it out is refused here and compiles nothing, where it
      would otherwise compile as if there were no such machine.
    * `:links_by_id` — optional `%{link_id => %{provider_slug: String.t()}}` for guest grants.
    * `:link_ceilings` — optional `%{{link_id, node_id} => [cap]}` from the provider's `exports`.
    * `:touching` — optional `MapSet` of CIDRs, each one address as an edge
      writes it. Given, only the edges with an end in the set are compiled.
    * `:gateway_as_named` — true compiles as releases before this rule did: a
      rule that names the gateway as its destination opens what it asks for
      there, and a gateway whose listener is only declared is a node like any
      other. For `Sixnet.Overlay.Policies.gateway_report/1` alone, which says
      what the rule takes away; nothing that renders passes it. It reads no
      `:platform_machines`, and compiles as if the gateway were the only one.

  ## `:touching`

  A render keeps, of an organization's edges, the ones with an end at the
  node's own address (`Sixnet.Overlay.Render`). Under a rule from everybody to
  everybody that is two edges in every thousand at a thousand devices, and
  building the rest to drop them is what a render then spends its time on. So
  a render says which addresses it will keep, and no other pair is built.

  The set is asked of an edge's two ends, never of a selector. A selector is
  resolved first, to the devices it names: a prefix, a host, `*`, a tag, a
  person, a link. An edge is then written from one device's address to
  another's, and those two strings are what the set is asked. That is the same
  question, of the same strings, that the renderer's own filter asks of an
  edge once it is built, so what is given with `:touching` is what filtering
  the whole compile gives: the same edges, as many times each. Their order
  differs. Nothing is promised of the order of the edges either way.

  Without `:touching` every edge is compiled.

  ## A device that is there by a link

  It is opened the ports that both a rule and its provider's `exports` hold.
  An edge to it is of a pair of devices and not of a rule: the ports the pair
  has, in as few ranges of each protocol as hold them, however many openings
  of the policy and entries of the `exports` they are in.
  """
  @spec compile(map() | nil, map()) :: [edge()]
  def compile(nil, _opts), do: []

  def compile(%{} = policy, opts) do
    # A caller that names no addresses is given a context without the key,
    # which is every edge.
    ctx =
      case opts do
        %{touching: %MapSet{} = touching} -> narrowed(build_ctx(policy, opts), touching)
        _every_edge -> build_ctx(policy, opts)
      end

    compile_rules(policy, ctx)
  end

  @doc """
  How many device-to-device rules a policy comes to: one for each source of a
  rule, each device its destination entry names, and each range of ports it is
  given there. `opts` as for `compile/2`; `:touching` is not read.

  To the organization's own devices they are the edges `compile/2` gives. A
  device that is there by a link is given a range for each range the entry asks
  for and each its provider exports that have a port in common, and here each
  counts, where `compile/2` merges a pair's.

  None is built. An entry's are counted a destination at a time: the sources
  there are beside the destination's own node, times the ranges they are given
  at it (`each_opening/4`), which at a link's device is worked out from the
  ends of the ranges (`how_many/3`). A device two entries name, or two rules
  open on one port, is counted for each. A device that a rule's `src` names
  twice is one source, there and here.
  """
  @spec count(map() | nil, map()) :: non_neg_integer()
  def count(nil, _opts), do: 0

  def count(%{} = policy, opts) do
    ctx = build_ctx(policy, opts)
    ceilings = Map.new(ctx.link_ceilings, fn {guest, caps} -> {guest, ends_by_proto(caps)} end)

    each_opening(policy, ctx, 0, fn destination, sources, caps, count ->
      count + sources * how_many(caps, destination, ceilings)
    end)
  end

  @typedoc "What `prepare/2` read of an organization, for `opened_from/4`."
  @opaque prepared :: {map(), map()}

  @doc """
  Reads `parsed_policy` and an organization once, for a caller that asks of
  them many times with a few devices more each time: `opened_from/4`. `opts`
  as for `compile/2`; `:touching` is not read.

  A reading is good for the one save, or the one check, it was made in. It
  holds the policy and the organization as they were then and nothing tells it
  that either has changed, so it is not kept past that, nor handed to another.
  """
  @spec prepare(map(), map()) :: prepared()
  def prepare(%{} = policy, opts) do
    ctx = build_ctx(policy, opts)
    exported = Map.new(ctx.link_ceilings, fn {guest, caps} -> {guest, ranges_by_proto(caps)} end)
    {policy, Map.put(ctx, :exported, exported)}
  end

  @typedoc """
  What `opened_from/4` is asked: from which addresses, to which, each as an
  edge writes it, and on which ports of which one protocol.
  """
  @type asked :: %{
          from: MapSet.t(String.t()),
          to: MapSet.t(String.t()),
          proto: pos_integer(),
          ports: [non_neg_integer()]
        }

  @doc """
  What the policy opens from any of `asked.from` to each of `asked.to`, with
  the devices in `added` standing beside the organization's own: the ranges of
  ports, coalesced, and the addresses they are opened at. An address nothing
  is opened at is not there, and every other is there once.

  It answers for the ports and the protocol asked about and no other: a port
  of `asked.ports` is in the ranges of an address where, and only where,
  `compile/2` gives an edge from one of `asked.from` to it that holds the port
  and is of the protocol, or of every protocol and the one asked is one of
  those that stands for. That is of the policy and the `opts` that were
  prepared, with `added.grants` ahead of their `:grants` and `added.claims`
  among their `:claims`. A port that was not asked about may be in the ranges
  or not, whether or not it is open.

  No edge is built. Of each rule only what could hold one of the ports is
  read, and what it opens is found a destination at a time, whatever the
  number of sources (`each_opening/4`). Edges that are alike add nothing.

  An added device is a device of the organization's own like any other: a rule
  that names it by its address, label, tag, person or handle, or by `*`, finds
  it. Its node has no service and is no machine of the platform's, unless the
  prepared `opts` say so of its id.

  Selectors are resolved among every device, the added ones too, and the
  sources are picked from what a rule's `src` came to. They cannot be picked
  first: a bare name is a handle where any device has a person of that handle,
  and a label only where none does.

  `step` is called before each range a rule asks for is held to the ports, each
  look-up of a selector among the devices, each destination a rule opens
  something at, and each address's answer, so that a caller may stop: what it
  throws is not caught here.
  """
  @spec opened_from(prepared(), %{grants: [NodeGrant.t()], claims: map()}, asked(), (-> term())) ::
          [{[port_range()], [String.t()]}]
  def opened_from({policy, ctx}, %{grants: grants, claims: claims}, %{} = asked, step) do
    added =
      for %NodeGrant{status: :active} = grant <- grants, do: endpoint(grant, claims, ctx.facts)

    ctx =
      Map.merge(ctx, %{
        endpoints: added ++ ctx.endpoints,
        step: step,
        asked: %{asked | ports: asked.ports |> Enum.map(&{&1, &1}) |> merge_port_ranges()}
      })

    policy
    |> each_opening(ctx, %{}, fn destination, _sources, caps, opened ->
      case ranges_for(caps, asked.proto) do
        [] ->
          opened

        ranges ->
          Map.update(opened, {destination.cidr, guest(destination)}, [ranges], &[ranges | &1])
      end
    end)
    |> Enum.group_by(
      fn {{_cidr, guest}, ranges} ->
        step.()
        ranges |> Enum.concat() |> merge_port_ranges() |> let_through(guest, asked.proto, ctx)
      end,
      fn {{cidr, _guest}, _ranges} -> cidr end
    )
    |> Enum.reject(&match?({[], _cidrs}, &1))
  end

  defp ranges_for(caps, asked),
    do: for({proto, range} <- caps, stands_for?(proto, asked), do: range)

  # What a link guest's provider exports to it of the ranges its rules open,
  # in the one protocol asked about. `prepare/2` merged what is exported, so it
  # is done once for all that is asked.
  defp let_through(ranges, nil, _asked, _ctx), do: ranges

  defp let_through(ranges, guest, asked, ctx) do
    for {proto, exported} <- Map.get(ctx.exported, guest, %{}), stands_for?(proto, asked) do
      overlaps(ranges, exported)
    end
    |> Enum.concat()
    |> merge_port_ranges()
  end

  # What a rule's destination entries open, a destination at a time: `fun` is
  # given the device, how many of the rule's sources there are beside it, and
  # what those are given there. It is called twice for one where the gateway is
  # a source among others, for the gateway is given ports the others are not.
  #
  # Its edges are each of those sources with each of those caps. What a source
  # is given does not hang on which it is but for that (`effective_caps/4`), so
  # the pairs are not made to be counted, or to be asked whether there is one.
  #
  # A link guest's caps are those the entry asks for. What its provider exports
  # of them is for the caller to say.
  #
  # With `:asked`, only what could answer it: the rules and the caps on its
  # ports, from its sources to its destinations.
  defp each_opening(policy, ctx, acc, fun) do
    for section <- ["acls", "grants"], rule <- Map.get(policy, section, []), reduce: acc do
      acc ->
        # A rule that nothing is asked of has its sources looked up for nobody.
        with [_ | _] = entries <-
               rule |> Map.get("dst", []) |> Enum.flat_map(&entry(section, rule, &1, ctx)),
             [_ | _] = sources <- sources(rule, ctx) do
          open_entries(entries, rule, sources, ctx, acc, fun)
        else
          [] -> acc
        end
    end
  end

  defp open_entries(entries, rule, sources, ctx, acc, fun) do
    alike = alike(sources)

    for {target, caps} <- entries,
        {alike, destinations} <- pairings(target, rule, sources, alike, ctx),
        destination <- destinations,
        asked_of?(destination, ctx),
        {count, caps} <- given(alike, destination, caps, ctx),
        reduce: acc do
      acc -> fun.(destination, count, caps, acc)
    end
  end

  # A destination entry with what it asks for: none that asks for nothing, or
  # for nothing that is asked about.
  defp entry(section, rule, entry, ctx) do
    case section |> caps(rule, entry) |> Enum.filter(&asked_about?(&1, ctx)) do
      [] -> []
      caps -> [{written(entry), caps}]
    end
  end

  # A cap is given at a destination whole, in part or not at all, so one that
  # does not hold the port as it is written does not where it is given.
  defp asked_about?({proto, {first, last}}, %{asked: %{proto: asked, ports: ports}, step: step}) do
    step.()

    stands_for?(proto, asked) and
      Enum.any?(ports, fn {from, to} -> first <= to and from <= last end)
  end

  defp asked_about?(_cap, _ctx), do: true

  defp stands_for?(nil, proto), do: proto in @default_protos
  defp stands_for?(proto, asked), do: proto == asked

  defp asked_of?(destination, %{asked: %{to: to}}) do
    MapSet.member?(to, destination.cidr)
  end

  defp asked_of?(_destination, _ctx), do: true

  # The sources and the destinations an entry pairs, each of the one with each
  # of the other. For `autogroup:self` that is a person at a time.
  defp pairings("autogroup:self", rule, sources, _alike, ctx) do
    by_user = Enum.group_by(own_devices(ctx), & &1.user_id)

    for {user, own} <- sources |> self_sources(rule["src"], ctx) |> Enum.group_by(& &1.user_id),
        do: {alike(own), Map.get(by_user, user, [])}
  end

  defp pairings(target, _rule, _sources, alike, ctx), do: [{alike, destinations(target, ctx)}]

  # Sources by what sets apart what they are given: one of each kind, how many
  # there are, and how many of them are on each node.
  defp alike(sources) do
    for {_gateway?, [one | _] = sources} <- Enum.group_by(sources, & &1.gateway_source?),
        do: {one, length(sources), Enum.frequencies_by(sources, & &1.node_id)}
  end

  # A device is not opened to itself, so its own node is no source to it.
  defp given(alike, destination, caps, ctx) do
    ctx.step.()

    for {one, _count, _by_node} = alike <- alike,
        others = beside(alike, destination),
        others > 0,
        given =
          if(guest(destination), do: caps, else: effective_caps(one, destination, caps, ctx)),
        given != [],
        do: {others, given}
  end

  # How many of the sources `alike/1` put together are not on a device's node.
  defp beside({_one, count, by_node}, device), do: count - Map.get(by_node, device.node_id, 0)

  defp compile_rules(policy, ctx) do
    acls = Map.get(policy, "acls", [])
    grants = Map.get(policy, "grants", [])

    within_ceilings(
      Enum.flat_map(Enum.with_index(acls), &compile_acl_rule(&1, ctx)) ++
        Enum.flat_map(Enum.with_index(grants), &compile_grant_rule(&1, ctx)),
      ctx
    )
  end

  # The context of a narrowed compile: the set, and the devices in it that
  # `autogroup:self` pairs a source with, by person. They are the same for
  # every rule, so they are found once.
  defp narrowed(ctx, touching) do
    held_by_user =
      ctx
      |> own_devices()
      |> Enum.filter(&MapSet.member?(touching, &1.cidr))
      |> Enum.group_by(& &1.user_id)

    ctx |> Map.put(:touching, touching) |> Map.put(:held_by_user, held_by_user)
  end

  @typedoc """
  A `src` or `dst` entry of `acls` or `grants` whose selector matches the
  organization's gateway: where it is in the policy, the selector as the
  parsed policy holds it (an address is held as a `/128`), which side of its
  rule it is on, how many other nodes it names, and, for a destination, the
  edges it would open at the gateway if it opened any.
  """
  @type naming :: %{
          path: String.t(),
          selector: String.t(),
          side: :src | :dst,
          others: non_neg_integer(),
          at_gateway: [edge()]
        }

  @doc """
  The entries of `parsed_policy` that name the organization's gateway, in the
  order they are written. `opts` as for `compile/2`.

  `*` and `autogroup:member` never name it. An address, a range it is in, a
  `hosts` alias, its label, a tag it carries, or a group with any of those in
  it does, and so does `autogroup:self` as a destination where a person has a
  claim on the gateway's node: each device is paired with the others its
  person has.
  As a destination such an entry opens nothing at the gateway, and what it
  names beside the gateway it opens as before: `at_gateway` is what it is not
  given. As a source it is a rule from the gateway, which this leaves as it
  was, and `at_gateway` is empty.
  """
  @spec naming_the_gateway(map() | nil, map()) :: [naming()]
  def naming_the_gateway(nil, _opts), do: []

  def naming_the_gateway(%{} = policy, opts) do
    ctx = build_ctx(policy, opts)

    for %{side: side, rule: rule} = at <- entries(policy),
        named = named_by(at.selector, side, rule, ctx),
        gateways = Enum.filter(named, & &1.gateway?),
        gateways != [] do
      %{
        path: at.path,
        selector: at.selector,
        side: side,
        others: others(side, named, & &1.gateway?),
        at_gateway:
          if(side == :dst, do: at_gateway(at.section, rule, at.entry, gateways, ctx), else: [])
      }
    end
  end

  @typedoc """
  A `src` or `dst` entry of `acls` or `grants` whose selector matches a
  machine of the platform's that is not the organization's gateway: where it
  is in the policy, the selector as the parsed policy holds it, which side of
  its rule it is on, and how many nodes it names that it does open something
  at or from.
  """
  @type machine_naming :: %{
          path: String.t(),
          selector: String.t(),
          side: :src | :dst,
          others: non_neg_integer()
        }

  @doc """
  The entries of `parsed_policy` that name a machine of the platform's with a
  place in the organization and no gateway listener there, in the order they
  are written. `opts` as for `compile/2`.

  Such an entry opens nothing at the machine and nothing from it. What it
  names beside the machine it opens as before, and `others` counts those: as
  a destination, the nodes that are not the platform's; as a source, the
  nodes that are not such a machine, the gateway among them, since a rule
  from the gateway stands.
  """
  @spec naming_platform_machines(map() | nil, map()) :: [machine_naming()]
  def naming_platform_machines(nil, _opts), do: []

  def naming_platform_machines(%{} = policy, opts) do
    ctx = build_ctx(policy, opts)

    for %{side: side} = at <- entries(policy),
        named = named_by(at.selector, side, at.rule, ctx),
        Enum.any?(named, &machine?/1),
        do: naming(at, others(side, named, &machine?/1))
  end

  @doc """
  Both lists for whoever wants no edge: the entries `naming_the_gateway/2`
  gives, without `at_gateway`, and those `naming_platform_machines/2` gives,
  each in its order. `opts` as for `compile/2`.

  Both are of one look at what an entry names, and a selector that is written
  again is not looked up again. Where the organization has no gateway and no
  other machine of the platform's, no entry names one and none is looked up.
  """
  @spec naming_the_platforms(map() | nil, map()) :: %{
          gateway: [machine_naming()],
          machines: [machine_naming()]
        }
  def naming_the_platforms(nil, _opts), do: %{gateway: [], machines: []}

  def naming_the_platforms(%{} = policy, opts) do
    ctx = build_ctx(policy, opts)

    named =
      if Enum.any?(ctx.endpoints, &(&1.gateway? or machine?(&1))),
        do: policy |> entries() |> Enum.map_reduce(%{}, &named_once(&1, &2, ctx)) |> elem(0),
        else: []

    %{
      gateway: for({at, %{gateway: others}} when others != nil <- named, do: naming(at, others)),
      machines: for({at, %{machines: others}} when others != nil <- named, do: naming(at, others))
    }
  end

  # What an entry names beside the gateway, and beside the other machines of
  # the platform's: nil where it does not name one. `seen` has the entries
  # before it. What `autogroup:self` names as a destination is its rule's, and
  # what any other selector names on one side is the same in every rule.
  defp named_once(%{side: side, selector: selector} = at, seen, ctx) do
    key =
      if {side, selector} == {:dst, "autogroup:self"},
        do: {at.section, at.nth_rule},
        else: {side, selector}

    seen =
      Map.put_new_lazy(seen, key, fn ->
        named = named_by(selector, side, at.rule, ctx)
        beside = fn picked -> if Enum.any?(named, picked), do: others(side, named, picked) end
        %{gateway: beside.(& &1.gateway?), machines: beside.(&machine?/1)}
      end)

    {{at, Map.fetch!(seen, key)}, seen}
  end

  defp naming(at, others),
    do: at |> Map.take([:path, :selector, :side]) |> Map.put(:others, others)

  # Every `src` and `dst` entry of `acls` and `grants`, in the order they are
  # written.
  defp entries(policy) do
    for section <- ["acls", "grants"],
        {rule, nth_rule} <- Enum.with_index(Map.get(policy, section, [])),
        {side, key} <- [src: "src", dst: "dst"],
        {entry, nth} <- Enum.with_index(Map.get(rule, key, [])) do
      %{
        path: "$.#{section}[#{nth_rule}].#{key}[#{nth}]",
        section: section,
        nth_rule: nth_rule,
        rule: rule,
        side: side,
        entry: entry,
        selector: written(entry)
      }
    end
  end

  @typedoc "A machine of the platform's with a place here that is not the gateway."
  @type machine :: %{node_id: Ecto.UUID.t(), dns_label: String.t(), cidr: String.t()}

  @doc """
  The machines of the platform's with a place in the organization and no
  gateway listener there: the ones a policy gives nothing, at either end.
  `opts` as for `compile/2`.
  """
  @spec machines_beside_the_gateway(map()) :: [machine()]
  def machines_beside_the_gateway(opts) do
    for endpoint <- build_ctx(%{}, opts).endpoints, machine?(endpoint) do
      Map.take(endpoint, [:node_id, :dns_label, :cidr])
    end
  end

  # A machine of the platform's that is not the gateway here.
  defp machine?(endpoint), do: endpoint.platforms? and not endpoint.gateway?

  # The nodes an entry names that it opens something at, or from, beside the
  # ones `picked` picks. No destination opens anything at a machine of the
  # platform's, so as a destination none of them is one of the others.
  defp others(:dst, named, _picked), do: Enum.count(named, &(not &1.platforms?))
  defp others(:src, named, picked), do: Enum.count(named, &(not picked.(&1)))

  # Every node an entry names, the gateway among them where it names it.
  # `autogroup:self` as a destination names no node of its own: it is, for
  # each source of its rule, the other devices of that source's person, so
  # what it names is every device its rule would pair a source with. That is
  # whether there is a source beside the device's own node, so no pair is made.
  defp named_by("autogroup:self", :dst, rule, ctx) do
    as_named = %{ctx | gateway_as_named?: true}

    for {alike, own} <- pairings("autogroup:self", rule, sources(rule, ctx), [], as_named),
        device <- own,
        Enum.any?(alike, &(beside(&1, device) > 0)),
        do: device
  end

  defp named_by(selector, :dst, _rule, ctx), do: resolve_selector(selector, ctx, :dst)
  defp named_by(selector, :src, _rule, ctx), do: resolve_selector(selector, ctx, :local)

  defp sources(rule, ctx), do: rule_sources(Map.get(rule, "src", []), ctx)

  # The sources of a rule: every node its `src` names, except a machine of
  # the platform's that is not the gateway. A rule from the gateway stands. A
  # rule from the platform's machine that is no longer the gateway, or never
  # was, opens nothing: the tenant that wrote it for its gateway did not mean
  # the node the gateway moved away from.
  defp rule_sources(srcs, ctx) do
    srcs |> resolve_selectors(ctx, :local) |> Enum.reject(&machine?/1) |> asked_from(ctx)
  end

  # Of the sources a rule comes to, the ones `opened_from/4` was asked for.
  defp asked_from(endpoints, %{asked: %{from: from}}),
    do: Enum.filter(endpoints, &MapSet.member?(from, &1.cidr))

  defp asked_from(endpoints, _ctx), do: endpoints

  # An `acls` destination is a target with its ports; every other entry is the
  # selector itself.
  defp written(%{"target" => target}), do: target
  defp written(selector) when is_binary(selector), do: selector

  # The edges a destination entry would open at the gateway: its rule's
  # sources and ports, as `compile_acl_rule/2` and `compile_grant_rule/2` pair
  # them.
  defp at_gateway(section, rule, entry, gateways, ctx) do
    caps = caps(section, rule, entry)
    sources = sources(rule, ctx)

    cond do
      caps == [] ->
        []

      written(entry) == "autogroup:self" ->
        sources
        |> self_sources(rule["src"], ctx)
        |> own_pairs(Enum.group_by(gateways, & &1.user_id))
        |> own_edges(caps, %{ctx | gateway_as_named?: true})

      true ->
        sources
        |> emit_pairs(gateways, caps, Map.put(ctx, :entry, :one))
        |> within_ceilings(ctx)
    end
  end

  defp caps("acls", %{"action" => "accept", "proto" => proto}, entry),
    do: Enum.map(entry["port_ranges"], fn [a, b] -> {proto, {a, b}} end)

  defp caps("grants", %{"ip" => ips}, _entry) do
    Enum.flat_map(ips, fn %{"proto" => proto, "port_ranges" => raw_ranges} ->
      Enum.map(raw_ranges, fn [a, b] -> {proto, {a, b}} end)
    end)
  end

  defp caps(_section, _rule, _entry), do: []

  @doc """
  Compiles a provider organization's `exports` rules targeting `consumer_slug`.

  Returns `%{node_id => %{source_label: String.t(), caps: [cap]}}` for every
  active non-gateway, non-guest provider node matched by at least one export
  rule for `consumer_slug`.
  """
  @spec compile_exports(map() | nil, String.t(), map()) ::
          %{Ecto.UUID.t() => %{source_label: String.t(), caps: [cap()]}}
  def compile_exports(nil, _consumer_slug, _opts), do: %{}

  def compile_exports(%{"exports" => exports} = policy, consumer_slug, opts)
      when is_list(exports) and is_binary(consumer_slug) do
    matching = Enum.filter(exports, &(&1["to"] == consumer_slug))

    if matching == [] do
      %{}
    else
      ctx = build_ctx(policy, opts)

      Enum.reduce(matching, %{}, fn %{"dst" => dsts, "ip" => ips}, acc ->
        endpoints =
          dsts
          |> resolve_selectors(ctx, :local)
          |> Enum.reject(&(&1.platforms? or not is_nil(&1.link_id)))

        caps =
          Enum.flat_map(ips, fn %{"proto" => proto, "port_ranges" => ranges} ->
            Enum.map(ranges, fn [a, b] -> {proto, {a, b}} end)
          end)

        Enum.reduce(endpoints, acc, fn ep, map ->
          forbidden = Map.get(ctx.gateway_only_ports, ep.node_id, MapSet.new())

          safe_caps =
            Enum.flat_map(caps, fn {proto, range} ->
              range
              |> List.wrap()
              |> subtract_ports(forbidden)
              |> Enum.map(&{proto, &1})
            end)

          if safe_caps == [] do
            map
          else
            Map.update(
              map,
              ep.node_id,
              %{source_label: ep.dns_label, caps: safe_caps},
              fn existing -> %{existing | caps: existing.caps ++ safe_caps} end
            )
          end
        end)
      end)
    end
  end

  def compile_exports(_policy, _consumer_slug, _opts), do: %{}

  @doc """
  Sorts and coalesces overlapping or adjacent `{first, last}` port ranges.
  """
  @spec merge_port_ranges([port_range()]) :: [port_range()]
  def merge_port_ranges(ranges) do
    ranges
    |> Enum.sort()
    |> Enum.reduce([], fn
      {first, last}, [] ->
        [{first, last}]

      {first, last}, [{prev_first, prev_last} | rest] when first <= prev_last + 1 ->
        [{prev_first, max(prev_last, last)} | rest]

      {first, last}, acc ->
        [{first, last} | acc]
    end)
    |> Enum.reverse()
  end

  @doc """
  Subtracts a set of forbidden single ports from a list of `{first, last}`
  port ranges, splitting ranges cleanly around each forbidden port.
  """
  @spec subtract_ports([port_range()], MapSet.t(non_neg_integer())) :: [port_range()]
  def subtract_ports(ranges, forbidden) do
    if MapSet.size(forbidden) == 0 do
      ranges
    else
      forbidden_list = forbidden |> MapSet.to_list() |> Enum.sort()

      Enum.reduce(forbidden_list, ranges, fn port, acc ->
        Enum.flat_map(acc, &split_around(&1, port))
      end)
    end
  end

  @doc """
  The port a service keeps a policy's rules off, and whose rules: `nil` where
  it keeps none.

  `{node_id, port, :others}` is a port taken out of every rule whose source is
  not the gateway, and `{node_id, port, :everybody}` one taken out of the
  gateway's rule too. It is what `compile/2` and `compile_exports/3` do with
  the service, said of one service, for a writer that has to know whether an
  event moved it: `Sixnet.Overlay.Services` renders the organization's other
  nodes when this answer changes, since each of them holds its own copy of the
  rule.
  """
  @spec shut_port(map() | nil) ::
          nil | {Ecto.UUID.t(), non_neg_integer(), :others | :everybody}
  def shut_port(nil), do: nil

  def shut_port(%{node_id: node_id, port: port} = service) do
    cond do
      closed_to_the_gateway?(service) -> {node_id, port, :everybody}
      closed_to_policy?(service) -> {node_id, port, :others}
      true -> nil
    end
  end

  @doc """
  Whether the policy names the port: whether any `port_ranges` in the
  document, wherever it is, has a range that holds it.

  A port no rule names is in no edge `compile/2` gives and under no ceiling
  `compile_exports/3` gives, whoever the rule's ends are. So a service that
  shuts such a port moves no node's World, and nothing but its host is owed a
  render for it. A port a rule does name may be in the World of any node the
  rule joins, and which those are is what a compile answers. The parser
  writes `port_ranges` in three places, a destination of an `acls` rule and
  an `ip` entry of a `grants` or an `exports` rule, and those are the three
  the compiler reads.

  `Sixnet.Overlay.Renders` asks the same of the stored policy in SQL
  (`Sixnet.Overlay.Renders.named_ports/1`: every port the document names, as
  one set of ranges), and the two are one question: what queues a network's
  renders when a service is declared, and what the reconciler says was owed,
  must name the same ports. So this answers what that set answers of every
  document the parser writes, whose ports are whole numbers, and of others
  too: a test asks both of documents made at random, many of which the parser
  would never write. The two part only on a number with more digits than a
  float keeps, which is rounded here and is exact there. What the set holds,
  said here:

    * every value under a key `port_ranges` is read, at any depth, in a map
      or in a list of maps;
    * such a value that is a list is read one member at a time, and any
      other value as it is;
    * a member that is a list holds the port when its first is a number no
      greater than the port and its second a number no less; a first or a
      second that is itself a list stands for any of its own members;
    * a member that is no list has a first, itself, and no second, so it
      holds no port. Nor does a list of one.

  It is asked inside the transaction that declares a service, so it is total:
  it answers for any term at all and raises for none.
  """
  @spec names_port?(term(), term()) :: boolean()
  def names_port?(policy, port) when is_integer(port),
    do: policy |> port_ranges() |> Enum.any?(&holds?(&1, port))

  def names_port?(_policy, _port), do: false

  # Every value under a key `port_ranges`, at any depth.
  defp port_ranges(map) when is_map(map) and not is_struct(map) do
    Enum.flat_map(map, fn
      {"port_ranges", value} -> [value | port_ranges(value)]
      {_key, value} -> port_ranges(value)
    end)
  end

  defp port_ranges(list) when is_list(list), do: Enum.flat_map(list, &port_ranges/1)
  defp port_ranges(_scalar), do: []

  # Whether one `port_ranges` holds the port.
  defp holds?(ranges, port) when is_list(ranges), do: Enum.any?(ranges, &range_holds?(&1, port))
  defp holds?(_no_list, _port), do: false

  defp range_holds?([first, last | _rest], port),
    do: any_of?(first, &(&1 <= port)) and any_of?(last, &(&1 >= port))

  defp range_holds?(_no_second, _port), do: false

  # A number, or any number among the members of a list.
  defp any_of?(list, holds) when is_list(list),
    do: Enum.any?(list, &(is_number(&1) and holds.(&1)))

  defp any_of?(value, holds), do: is_number(value) and holds.(value)

  # Whether a rule is kept off this service's port.
  #
  # A service that is not for others: the gateway's own two kinds, `vmrunner`
  # and `site_runtime`; a service of a kind with no row that says it is the
  # gateway's alone; and one of such a kind that carries no answer this
  # release knows. Declared or approved, the answer is the same: what is the
  # gateway's alone does not wait for somebody to approve it, and a runner's
  # door that its heartbeat has declared is not a port like any other in the
  # meantime.
  #
  # A declared service that is for others closes nothing either way: its port
  # is a port, and a policy opens it as it opens any.
  #
  # Removed, there is no service, and the port is a port again for every kind.
  defp closed_to_policy?(%{status: :removed}), do: false
  defp closed_to_policy?(service), do: not Kinds.for_others?(service)

  # Whether a rule is kept off this service's port when its source is the
  # gateway too.
  #
  # A rule that names the gateway as its source is given every port it asks
  # for: that is how the gateway reaches what is the gateway's alone, and the
  # ports `closed_to_policy?/1` keeps from everybody else are not kept from
  # it. A service nobody reaches is the exception (`Kinds.reach/1` is
  # `:closed`: of a kind with no row, carrying no `reach` this release knows).
  # It is kept from the gateway too, in every state but removed. One that says
  # who reaches it is as the kind in the table with the same answer is: the
  # gateway's rule is given its port.
  defp closed_to_the_gateway?(%{status: :removed}), do: false
  defp closed_to_the_gateway?(service), do: Kinds.reach(service) == :closed

  defp split_around({first, last}, port) when port < first or port > last, do: [{first, last}]
  defp split_around({port, port}, port), do: []
  defp split_around({port, last}, port), do: [{port + 1, last}]
  defp split_around({first, port}, port), do: [{first, port - 1}]
  defp split_around({first, last}, port), do: [{first, port - 1}, {port + 1, last}]

  # ── Context builder ───────────────────────────────────────────────────────

  defp build_ctx(policy, opts) do
    grants = Enum.filter(opts.grants, &(&1.status == :active))
    claims = Map.get(opts, :claims, %{})
    services = Map.get(opts, :services, [])
    links_by_id = Map.get(opts, :links_by_id, %{})
    link_ceilings = Map.get(opts, :link_ceilings, %{})

    as_named? = Map.get(opts, :gateway_as_named, false)

    # The gateway a rule is given the gateway's ports as: its listener is
    # approved.
    gateway_node_ids =
      services
      |> Enum.filter(&(&1.kind == :gateway and &1.status == :approved))
      |> MapSet.new(& &1.node_id)

    # The gateway no rule opens anything at, and that `*` leaves out: from the
    # moment its listener is declared. A listener that is declared and not
    # approved is a placement that stopped half way, and the node it is on is
    # the platform's machine all the same.
    standing_gateway_node_ids =
      if as_named? do
        gateway_node_ids
      else
        services
        |> Enum.filter(&(&1.kind == :gateway and &1.status != :removed))
        |> MapSet.new(& &1.node_id)
      end

    # The platform's machines with a place here: the gateway, and any other.
    # `:gateway_as_named` knows of none but the gateway.
    platform_machines =
      if as_named?, do: MapSet.new(), else: Map.fetch!(opts, :platform_machines)

    gateway_only_ports = ports_by_node(services, &closed_to_policy?/1)
    closed_ports = ports_by_node(services, &closed_to_the_gateway?/1)

    # What a place is read with, beside its own row and its claim.
    facts = %{
      links_by_id: links_by_id,
      gateway_node_ids: gateway_node_ids,
      standing_gateway_node_ids: standing_gateway_node_ids,
      platform_machines: platform_machines
    }

    endpoints = Enum.map(grants, &endpoint(&1, claims, facts))

    %{
      endpoints: endpoints,
      groups: Map.get(policy, "groups", %{}),
      hosts: parse_hosts(Map.get(policy, "hosts", %{})),
      gateway_only_ports: gateway_only_ports,
      closed_ports: closed_ports,
      link_ceilings: link_ceilings,
      gateway_as_named?: as_named?,
      facts: facts,
      step: fn -> :ok end
    }
  end

  # A place as the rules read it.
  defp endpoint(%NodeGrant{} = grant, claims, facts) do
    %Postgrex.INET{address: addr_tuple} =
      Prefix.address(grant.organization.overlay_prefix, grant.host_index)

    addr_str = addr_tuple |> :inet.ntoa() |> to_string()
    claim = Map.get(claims, grant.node_id, %{})
    link_info = grant.link_id && Map.get(facts.links_by_id, grant.link_id)
    provider_slug = link_info && link_info.provider_slug

    source_label = provider_slug && NodeGrant.source_label(grant, provider_slug)

    %{
      node_id: grant.node_id,
      dns_label: grant.dns_label,
      # Every prefix a policy names is asked of every device, so the address
      # is read as a number here, once.
      address: Validator.address_number(addr_tuple),
      cidr: "#{addr_str}/128",
      user_id: if(is_nil(grant.link_id), do: Map.get(claim, :user_id), else: nil),
      handle: if(is_nil(grant.link_id), do: normalize_handle(Map.get(claim, :handle)), else: nil),
      # `tag:` passes over a link's place in any case; its tags are asked for
      # as everywhere else.
      tags: MapSet.new(NodeGrant.tags(grant)),
      link_id: grant.link_id,
      link_provider_slug: provider_slug,
      link_source_label: source_label,
      gateway?: MapSet.member?(facts.standing_gateway_node_ids, grant.node_id),
      platforms?:
        MapSet.member?(facts.standing_gateway_node_ids, grant.node_id) or
          MapSet.member?(facts.platform_machines, grant.node_id),
      gateway_source?: MapSet.member?(facts.gateway_node_ids, grant.node_id)
    }
  end

  # The ports of the services `closed?` says yes to, by the node they are on.
  defp ports_by_node(services, closed?) do
    services
    |> Enum.filter(closed?)
    |> Enum.group_by(& &1.node_id, & &1.port)
    |> Map.new(fn {node_id, ports} -> {node_id, MapSet.new(ports)} end)
  end

  # ── Rule compilation ──────────────────────────────────────────────────────

  defp compile_acl_rule(
         {%{"action" => "accept", "proto" => proto, "src" => srcs, "dst" => dsts}, at},
         ctx
       ) do
    src_endpoints = rule_sources(srcs, ctx)

    dsts
    |> Enum.with_index()
    |> Enum.flat_map(fn {%{"target" => target, "port_ranges" => raw_ranges}, nth} ->
      caps = Enum.map(raw_ranges, fn [a, b] -> {proto, {a, b}} end)
      compile_target(src_endpoints, srcs, target, caps, Map.put(ctx, :entry, {:acls, at, nth}))
    end)
  end

  defp compile_acl_rule(_other, _ctx), do: []

  defp compile_grant_rule({%{"src" => srcs, "dst" => dsts, "ip" => ips}, at}, ctx) do
    src_endpoints = rule_sources(srcs, ctx)

    caps =
      Enum.flat_map(ips, fn %{"proto" => proto, "port_ranges" => raw_ranges} ->
        Enum.map(raw_ranges, fn [a, b] -> {proto, {a, b}} end)
      end)

    dsts
    |> Enum.with_index()
    |> Enum.flat_map(fn {target, nth} ->
      compile_target(src_endpoints, srcs, target, caps, Map.put(ctx, :entry, {:grants, at, nth}))
    end)
  end

  defp compile_grant_rule(_other, _ctx), do: []

  defp compile_target(src_endpoints, srcs, "autogroup:self", caps, ctx) do
    compile_self_dst(src_endpoints, srcs, caps, ctx)
  end

  defp compile_target(src_endpoints, _srcs, target, caps, ctx) do
    emit_pairs(src_endpoints, destinations(target, ctx), caps, ctx)
  end

  defp compile_self_dst(src_endpoints, srcs, caps, ctx) do
    src_endpoints |> self_pairs(srcs, ctx) |> own_edges(caps, ctx)
  end

  defp own_edges(pairs, caps, ctx) do
    for {src, dst} <- pairs, {proto, range} <- effective_caps(src, dst, caps, ctx) do
      {src.cidr, dst.cidr, proto, range}
    end
  end

  # Each source of a rule to `autogroup:self` with each other device of its
  # person. With `:touching`, the pairs with an end in the set and no other:
  # a source in it with each other device of its person, then every other
  # source with its person's devices that are in it, so each is built once.
  defp self_pairs(src_endpoints, srcs, ctx) do
    sources = self_sources(src_endpoints, srcs, ctx)
    by_user = Enum.group_by(own_devices(ctx), & &1.user_id)

    case ctx do
      %{touching: %MapSet{} = touching, held_by_user: held_by_user} ->
        {held, others} = Enum.split_with(sources, &MapSet.member?(touching, &1.cidr))
        own_pairs(held, by_user) ++ own_pairs(others, held_by_user)

      _every_edge ->
        own_pairs(sources, by_user)
    end
  end

  # The sources of a rule that `autogroup:self` pairs with their person's other
  # devices: every person's, where `src` says `autogroup:self` too.
  defp self_sources(src_endpoints, srcs, ctx) do
    if Enum.member?(srcs, "autogroup:self") do
      ctx.endpoints
      |> Enum.filter(&(is_nil(&1.link_id) and not is_nil(&1.user_id) and not &1.platforms?))
      |> asked_from(ctx)
    else
      Enum.filter(src_endpoints, &(is_nil(&1.link_id) and not is_nil(&1.user_id)))
    end
  end

  defp own_pairs(sources, by_user) do
    for src <- sources,
        dst <- Map.get(by_user, src.user_id, []),
        src.node_id != dst.node_id,
        do: {src, dst}
  end

  # The devices `autogroup:self` pairs a source with as its destination: every
  # device a person has a claim on. The gateway is not one of them, whoever
  # has a claim on its node: this target does not go through
  # `destinations/2`, and is kept to the same rule here.
  defp own_devices(%{gateway_as_named?: as_named?} = ctx) do
    Enum.filter(
      ctx.endpoints,
      &(is_nil(&1.link_id) and not is_nil(&1.user_id) and (as_named? or not &1.platforms?))
    )
  end

  # Nothing at one end is no pair, narrowed or not.
  defp emit_pairs([], _dst_endpoints, _caps, _ctx), do: []
  defp emit_pairs(_src_endpoints, [], _caps, _ctx), do: []

  # The pairs with an end in the set, and no other: those from a source in it
  # to every destination, then those from every other source to a destination
  # in it. A pair with both ends in the set is of the first kind only, so each
  # is built once.
  defp emit_pairs(src_endpoints, dst_endpoints, caps, %{touching: %MapSet{} = touching} = ctx) do
    {held, others} = Enum.split_with(src_endpoints, &MapSet.member?(touching, &1.cidr))
    held_dsts = Enum.filter(dst_endpoints, &MapSet.member?(touching, &1.cidr))
    every_edge = Map.delete(ctx, :touching)

    emit_pairs(held, dst_endpoints, caps, every_edge) ++
      emit_pairs(others, held_dsts, caps, every_edge)
  end

  defp emit_pairs(src_endpoints, dst_endpoints, caps, ctx) do
    for src <- src_endpoints,
        dst <- dst_endpoints,
        src.node_id != dst.node_id,
        {proto, range} <- effective_caps(src, dst, caps, ctx) do
      {src.cidr, dst.cidr, proto, range}
    end
  end

  # What is opened at a link guest is no edge until it has met what the guest's
  # provider exports (`within_ceilings/2`), however the entry came to name the
  # guest: the entry's caps are given as one, under the entry's name, which is
  # where it is in the policy. A pair is then built once for an entry, whatever
  # the number of its caps, and pairs that the same entries open are told by
  # the names. For local destinations, strip gateway-only ports for non-gateway
  # sources, and from the gateway the ports of services nobody reaches.
  defp effective_caps(_src, %{link_id: link_id}, caps, ctx) when not is_nil(link_id),
    do: [{:entry, {ctx.entry, caps}}]

  defp effective_caps(%{gateway_source?: true}, %{node_id: dst_node_id}, caps, ctx),
    do: without_ports(caps, Map.get(ctx.closed_ports, dst_node_id, MapSet.new()))

  defp effective_caps(_src, %{node_id: dst_node_id}, caps, ctx),
    do: without_ports(caps, Map.get(ctx.gateway_only_ports, dst_node_id, MapSet.new()))

  defp without_ports(caps, forbidden) do
    if MapSet.size(forbidden) == 0 do
      caps
    else
      Enum.flat_map(caps, fn {proto, range} ->
        [range] |> subtract_ports(forbidden) |> Enum.map(&{proto, &1})
      end)
    end
  end

  # ── Ceilings ──────────────────────────────────────────────────────────────

  # What a provider's ceiling is found by, or `nil` for a device of the
  # organization's own.
  defp guest(%{link_id: nil}), do: nil
  defp guest(%{link_id: link_id, node_id: node_id}), do: {link_id, node_id}

  # The edges, with what the entries open at link guests held to what the
  # guests' providers export. What a pair is opened by all its entries is one
  # set of ranges a protocol, as what is exported is, before the two meet. The
  # first is found once for all pairs the same entries open, and the second
  # once for a guest.
  defp within_ceilings(edges, ctx) do
    case Enum.split_with(edges, &match?({_src, _dst, :entry, _caps}, &1)) do
      {[], edges} -> edges
      {to_guests, edges} -> edges ++ let_in(to_guests, ctx)
    end
  end

  defp let_in(to_guests, ctx) do
    asked = MapSet.new(to_guests, &elem(&1, 1))

    exported =
      for %{cidr: cidr} = endpoint <- ctx.endpoints, cidr in asked, into: %{} do
        {cidr, ctx.link_ceilings |> Map.get(guest(endpoint), []) |> ranges_by_proto()}
      end

    pairs = Enum.group_by(to_guests, &{elem(&1, 0), elem(&1, 1)}, &elem(&1, 3))
    alike = Enum.group_by(pairs, fn {_pair, entries} -> Enum.map(entries, &elem(&1, 0)) end)

    for {_names, [{_pair, entries} | _] = pairs} <- alike,
        opened = entries |> Enum.flat_map(&elem(&1, 1)) |> ranges_by_proto(),
        {dst, pairs} <- Enum.group_by(pairs, fn {{_src, dst}, _entries} -> dst end),
        {proto, ranges} <- meet(opened, exported[dst]),
        {{src, _dst}, _entries} <- pairs,
        range <- ranges,
        do: {src, dst, proto, range}
  end

  defp by_proto(caps),
    do: Enum.group_by(caps, fn {proto, _range} -> proto end, fn {_proto, range} -> range end)

  defp ranges_by_proto(caps),
    do:
      caps |> by_proto() |> Map.new(fn {proto, ranges} -> {proto, merge_port_ranges(ranges)} end)

  # What is in both, each by protocol. One protocol may be met by two of the
  # other's, so it is merged again.
  defp meet(opened, ceiling) do
    met =
      for {proto, ranges} <- opened,
          theirs <- met_by(proto),
          range <- overlaps(ranges, Map.get(ceiling, theirs, [])) do
        {proto || theirs, range}
      end

    ranges_by_proto(met)
  end

  # The protocols of what is exported that a protocol opened meets: itself, and
  # none given for TCP, UDP and ICMPv6, whichever of the two gives none.
  defp met_by(nil), do: [nil | @default_protos]
  defp met_by(proto) when proto in @default_protos, do: [proto, nil]
  defp met_by(proto), do: [proto]

  # The ranges in both of two lists, each in order and with none that touch.
  defp overlaps([{a1, a2} | a], [{b1, b2} | b]) do
    rest = if a2 < b2, do: overlaps(a, [{b1, b2} | b]), else: overlaps([{a1, a2} | a], b)
    first = max(a1, b1)
    last = min(a2, b2)
    if first <= last, do: [{first, last} | rest], else: rest
  end

  defp overlaps(_one, _other), do: []

  # How many ranges an entry's caps come to at a destination: as many as they
  # are, or at a link guest each of them once for every range its provider
  # exports that it has a port in common with.
  defp how_many(caps, destination, ceilings) do
    case guest(destination) do
      nil ->
        length(caps)

      guest ->
        ends = Map.get(ceilings, guest, %{})

        Enum.sum(
          for {proto, range} <- caps,
              {firsts, lasts} <- met_by(proto) |> Enum.map(&ends[&1]) |> Enum.reject(&is_nil/1),
              do: overlapping(range, firsts, lasts)
        )
    end
  end

  # The first ports of a ceiling's ranges, and the last ones, each in order.
  defp ends_by_proto(caps) do
    caps
    |> by_proto()
    |> Map.new(fn {proto, ranges} -> {proto, {ends(ranges, 0), ends(ranges, 1)}} end)
  end

  defp ends(ranges, at), do: ranges |> Enum.map(&elem(&1, at)) |> Enum.sort() |> List.to_tuple()

  # Every range overlaps another but one that starts past its end, or ends
  # before its start.
  defp overlapping({first, last}, firsts, lasts),
    do: below(firsts, last + 1) - below(lasts, first)

  # How many of a tuple's numbers, which are in order, are less than one.
  defp below(numbers, than), do: below(numbers, than, 0, tuple_size(numbers))
  defp below(_numbers, _than, at, at), do: at

  defp below(numbers, than, from, to) do
    middle = div(from + to, 2)

    if elem(numbers, middle) < than,
      do: below(numbers, than, middle + 1, to),
      else: below(numbers, than, from, middle)
  end

  # ── Selector resolution ───────────────────────────────────────────────────

  # What a rule's destination opens: every node the target names, except the
  # gateway. `*` and `autogroup:member` leave it out themselves; an address,
  # a range, an alias, a label, a handle or a tag would name it, and is given
  # the others it names and nothing at the gateway. `autogroup:self` does not
  # come this way: see `own_devices/1`.
  defp destinations(target, %{gateway_as_named?: true} = ctx),
    do: look_up(target, ctx, :dst)

  defp destinations(target, ctx),
    do: target |> look_up(ctx, :dst) |> Enum.reject(& &1.platforms?)

  # One selector, asked of every device: what a caller that may stop stops
  # between.
  defp look_up(selector, ctx, mode) do
    ctx.step.()
    resolve_selector(selector, ctx, mode)
  end

  # Every node the selectors name, once, in the order they name them. A
  # selector that is written again names nobody new. What each names is added
  # to those before it as it is found, so what is held is never more than the
  # devices there are, however many selectors name them all.
  defp resolve_selectors(selectors, ctx, mode) do
    {named, _seen} =
      selectors
      |> Enum.uniq()
      |> Enum.reduce({[], MapSet.new()}, fn selector, named ->
        selector |> look_up(ctx, mode) |> Enum.reduce(named, &name/2)
      end)

    Enum.reverse(named)
  end

  defp name(endpoint, {named, seen}) do
    if MapSet.member?(seen, endpoint.node_id),
      do: {named, seen},
      else: {[endpoint | named], MapSet.put(seen, endpoint.node_id)}
  end

  defp resolve_selector("*", ctx, _mode) do
    Enum.filter(ctx.endpoints, &(is_nil(&1.link_id) and not &1.platforms?))
  end

  defp resolve_selector("autogroup:member", ctx, _mode) do
    Enum.filter(
      ctx.endpoints,
      &(is_nil(&1.link_id) and not is_nil(&1.user_id) and not &1.platforms?)
    )
  end

  defp resolve_selector("autogroup:self", ctx, _mode) do
    Enum.filter(
      ctx.endpoints,
      &(is_nil(&1.link_id) and not is_nil(&1.user_id) and not &1.platforms?)
    )
  end

  # A stored policy's groups are read by the rule a new one's are checked by:
  # a member that a group cannot hold, another group among them, names nobody.
  defp resolve_selector("group:" <> _ = group_name, ctx, mode) do
    members =
      for member <- Map.get(ctx.groups, group_name, []),
          {:ok, member} <- [Validator.group_member(member)],
          do: member

    resolve_selectors(members, ctx, mode)
  end

  defp resolve_selector("tag:" <> _ = tag, ctx, _mode) do
    Enum.filter(ctx.endpoints, &(is_nil(&1.link_id) and MapSet.member?(&1.tags, tag)))
  end

  defp resolve_selector("link:" <> _ = selector, ctx, :dst) do
    case Validator.parse_link_selector(selector) do
      {:ok, provider_slug, "*"} ->
        Enum.filter(ctx.endpoints, &(&1.link_provider_slug == provider_slug))

      {:ok, provider_slug, label} ->
        Enum.filter(
          ctx.endpoints,
          &(&1.link_provider_slug == provider_slug and &1.link_source_label == label)
        )

      :error ->
        []
    end
  end

  defp resolve_selector("link:" <> _, _ctx, _mode), do: []

  defp resolve_selector("user:" <> uuid, ctx, _mode) do
    Enum.filter(ctx.endpoints, &(is_nil(&1.link_id) and &1.user_id == uuid))
  end

  defp resolve_selector(selector, ctx, _mode) do
    local = Enum.filter(ctx.endpoints, &is_nil(&1.link_id))

    cond do
      Map.has_key?(ctx.hosts, selector) ->
        inside(local, Map.fetch!(ctx.hosts, selector))

      String.contains?(selector, ":") ->
        case Validator.parse_ipv6_cidr(selector) do
          {:ok, net_addr, mask} ->
            inside(local, Validator.cidr_range(net_addr, mask))

          {:error, _} ->
            []
        end

      true ->
        lower = String.downcase(selector)
        by_handle = Enum.filter(local, &(&1.handle == lower))

        if by_handle != [] do
          by_handle
        else
          Enum.filter(local, &(&1.dns_label == lower))
        end
    end
  end

  defp inside(endpoints, {first, last}),
    do: Enum.filter(endpoints, &(&1.address >= first and &1.address <= last))

  # Each `hosts` alias as the range of addresses it names.
  defp parse_hosts(hosts) do
    Enum.reduce(hosts, %{}, fn {name, cidr}, acc ->
      case Validator.parse_ipv6_cidr(cidr) do
        {:ok, addr, mask} -> Map.put(acc, name, Validator.cidr_range(addr, mask))
        {:error, _} -> acc
      end
    end)
  end

  defp normalize_handle(nil), do: nil
  defp normalize_handle(h) when is_binary(h), do: h |> String.trim() |> String.downcase()
end
