defmodule Sixnet.Overlay.Refusals do
  @moduledoc """
  Refused 6net connections: recorded from the nodes that saw them, read back
  as edges for the people concerned, and muted per person.

  **Recording** takes a batch from one authenticated node. Each edge's two
  addresses are read as numbers — `:inet.parse_ipv6strict_address/1`, then
  `Sixnet.Overlay.Prefix.locate/1`, then the active grant at that host
  index — so every spelling of one address is one machine. An edge is kept
  only when both ends are active grants in **one** organization, neither is
  a device whose claim has lapsed, and the reporting node is the end its
  `side` names: the destination whose filter dropped the SYN, or the source
  that had no path. Anything else is dropped and logged at debug, which is
  how a node cannot write into a tenant it is not in, nor speak for two
  other machines. The reason is
  `Sixnet.Overlay.Inspection.check/4`'s, from the same filters the nodes
  enforce; an edge `check/4` allows now is `:stale_filter` — the node's
  filter had not caught up.

  **Reading** (`edges/1`) groups rows by (source, destination, protocol,
  port) for a viewer: every row for a manager of the organization, and for
  anybody else those of a device they hold, since they have held it
  (`rows/1`). Their mutes are left out, and an edge is listed only while both
  machines still hold active grants and no live path opens it now. An allowed edge
  leaves the list; a revoked path brings it back, for as long as its rows are
  retained.

  This module checks nothing about who asks. `Sixnet.Overlay`'s doors do,
  and hand it a viewer.
  """

  import Ecto.Query

  alias Sixnet.Subjects.Subject
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.FirstClient
  alias Sixnet.Overlay.Inspection
  alias Sixnet.Overlay.Kinds
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaims
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.OwnerReach
  alias Sixnet.Overlay.Prefix
  alias Sixnet.Overlay.ReachGrant
  alias Sixnet.Overlay.ReachRefusal
  alias Sixnet.Overlay.ReachRefusalMute
  alias Sixnet.Overlay.ResourceChanges
  alias Sixnet.Overlay.Services
  alias Sixnet.AfterCommit
  alias Sixnet.Repo

  require Logger

  @max_edges 256

  @type reported :: %{
          side: :destination | :source,
          source_address: String.t(),
          destination_address: String.t(),
          protocol: :tcp,
          port: 1..65_535,
          count: pos_integer(),
          first_seen_at: DateTime.t(),
          last_seen_at: DateTime.t()
        }

  @type viewer :: %{user: Subject.t(), organization: Network.ref(), admin?: boolean()}

  @type edge :: %{
          id: Ecto.UUID.t(),
          key: String.t(),
          source: String.t(),
          source_node_id: Ecto.UUID.t(),
          destination: String.t(),
          destination_node_id: Ecto.UUID.t(),
          protocol: String.t(),
          port: pos_integer(),
          count: pos_integer(),
          first_seen_at: DateTime.t(),
          last_seen_at: DateTime.t(),
          reason: String.t(),
          can_allow: boolean(),
          organization_slug: String.t()
        }

  @doc "The most edges one batch may carry; the connector's buffer holds as many."
  @spec max_edges() :: 256
  def max_edges, do: @max_edges

  @spec record(Node.t(), %{edges: [reported()], overflow: non_neg_integer()}) ::
          {:ok, %{recorded: non_neg_integer(), dropped: non_neg_integer()}}
          | {:error, :too_many_edges | Ecto.Changeset.t()}
  def record(%Node{}, %{edges: edges}) when length(edges) > @max_edges,
    do: {:error, :too_many_edges}

  def record(%Node{} = reporter, %{edges: edges, overflow: overflow}) do
    if overflow > 0 do
      Logger.info(
        "refusals: node #{reporter.id} lost #{overflow} refused attempt(s) past its buffer"
      )
    end

    resolved = Enum.map(edges, &resolve(reporter, &1))

    for {:drop, why, edge} <- resolved do
      Logger.debug(
        "refusals: node #{reporter.id} reported #{edge.source_address} -> " <>
          "#{edge.destination_address}:#{edge.port} (#{edge.side}); dropped: #{why}"
      )
    end

    rows = for {:ok, attrs} <- resolved, do: attrs
    changed = changed_organizations(rows)

    AfterCommit.transact(fn ->
      with {:ok, recorded} <- insert_each(rows) do
        Enum.each(changed, &ResourceChanges.announce(&1, "reach_refusals", nil))
        {:ok, recorded}
      end
    end)
    |> case do
      {:ok, recorded} -> {:ok, %{recorded: recorded, dropped: length(edges) - recorded}}
      {:error, changeset} -> {:error, changeset}
    end
  end

  # The organizations whose refusal list a person would see change: an edge
  # no row holds yet, or a reason other than its latest row's. A connection
  # that keeps retrying only adds a count and a later last-seen time, and
  # changes nothing a person reads.
  defp changed_organizations(rows) do
    latest = latest_reasons(rows)

    rows
    |> Enum.reject(&(Map.get(latest, edge_key(&1)) == &1.reason))
    |> Enum.map(& &1.organization_id)
    |> Enum.uniq()
  end

  defp latest_reasons([]), do: %{}

  defp latest_reasons(rows) do
    from(r in ReachRefusal,
      where: r.organization_id in ^Enum.map(rows, & &1.organization_id),
      where: r.source_node_id in ^Enum.map(rows, & &1.source_node_id),
      where: r.destination_node_id in ^Enum.map(rows, & &1.destination_node_id),
      distinct: [r.organization_id, r.source_node_id, r.destination_node_id, r.protocol, r.port],
      order_by: [desc: r.last_seen_at, desc: r.id],
      select:
        {{r.organization_id, r.source_node_id, r.destination_node_id, r.protocol, r.port},
         r.reason}
    )
    |> Repo.all()
    |> Map.new()
  end

  defp edge_key(row),
    do: {row.organization_id, row.source_node_id, row.destination_node_id, row.protocol, row.port}

  defp insert_each(rows) do
    Enum.reduce_while(rows, {:ok, 0}, fn attrs, {:ok, recorded} ->
      case Repo.insert(ReachRefusal.recorded(attrs)) do
        {:ok, _row} -> {:cont, {:ok, recorded + 1}}
        {:error, changeset} -> {:halt, {:error, changeset}}
      end
    end)
  end

  defp resolve(%Node{} = reporter, edge) do
    with {:ok, source} <- place(edge.source_address),
         {:ok, destination} <- place(edge.destination_address),
         :ok <- one_organization(source, destination),
         :ok <- reporters_end(reporter, edge.side, source, destination),
         {:ok, reason} <- reason(source, destination, edge.port) do
      {:ok,
       %{
         organization_id: source.organization_id,
         reporter_node_id: reporter.id,
         side: edge.side,
         source_node_id: source.node_id,
         destination_node_id: destination.node_id,
         source_address: Prefix.address(source.organization.overlay_prefix, source.host_index),
         destination_address:
           Prefix.address(destination.organization.overlay_prefix, destination.host_index),
         protocol: edge.protocol,
         port: edge.port,
         count: edge.count,
         first_seen_at: edge.first_seen_at,
         last_seen_at: edge.last_seen_at,
         reason: reason
       }}
    else
      {:drop, why} -> {:drop, why, edge}
    end
  end

  # The address as a number (`Prefix.locate/1` parses it), so
  # `fd06:6e7:0:2::5` and its expanded spelling are one machine; then the one
  # active grant holding it.
  defp place(address) do
    with {:ok, prefix, host_index} <- Prefix.locate(address),
         %NodeGrant{} = grant <- active_grant(prefix, host_index) do
      {:ok, grant}
    else
      _unplaced -> {:drop, "#{address} is no active 6net address"}
    end
  end

  defp active_grant(prefix, host_index) do
    Repo.one(
      from(grant in NodeGrant,
        join: organization in assoc(grant, :organization),
        join: node in assoc(grant, :node),
        where: organization.overlay_prefix == ^prefix and grant.host_index == ^host_index,
        where: grant.status == :active and node.status == :active,
        preload: [organization: organization]
      )
    )
  end

  defp one_organization(%NodeGrant{organization_id: org}, %NodeGrant{organization_id: org}),
    do: :ok

  defp one_organization(%NodeGrant{}, %NodeGrant{}),
    do: {:drop, "its ends are in two organizations"}

  defp reporters_end(%Node{id: id}, :destination, _source, %NodeGrant{node_id: id}), do: :ok
  defp reporters_end(%Node{id: id}, :source, %NodeGrant{node_id: id}, _destination), do: :ok

  defp reporters_end(%Node{}, side, _source, _destination),
    do: {:drop, "the reporter is not its #{side}"}

  # Both ends are this organization's, so `check/4` cannot answer :cross_org.
  # `check/4` rebuilds the organization's filters on every call, so a batch
  # pays that per edge; accepted for v1, where a node sends at most 256 edges
  # a minute.
  #
  # A device whose claim has lapsed is out of its tenant's networks with its
  # grant left `active` (`Sixnet.Overlay.ClaimExpiry`), so `place/1` finds it
  # and `check/4` answers `:claim_expired`. That is no path a person can
  # allow, and `edges/1` lists only edges between machines in the network, so
  # the edge is dropped as one to a machine with no grant is.
  defp reason(%NodeGrant{} = source, %NodeGrant{} = destination, port) do
    source.organization
    |> Inspection.check(source.node_id, destination.node_id, port)
    |> explained()
  end

  # What the check's answer makes of an edge: the reason it is recorded with,
  # or why it is dropped. A reason this does not know is one somebody has
  # added to the check since, and an edge with it is dropped too, so that the
  # rest of the node's batch is recorded. That is logged as a warning and not
  # at debug with the other drops: it says this list is out of date.
  #
  # Public for its test, which no input to `record/2` can reach it by.
  @doc false
  @spec explained({:allowed, map()} | {:denied, map()}) :: {:ok, atom()} | {:drop, String.t()}
  def explained({:allowed, _detail}), do: {:ok, :stale_filter}

  def explained({:denied, %{reason: reason}})
      when reason in [:no_grant, :port_not_declared, :grant_expired],
      do: {:ok, reason}

  def explained({:denied, %{reason: :claim_expired}}),
    do: {:drop, "an end's claim has lapsed, and it is out of the network"}

  def explained({:denied, %{reason: reason}}) do
    Logger.warning(
      "refusals: the check refused an edge for #{inspect(reason)}, a reason this does not " <>
        "know; the edge is dropped"
    )

    {:drop, "the check's reason #{inspect(reason)} is not one this knows"}
  end

  @doc """
  The viewer's refused edges in their organization, newest first: grouped by
  (source, destination, protocol, port), the attempts summed over what is
  retained, the reason and the id the latest row's. Only edges whose two
  machines still hold active grants, that no live path opens now
  (`open_paths/1`) and that the viewer has not muted, of the rows that are
  the viewer's to see (`rows/1`).
  """
  @spec edges(viewer()) :: [edge()]
  def edges(%{organization: %{id: org_id}} = viewer) do
    muted = muted_keys(viewer)
    open = open_paths(org_id)
    doors = never_allowed(org_id)

    viewer
    |> grouped(nil)
    |> Enum.reject(&MapSet.member?(muted, &1.key))
    |> Enum.reject(&Map.has_key?(open, open_key(&1)))
    # Newest first; ties on `last_seen_at` by id (UUIDv7), the newer row first.
    |> Enum.sort_by(& &1.id, :desc)
    |> Enum.sort_by(& &1.last_seen_at, {:desc, DateTime})
    |> Enum.map(&view(&1, viewer, doors))
  end

  @doc """
  Whether the viewer may allow an edge: a manager of the organization, or the
  owner of its destination machine. The one statement of that rule; the
  `Sixnet.Overlay` door that allows asks it too.
  """
  @spec may_allow?(viewer(), %{destination_owner_id: Ecto.UUID.t() | nil}) :: boolean()
  def may_allow?(%{admin?: true}, _edge), do: true
  def may_allow?(%{user: %Subject{kind: "user", id: id}}, %{destination_owner_id: id}), do: true
  def may_allow?(_viewer, _edge), do: false

  # What leaves this module: the owners stay inside; `can_allow` is added, and
  # the organization's slug, so a reader holding several organizations knows
  # whose allow page the edge is on. An edge into a withdrawn Desk door's port
  # is allowed by nobody: the door returns when its Desk restarts (T-241). Nor
  # is one into a port that holds a service nobody reaches, nor one either of
  # whose machines is there by a link (`allowable?/1`, `allowable_from?/1`):
  # the Allow page offers no kind for it, and this says the same.
  defp view(edge, viewer, doors) do
    door? = MapSet.member?(doors, {edge.destination_node_id, edge.port})

    edge
    |> Map.drop([:destination_owner_id, :by_a_link?])
    |> Map.put(:can_allow, not door? and not edge.by_a_link? and may_allow?(viewer, edge))
    |> Map.put(:organization_slug, viewer.organization.slug)
  end

  # Every port in an organization that no Allow opens, by node and port: a
  # withdrawn Desk door's (`Sixnet.Overlay.FirstClient.where_door/0`), and
  # one that holds a live service nobody reaches
  # (`Sixnet.Overlay.Kinds.where_closed/0`): of a kind with no row, carrying
  # no `reach` somebody is in.
  defp never_allowed(org_id) do
    closed = Kinds.where_closed()
    door = FirstClient.where_door()

    from(service in NodeService,
      where: service.organization_id == ^org_id,
      where:
        ^dynamic(
          [service],
          (service.status == :removed and ^door) or
            (service.status != :removed and ^closed)
        ),
      select: {service.node_id, service.port}
    )
    |> Repo.all()
    |> MapSet.new()
  end

  defp fetch(viewer, refusal_id) do
    with {:ok, id} <- Ecto.UUID.cast(refusal_id),
         %ReachRefusal{} = refusal <- viewer |> rows() |> where(id: ^id) |> Repo.one() do
      {:ok, refusal}
    else
      _unknown -> {:error, :not_found}
    end
  end

  defp ends_of(%ReachRefusal{organization_id: org_id} = refusal) do
    grants = active_grants(org_id)

    case {grants[refusal.source_node_id], grants[refusal.destination_node_id]} do
      {%NodeGrant{} = source, %NodeGrant{} = destination} ->
        {:ok, %{refusal: refusal, source: source, destination: destination}}

      _gone ->
        {:error, :machine_gone}
    end
  end

  @doc """
  Whether an Allow may open anything on this destination grant: a person's
  machine, or a machine the grant's organization owns. A machine another
  organization owns is never one — the platform's gateway holds a grant in
  every customer organization, and no tenant writes policy onto it — nor is a
  case runtime.

  Nor is a device that is there by a link, whoever owns it. It is the
  provider's, and what reaches it is the consumer's policy cut down to the
  provider's export (docs/policy.md, "Links between organisations"): a service
  put on it here, and the paths to that service, would go round the export.
  """
  @spec allowable?(NodeGrant.t()) :: boolean()
  def allowable?(%NodeGrant{link_id: link_id}) when not is_nil(link_id), do: false

  def allowable?(%NodeGrant{node: %Node{user_id: user_id}}) when not is_nil(user_id), do: true

  def allowable?(%NodeGrant{node: %Node{machine_id: machine_id}, organization_id: org_id})
      when not is_nil(machine_id) do
    Repo.exists?(
      from(machine in Subject,
        where: machine.id == ^machine_id and machine.organization_id == ^org_id
      )
    )
  end

  def allowable?(%NodeGrant{}), do: false

  @doc """
  Whether an Allow may open anything from this source grant: not where the
  machine is there by a link. A device that is in an organisation by a link is
  given no path there (docs/policy.md, "Links between organisations": the link
  goes one way), so an Allow of a connection it was refused opens nothing,
  whatever it would land on.
  """
  @spec allowable_from?(NodeGrant.t()) :: boolean()
  def allowable_from?(%NodeGrant{link_id: link_id}), do: is_nil(link_id)

  @doc """
  The kinds an Allow may declare on this destination grant: a person's
  machine takes what a person may declare there; the organization's own
  server takes `api` (ssh on servers is 6j); anything not `allowable?/1`
  takes nothing from here.
  """
  @spec allowable_kinds(NodeGrant.t()) :: [atom()]
  def allowable_kinds(%NodeGrant{node: %Node{} = node} = destination) do
    cond do
      not allowable?(destination) -> []
      node.user_id -> OwnerReach.kinds()
      true -> [:api]
    end
  end

  @doc """
  What the Allow page shows the viewer for one refusal's edge: the edge, its
  two machines, the live service on the port if there is one, the kinds an
  Allow may declare there and the one proposed (`ssh` for 22, else `api`),
  whether one person owns both ends, the destination's owner, and `open`:
  `%{until: expiry | nil}` when a live path opens the edge now, else `nil`.

  `withdrawn` is the service the port's row still holds when it was
  withdrawn and nothing live is there: only its own kind may come back to the
  port (T-241), so it is the one kind offered. A withdrawn Desk door is
  offered nothing, and its edge's `can_allow` is false, here and in
  `edges/1`: it returns when its Desk restarts, and no Allow brings it back
  sooner. So is a port whose live service nobody reaches
  (`reached_by_nobody?/1`: of a kind this release has no row for, carrying no
  `reach` somebody is in): no Allow opens it, and a path that stands to it is
  not `open`. So is an edge either of whose machines is there by a link.
  Read through `visible_edge/2`, so a viewer who may not see the edge is
  `:not_found` whatever became of its machines.
  """
  @spec page(viewer(), String.t()) ::
          {:ok,
           %{
             edge: edge(),
             source: NodeGrant.t(),
             destination: NodeGrant.t(),
             service: NodeService.t() | nil,
             withdrawn: NodeService.t() | nil,
             kinds: [atom()],
             proposed_kind: atom() | nil,
             same_owner?: boolean(),
             owner: Subject.t() | nil,
             open: %{until: DateTime.t() | nil} | nil
           }}
          | {:error, :not_found | :machine_gone}
  def page(viewer, refusal_id) do
    with {:ok, edge, %{refusal: refusal, source: source, destination: destination}} <-
           visible_edge(viewer, refusal_id) do
      withdrawn = withdrawn_service(destination, refusal.port)
      service = live_service(destination, refusal.port)

      kinds =
        if reached_by_nobody?(service) or not allowable_from?(source),
          do: [],
          else: kinds_for(destination, withdrawn)

      {:ok,
       %{
         edge: edge,
         source: source,
         destination: destination,
         service: service,
         withdrawn: withdrawn,
         kinds: kinds,
         proposed_kind: proposed(refusal.port, kinds),
         same_owner?: same_owner?(source.node, destination.node),
         owner: destination.node.user_id && Repo.get(Subject, destination.node.user_id),
         open: open_paths(refusal.organization_id)[open_key(edge)]
       }}
    end
  end

  @doc "Whether two machines belong to one person (never true for a server or a sandbox)."
  @spec same_owner?(Node.t(), Node.t()) :: boolean()
  def same_owner?(%Node{user_id: owner}, %Node{user_id: owner}) when not is_nil(owner), do: true
  def same_owner?(%Node{}, %Node{}), do: false

  defp proposed(22, kinds), do: if(:ssh in kinds, do: :ssh, else: List.first(kinds))
  defp proposed(_port, kinds), do: if(:api in kinds, do: :api, else: List.first(kinds))

  @doc """
  The withdrawn service a refused port's row still holds, or `nil` when the
  port holds a live one or none. `(node, organization, port)` is unique, so a
  withdrawn row is all the port has.
  """
  @spec withdrawn_service(NodeGrant.t(), pos_integer()) :: NodeService.t() | nil
  def withdrawn_service(%NodeGrant{node_id: node_id, organization_id: org_id}, port) do
    Repo.one(
      from(service in NodeService,
        where: service.node_id == ^node_id and service.organization_id == ^org_id,
        where: service.port == ^port and service.status == :removed
      )
    )
  end

  @doc """
  Whether nobody reaches a service, so that no Allow opens its port: one of a
  kind this release has no row for that carries no `reach` somebody is in
  (`Sixnet.Overlay.Kinds.reach/1`). A port that holds no service is not.
  """
  @spec reached_by_nobody?(NodeService.t() | nil) :: boolean()
  def reached_by_nobody?(nil), do: false
  def reached_by_nobody?(%NodeService{} = service), do: Kinds.reach(service) == :closed

  @doc "Whether a withdrawn service is a Desk door, which no Allow brings back."
  @spec desk_door?(NodeService.t() | nil) :: boolean()
  def desk_door?(withdrawn), do: FirstClient.door?(withdrawn)

  defp kinds_for(destination, nil), do: allowable_kinds(destination)

  defp kinds_for(destination, %NodeService{kind: kind} = withdrawn) do
    if desk_door?(withdrawn),
      do: [],
      else: Enum.filter(allowable_kinds(destination), &(&1 == kind))
  end

  defp live_service(%NodeGrant{node_id: node_id, organization_id: org_id}, port) do
    case Services.live_on_port(node_id, org_id, port) do
      {:ok, service} -> service
      {:error, :service_not_found} -> nil
    end
  end

  @doc "Stops listing this refusal's edge to the viewer. Idempotent."
  @spec mute(viewer(), String.t()) :: :ok | {:error, :not_found | :machine_gone}
  def mute(viewer, refusal_id) do
    change_mute(viewer, refusal_id, fn muted ->
      Repo.insert!(struct!(ReachRefusalMute, muted),
        on_conflict: :nothing,
        conflict_target: Map.keys(muted)
      )
    end)
  end

  @doc "Lists this refusal's edge to the viewer again. Idempotent."
  @spec unmute(viewer(), String.t()) :: :ok | {:error, :not_found | :machine_gone}
  def unmute(viewer, refusal_id) do
    change_mute(viewer, refusal_id, fn muted ->
      Repo.delete_all(where(ReachRefusalMute, ^Map.to_list(muted)))
    end)
  end

  # The change and its event commit together.
  defp change_mute(viewer, refusal_id, change) do
    with {:ok, edge, %{refusal: refusal}} <- visible_edge(viewer, refusal_id) do
      muted = %{
        user_id: viewer.user.id,
        organization_id: viewer.organization.id,
        source_node_id: edge.source_node_id,
        destination_node_id: edge.destination_node_id,
        protocol: refusal.protocol,
        port: edge.port
      }

      {:ok, :ok} =
        AfterCommit.transact(fn ->
          change.(muted)
          {:ok, ResourceChanges.announce(viewer.organization.id, "reach_refusals", refusal.id)}
        end)

      :ok
    end
  end

  @doc """
  The one path from a refusal id to the edge the viewer may see, with its
  two ends, each as its active grant with `:node` and `:organization`
  loaded. Visibility is settled from the row (`rows/1`) before anything else
  is said: one the viewer may not see is `{:error, :not_found}` whether or not
  its machines are gone, and only a viewer who may see it hears
  `{:error, :machine_gone}`.
  Mutes are not applied, so muting and unmuting a muted edge both answer.
  Every door that acts on one refusal comes through here.
  """
  @spec visible_edge(viewer(), String.t()) ::
          {:ok, edge(),
           %{refusal: ReachRefusal.t(), source: NodeGrant.t(), destination: NodeGrant.t()}}
          | {:error, :not_found | :machine_gone}
  def visible_edge(viewer, refusal_id) do
    with {:ok, refusal} <- fetch(viewer, refusal_id),
         {:ok, ends} <- ends_of(refusal),
         [edge] <- grouped(viewer, refusal) do
      {:ok, view(edge, viewer, never_allowed(viewer.organization.id)), ends}
    else
      {:error, reason} -> {:error, reason}
      _unseen -> {:error, :not_found}
    end
  end

  # The rows a viewer may see: an organization's, for a manager of it. For
  # anybody else, those with an end they hold now, from when they came to hold
  # it: a device keeps its rows when it changes hands. A row is of that time if
  # it was recorded in it and its first attempt was too. The first is this
  # service's clock and the second the device's, and a report that crosses the
  # change is of both people's attempts.
  defp rows(%{organization: %{id: org_id}} = viewer) do
    rows = from(r in ReachRefusal, as: :refusal, where: r.organization_id == ^org_id)
    if viewer.admin?, do: rows, else: where(rows, exists(held(viewer.user, org_id)))
  end

  defp held(%Subject{kind: "user", id: user_id}, org_id) do
    from(claim in NodeClaims.live_in(org_id),
      where: claim.user_id == ^user_id,
      where:
        claim.node_id == parent_as(:refusal).source_node_id or
          claim.node_id == parent_as(:refusal).destination_node_id,
      where: claim.claimed_at <= parent_as(:refusal).inserted_at,
      where: claim.claimed_at <= parent_as(:refusal).first_seen_at
    )
  end

  # Rows grouped into edges, in SQL: totals per edge, and the latest row of
  # each for its id and reason. `only` narrows to one row's edge. An edge
  # either of whose machines no longer holds an active grant is left out.
  defp grouped(%{organization: %{id: org_id}} = viewer, only) do
    totals =
      from(r in rows(viewer),
        where: not is_nil(r.source_node_id) and not is_nil(r.destination_node_id),
        group_by: [r.source_node_id, r.destination_node_id, r.protocol, r.port],
        select: %{
          source_node_id: r.source_node_id,
          destination_node_id: r.destination_node_id,
          protocol: r.protocol,
          port: r.port,
          count: type(sum(r.count), :integer),
          first_seen_at: min(r.first_seen_at),
          last_seen_at: max(r.last_seen_at)
        }
      )
      |> narrow(only)
      |> Repo.all()

    latest =
      from(r in rows(viewer),
        where: not is_nil(r.source_node_id) and not is_nil(r.destination_node_id),
        distinct: [r.source_node_id, r.destination_node_id, r.protocol, r.port],
        order_by: [desc: r.last_seen_at, desc: r.id],
        select: {{r.source_node_id, r.destination_node_id, r.protocol, r.port}, {r.id, r.reason}}
      )
      |> narrow(only)
      |> Repo.all()
      |> Map.new()

    grants = active_grants(org_id)

    # An edge whose rows the sweep took between the two reads has no latest
    # row; it is skipped rather than half-read.
    for total <- totals,
        %NodeGrant{} = source <- [grants[total.source_node_id]],
        %NodeGrant{} = destination <- [grants[total.destination_node_id]],
        {id, reason} <-
          List.wrap(
            latest[{total.source_node_id, total.destination_node_id, total.protocol, total.port}]
          ) do
      %{
        id: id,
        key:
          "#{total.source_node_id}/#{total.destination_node_id}/#{total.protocol}/#{total.port}",
        source: source.dns_label,
        source_node_id: source.node_id,
        destination: destination.dns_label,
        destination_node_id: destination.node_id,
        destination_owner_id: destination.node.user_id,
        by_a_link?: not is_nil(source.link_id) or not is_nil(destination.link_id),
        protocol: to_string(total.protocol),
        port: total.port,
        count: total.count,
        first_seen_at: total.first_seen_at,
        last_seen_at: total.last_seen_at,
        reason: to_string(reason)
      }
    end
  end

  defp narrow(query, nil), do: query

  defp narrow(query, %ReachRefusal{} = refusal) do
    where(
      query,
      [r],
      r.source_node_id == ^refusal.source_node_id and
        r.destination_node_id == ^refusal.destination_node_id and
        r.protocol == ^refusal.protocol and r.port == ^refusal.port
    )
  end

  defp active_grants(org_id) do
    from(grant in NodeGrant,
      join: node in assoc(grant, :node),
      where: grant.organization_id == ^org_id,
      where: grant.status == :active and node.status == :active,
      preload: [:organization, node: node]
    )
    |> Repo.all()
    |> NodeClaims.with_nodes_seen(org_id)
    |> Map.new(&{&1.node_id, &1})
  end

  # Every edge a live path opens now, in one read of the organization's
  # paths: `{source, destination, port} => %{until: latest expiry}`, `nil` for
  # a path with no clock. Live as `ReachGrants.active_for_org/2` reads it, into
  # an approved service — so the edge an Allow opened leaves the list, and
  # comes back when its path is revoked or lapses.
  #
  # A path into a service nobody reaches (`Sixnet.Overlay.Kinds.reach/1`: of a
  # kind with no row, carrying no `reach` somebody is in) opens nothing: it
  # renders nowhere and `check` refuses it, so its edge stays listed and its
  # page says it is shut. So does a path either of whose ends is a device that
  # is there by a link, the service's or the grantee's
  # (`Sixnet.Overlay.Render`, "A device that is there by a link takes no
  # service").
  defp open_paths(org_id) do
    now = DateTime.utc_now()

    from(reach in ReachGrant,
      join: service in NodeService,
      on: service.id == reach.service_id,
      join: host in NodeGrant,
      on: host.node_id == service.node_id and host.organization_id == service.organization_id,
      join: grantee in NodeGrant,
      on:
        grantee.node_id == reach.grantee_node_id and
          grantee.organization_id == service.organization_id,
      where: reach.organization_id == ^org_id and reach.status == :active,
      where: is_nil(reach.expires_at) or reach.expires_at > ^now,
      where: service.status == :approved,
      where: is_nil(host.link_id) and is_nil(grantee.link_id),
      select:
        {{reach.grantee_node_id, service.node_id, service.port}, reach.expires_at,
         %{kind: service.kind, reach: service.reach}}
    )
    |> Repo.all()
    |> Enum.reject(fn {_key, _until, service} -> Kinds.reach(service) == :closed end)
    |> Enum.reduce(%{}, fn {key, until, _service}, open ->
      Map.update(open, key, %{until: until}, &%{until: later(&1.until, until)})
    end)
  end

  defp later(nil, _until), do: nil
  defp later(_until, nil), do: nil
  defp later(a, b), do: if(DateTime.after?(a, b), do: a, else: b)

  defp open_key(edge), do: {edge.source_node_id, edge.destination_node_id, edge.port}

  defp muted_keys(%{user: %Subject{kind: "user", id: user_id}, organization: %{id: org_id}}) do
    from(mute in ReachRefusalMute,
      where: mute.user_id == ^user_id and mute.organization_id == ^org_id,
      select: {mute.source_node_id, mute.destination_node_id, mute.protocol, mute.port}
    )
    |> Repo.all()
    |> MapSet.new(fn {source, destination, protocol, port} ->
      "#{source}/#{destination}/#{protocol}/#{port}"
    end)
  end
end
