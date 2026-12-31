defmodule Sixnet.Overlay.Inspection do
  @moduledoc """
  Every overlay fact, answerable per organization, read from S1 projections and
  S2's stored revisions and **never recomputed**.

  One reader for the whole surface (design §18: "never a parallel model"). It
  takes an `%{id: _}`, not a `%Actor{}` — the org-scoped MCP tools
  authorize with `Sixnet.Access.check/3` before calling in, and the
  platform-admin tools authorize with staff scope and call the same functions
  per org, so nothing is computed twice.

  `check/4` and `network/1` ask
  `Sixnet.Overlay.Render.filters_for/1` — the same builder the World is made
  from — so the answer the tool gives and the filter the head enforces cannot
  drift.
  """

  import Ecto.Query

  alias Sixnet.Actor
  alias Sixnet.Subjects.Subject
  alias Sixnet.Overlay.ClaimExpiry
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.NetworkPolicyEvent
  alias Sixnet.Overlay.EgressRefusals
  alias Sixnet.Overlay.EgressSelection
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodePresence
  alias Sixnet.Overlay.Kinds
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaim
  alias Sixnet.Overlay.NodeClaims
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.NodeServiceEvent
  alias Sixnet.Overlay.Change
  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Overlay.EnrollmentEvent
  alias Sixnet.Overlay.NodeConfigRevision
  alias Sixnet.Overlay.NodeEvent
  alias Sixnet.Overlay.NodeGrantEvent
  alias Sixnet.Overlay.OrgEgressEvent
  alias Sixnet.Overlay.OrgLinks
  alias Sixnet.Overlay.PlaceAbsence
  alias Sixnet.Overlay.PlaceDecision
  alias Sixnet.Overlay.Policies
  alias Sixnet.Overlay.Policy.Validator
  alias Sixnet.Overlay.ReachGrant
  alias Sixnet.Overlay.ReachGrantEvent
  alias Sixnet.Overlay.Render
  alias Sixnet.Overlay.Render.Store
  alias Sixnet.Overlay.WorldRevision
  alias Sixnet.Repo

  @doc """
  One map per node holding an **active** grant in the organization.

  Reads only S1 projections — never `Render`, never a live head call.
  `version`, `capver` and `presence` come from the ephemeral `node_presence`
  row (design §3: "presence is not a fact"); a node with no presence row
  reports `path: :offline, last_seen_at: nil`. A node's other organizations are
  never included — the address and label are this organization's alone.

  A device whose claim has lapsed is still listed, with the address it keeps:
  `claim_expires_at` and `claim_lapsed` say so
  (`Sixnet.Overlay.ClaimExpiry`). They are the claim of this organization's
  tenant, and nil and false where it has none or the claim never lapses.
  """
  @spec machines(Network.ref()) :: [map()]
  def machines(%{id: _} = org) do
    grants =
      NodeGrant
      |> where([grant], grant.organization_id == ^org.id and grant.status == :active)
      |> preload([:node, :organization])
      |> Repo.all()
      |> NodeClaims.with_nodes_seen(org.id)

    machine_entries(org, grants)
  end

  @doc """
  Machine facts for display, without the legacy node-wide transport claim.
  Internal reachability readers retain machines/1's historical shape.
  """
  @spec machines_for_display(Network.ref()) :: [map()]
  def machines_for_display(%{id: _} = org) do
    Enum.map(machines(org), fn machine ->
      %{machine | presence: Map.take(machine.presence, [:last_seen_at])}
    end)
  end

  defp machine_entries(org, grants) do
    node_ids = Enum.map(grants, & &1.node_id)
    presences = presences_by_node(node_ids)
    services = services_by_node(org.id, node_ids)
    owners = owners_by_node(Enum.map(grants, & &1.node))
    claimed = NodeClaims.claims_in(node_ids, org.id)
    claims = claims_by_node(org.id, node_ids)
    now = ClaimExpiry.clock()

    grants
    |> Enum.map(fn grant ->
      grant
      |> machine_entry(presences, services, owners, claimed)
      |> Map.merge(claim_expiry(Map.get(claims, grant.node_id), now))
    end)
    |> Enum.sort_by(& &1.dns_label)
  end

  # The live claim of this organization's tenant on each node, where it has
  # an expiry.
  defp claims_by_node(org_id, node_ids) do
    from(claim in NodeClaims.live_in(org_id),
      where: claim.node_id in ^node_ids and not is_nil(claim.expires_at),
      select: {claim.node_id, claim}
    )
    |> Repo.all()
    |> Map.new()
  end

  defp claim_expiry(nil, _now), do: %{claim_expires_at: nil, claim_lapsed: false}

  defp claim_expiry(%NodeClaim{} = claim, now),
    do: %{claim_expires_at: claim.expires_at, claim_lapsed: ClaimExpiry.lapsed?(claim, now)}

  @doc """
  The organization's 6net inhabitants and permitted service paths.

  The subnet is a boundary, not a router. Connections come from the same
  filter renderer as the head's World: approval, expiry and active address
  grants all apply. They describe current policy, not observed traffic or
  confirmation that every peer has applied its latest World.
  """
  @spec network(Network.ref()) :: map()
  def network(%{id: _} = org) do
    grants =
      NodeGrant
      |> where([grant], grant.organization_id == ^org.id)
      |> preload([:node, :organization])
      |> Repo.all()
      |> NodeClaims.with_nodes_seen(org.id)
      # A device whose claim has lapsed is not on the network, and holds no
      # end of any connection (`Sixnet.Overlay.ClaimExpiry`).
      |> ClaimExpiry.view(ClaimExpiry.clock())

    services = Repo.all(from(service in NodeService, where: service.organization_id == ^org.id))
    reaches = Repo.all(from(reach in ReachGrant, where: reach.organization_id == ^org.id))
    grants_by_node = Map.new(grants, &{&1.node_id, &1})
    ids_by_address = Map.new(grants, &{"#{Render.address(&1)}/128", &1.node_id})
    selected_service_id = EgressSelection.get(org.id).selected_service_id

    base_domain =
      Keyword.fetch!(Application.fetch_env!(:sixnet, Sixnet.Overlay), :overlay_base_domain)

    active_grants = Enum.filter(grants, &(&1.status == :active))

    observations = %{
      presences: presences_by_node(Enum.map(active_grants, & &1.node_id)),
      addresses: Map.new(active_grants, &{&1.node_id, Render.address(&1)}),
      now: DateTime.utc_now()
    }

    inhabitants =
      org
      |> machine_entries(active_grants)
      |> Enum.filter(&(&1.status == :active))
      |> Enum.map(fn machine ->
        grant = Map.fetch!(grants_by_node, machine.node_id)

        Map.merge(machine, %{
          hostname: Render.hostname(grant, base_domain),
          role: network_role(machine),
          local_network:
            local_network(Map.get(observations.presences, machine.node_id), observations.now),
          # A relay on a node that is here by a link is no exit of the
          # organization's (`Sixnet.Overlay.EgressPicture`).
          selected_egress:
            is_nil(grant.link_id) and
              Enum.any?(machine.services, &(&1.id == selected_service_id))
        })
      end)

    policy = Policies.get(org.id)

    connections =
      if policy.parsed_policy do
        link_ctx = OrgLinks.consumer_link_context(org.id)

        %{
          reach_grants: reaches,
          grants: grants,
          services: services,
          policies: %{org.id => policy.parsed_policy},
          claims: %{org.id => Policies.claims_with_handles(org.id)},
          platform_machines: Policies.platform_machines([org.id]),
          links_by_org: %{org.id => link_ctx.links_by_id},
          link_ceilings_by_org: %{org.id => link_ctx.link_ceilings},
          now: DateTime.utc_now()
        }
        |> Render.filters_v2_for()
        |> Enum.map(fn filter ->
          source_id = Map.fetch!(ids_by_address, filter["src"])
          target_id = Map.fetch!(ids_by_address, filter["dst"])

          %{
            source: source_id,
            target: target_id,
            port_ranges: filter["port_ranges"],
            protos: filter["protos"],
            transport: transport(source_id, target_id, observations)
          }
        end)
      else
        %{reach_grants: reaches, grants: grants, services: services, now: DateTime.utc_now()}
        |> Render.filters_for()
        |> Enum.map(fn %{"src" => source, "dst" => target, "ports" => ports} ->
          source_id = Map.fetch!(ids_by_address, source)
          target_id = Map.fetch!(ids_by_address, target)

          %{
            source: source_id,
            target: target_id,
            ports: ports,
            transport: transport(source_id, target_id, observations)
          }
        end)
      end

    %{subnet: subnet(org.overlay_prefix), machines: inhabitants, connections: connections}
  end

  # Four missed 30-second heartbeats make an observation stale, not offline.
  @network_stale_seconds 120

  defp local_network(nil, _now),
    do: %{state: :not_reported, addresses: [], reported_at: nil, home_derp: nil}

  defp local_network(%NodePresence{network_reported_at: nil}, now), do: local_network(nil, now)

  defp local_network(%NodePresence{network_report_version: 1} = presence, now) do
    %{
      state: if(stale_report?(presence.network_reported_at, now), do: :stale, else: :reported),
      addresses: presence.local_addresses,
      home_derp: presence.home_derp,
      reported_at: presence.network_reported_at
    }
  end

  # A silent end makes the link stale whatever the other end says: a live peer
  # still trying a gone one falls back to its relay, which is not a path.
  defp transport(source, target, observations) do
    case Enum.find_value([source, target], &silence(&1, observations)) do
      nil -> latest_report(source, target, observations)
      silence -> silence
    end
  end

  defp silence(node_id, observations) do
    case Map.get(observations.presences, node_id) do
      %NodePresence{last_seen_at: %DateTime{} = seen_at} ->
        if stale_report?(seen_at, observations.now),
          do: %{state: :stale, reported_at: seen_at, reported_by: node_id, relay: nil}

      _ ->
        nil
    end
  end

  defp latest_report(source, target, observations) do
    reports = [
      peer_report(source, target, observations),
      peer_report(target, source, observations)
    ]

    reports = Enum.reject(reports, &is_nil/1)

    case Enum.sort_by(reports, & &1.reported_at, {:desc, DateTime}) do
      [] ->
        %{state: :unknown, reported_at: nil, reported_by: nil, relay: nil}

      [latest | _] ->
        if stale_report?(latest.reported_at, observations.now),
          do: %{latest | state: :stale},
          else: latest
    end
  end

  defp peer_report(observer, peer, observations) do
    case Map.get(observations.presences, observer) do
      %NodePresence{network_report_version: 1, network_reported_at: %DateTime{}} = presence ->
        address = Map.fetch!(observations.addresses, peer)

        case Enum.find(presence.peer_paths, &(&1.address == address)) do
          nil ->
            nil

          path ->
            %{
              state: path.path,
              relay: path.relay,
              reported_at: presence.network_reported_at,
              reported_by: observer
            }
        end

      nil ->
        nil

      %NodePresence{network_reported_at: nil} ->
        nil
    end
  end

  defp stale_report?(reported_at, now),
    do: DateTime.diff(now, reported_at, :second) > @network_stale_seconds

  defp network_role(machine) do
    approved = Enum.filter(machine.services, &(&1.state == :approved))

    cond do
      Enum.any?(approved, &(&1.kind == :gateway)) -> :gateway
      Enum.any?(approved, &(&1.kind == :egress)) -> :egress
      true -> machine.owner.kind
    end
  end

  defp subnet(nil), do: nil

  defp subnet(%Postgrex.INET{address: address, netmask: netmask}),
    do: "#{:inet.ntoa(address)}/#{netmask}"

  defp machine_entry(%NodeGrant{node: node} = grant, presences, services, owners, claimed) do
    presence = Map.get(presences, node.id)

    %{
      node_id: node.id,
      name: node.name,
      owner: Map.fetch!(owners, node.id),
      # When the network's tenant came to have it, which for a device another
      # tenant enrolled is later than the time in its id.
      registered_at: get_in(claimed, [node.id, :at]),
      # The enrollment that made that claim: what names this claim, and what
      # the tenant takes back to end it and no later one.
      enrollment_id: get_in(claimed, [node.id, :enrollment_id]),
      address: Render.address(grant),
      dns_label: grant.dns_label,
      tags: NodeGrant.tags(grant),
      version: version(presence),
      capver: capver(presence),
      presence: presence_map(presence),
      services: Map.get(services, node.id, []),
      status: node.status
    }
  end

  @doc """
  Every `node_services` row in the organization, and the org's egress policy.

  Each service carries its `state`, whether it is the org's selected egress
  relay (never one on a node that is there by a link, which is no exit of the
  organization's), and its `approved_at` — the latest `approved` event's time, read from
  the ledger rather than guessed. `destination` is present only for `db` and
  `preview` kinds (design §3). The org's `org_egress` projection travels
  alongside the list so a caller sees the selection and allowlist in one read.
  """
  @spec services(Network.ref()) :: %{services: [map()], org_egress: map()}
  def services(%{id: _} = org) do
    services = NodeService |> where([service], service.organization_id == ^org.id) |> as_seen(org)
    org_egress = EgressSelection.get(org.id)
    approvals = where(NodeServiceEvent, [event], event.organization_id == ^org.id)

    %{
      services: service_rows(services, org, org_egress, approvals),
      refusals: EgressRefusals.recent(org.id),
      org_egress: %{
        selected_service_id: org_egress.selected_service_id,
        allowed_hosts: org_egress.allowed_hosts
      }
    }
  end

  @doc """
  The services `services/1` lists for one node, in its order. What is read is
  that node's and not the whole organization's.
  """
  @spec services_on(Network.ref(), Ecto.UUID.t()) :: [map()]
  def services_on(%{id: _} = org, node_id) do
    services =
      NodeService
      |> where([service], service.organization_id == ^org.id and service.node_id == ^node_id)
      |> as_seen(org)

    ids = Enum.map(services, & &1.id)

    approvals =
      where(
        NodeServiceEvent,
        [event],
        event.organization_id == ^org.id and event.node_service_id in ^ids
      )

    service_rows(services, org, EgressSelection.get(org.id), approvals)
  end

  defp as_seen(services, org),
    do: services |> preload(:node) |> Repo.all() |> NodeClaims.with_nodes_seen(org.id)

  defp service_rows(services, org, org_egress, approvals) do
    approved_at = approved_at_by_service(approvals)
    exit_id = own_exit(org.id, org_egress.selected_service_id)

    services
    |> Enum.map(&service_row(&1, exit_id, approved_at))
    |> Enum.sort_by(&{&1.node_name, &1.port, &1.id})
  end

  # The selected relay's id where it stands on a node that is in the
  # organization in its own right. A relay on a node that is there by a link
  # is no exit of the organization's, whatever the selection names, and
  # `Sixnet.Overlay.EgressPicture` offers none: no service is said to be the
  # selected one then.
  defp own_exit(_org_id, nil), do: nil

  defp own_exit(org_id, service_id) do
    by_a_link? =
      Repo.exists?(
        from(service in NodeService,
          join: place in NodeGrant,
          on:
            place.node_id == service.node_id and
              place.organization_id == service.organization_id and
              not is_nil(place.link_id),
          where: service.id == ^service_id and service.organization_id == ^org_id
        )
      )

    if by_a_link?, do: nil, else: service_id
  end

  defp service_row(%NodeService{} = service, exit_id, approved_at) do
    %{
      id: service.id,
      node_id: service.node_id,
      node_name: service.node.name,
      kind: service.kind,
      port: service.port,
      destination: destination(service),
      desk_machine_id: service.desk_machine_id,
      state: service.status,
      approved_at: Map.get(approved_at, service.id),
      selected_for_egress: not is_nil(exit_id) and exit_id == service.id
    }
  end

  defp destination(%NodeService{kind: kind, destination: destination}),
    do: if(Kinds.forwards?(kind), do: destination)

  defp approved_at_by_service(events) do
    events
    |> where([event], event.kind == "approved")
    |> group_by([event], event.node_service_id)
    |> select([event], {event.node_service_id, max(event.occurred_at)})
    |> Repo.all()
    |> Map.new()
  end

  @doc """
  Every reach grant one node is an end of, in the organization.

  `%{from: [...], to: [...]}` — `from` where the node is the grantee, `to`
  where the node hosts the service. Each grant carries its basis, its
  `basis_ref`, the `causation_event_id` off the `granted` event (read from the
  ledger, not reconstructed), its expiry and status, and both ends resolved to
  a name and address. Revoked and expired grants are included — visibility is
  the point (design §18). Grants in other organizations are never returned.
  """
  @spec reach(Network.ref(), Ecto.UUID.t()) :: %{from: [map()], to: [map()]}
  def reach(%{id: _} = org, node_id) do
    reach_grants =
      ReachGrant
      |> where([reach], reach.organization_id == ^org.id)
      |> preload(:service)
      |> Repo.all()

    from = Enum.filter(reach_grants, &(&1.grantee_node_id == node_id))
    to = Enum.filter(reach_grants, &(&1.service.node_id == node_id))
    build = row_builder(org, from ++ to)

    %{from: Enum.map(from, build), to: Enum.map(to, build)}
  end

  @doc """
  Every reach grant in the organization, oldest first, in the shape `reach/2`
  gives. Ended ones are included.
  """
  @spec paths(Network.ref()) :: [map()]
  def paths(%{id: _} = org),
    do: path_rows(org, where(ReachGrant, [reach], reach.organization_id == ^org.id))

  @doc "The paths `paths/1` lists with this node at either end, in its order."
  @spec paths_of(Network.ref(), Ecto.UUID.t()) :: [map()]
  def paths_of(%{id: _} = org, node_id) do
    its_services =
      Repo.all(
        from(service in NodeService,
          where: service.organization_id == ^org.id and service.node_id == ^node_id,
          select: service.id
        )
      )

    path_rows(
      org,
      from(reach in ReachGrant,
        where: reach.organization_id == ^org.id,
        where: reach.grantee_node_id == ^node_id or reach.service_id in ^its_services
      )
    )
  end

  defp path_rows(org, reach_grants) do
    reach_grants =
      reach_grants
      |> order_by([reach], asc: reach.inserted_at, asc: reach.id)
      |> preload(:service)
      |> Repo.all()

    Enum.map(reach_grants, row_builder(org, reach_grants))
  end

  defp row_builder(org, reach_grants) do
    node_ids = reach_grants |> referenced_node_ids() |> Enum.uniq()
    grants_by_node = grants_by_node(org.id, node_ids)
    nodes_by_id = NodeClaims.nodes_in(node_ids, org.id)
    causations = causations_by_grant(org.id, Enum.map(reach_grants, & &1.id))
    &reach_row(&1, grants_by_node, nodes_by_id, causations)
  end

  defp reach_row(%ReachGrant{} = reach, grants_by_node, nodes_by_id, causations) do
    service = reach.service

    %{
      reach_grant_id: reach.id,
      basis: reach.basis,
      basis_ref: reach.basis_ref,
      causation_event_id: Map.get(causations, reach.id),
      granted_at: reach.inserted_at,
      expires_at: reach.expires_at,
      status: reach.status,
      grantee: endpoint(reach.grantee_node_id, grants_by_node, nodes_by_id),
      service: %{
        id: service.id,
        kind: service.kind,
        port: service.port,
        node_id: service.node_id,
        node_name: node_name(nodes_by_id, service.node_id)
      }
    }
  end

  defp endpoint(node_id, grants_by_node, nodes_by_id) do
    %{
      node_id: node_id,
      name: node_name(nodes_by_id, node_id),
      address: address_of(grants_by_node, node_id)
    }
  end

  defp referenced_node_ids(reach_grants) do
    Enum.flat_map(reach_grants, &[&1.grantee_node_id, &1.service.node_id])
  end

  defp node_name(nodes_by_id, node_id) do
    case Map.get(nodes_by_id, node_id) do
      %Node{name: name} -> name
      nil -> nil
    end
  end

  defp address_of(grants_by_node, node_id) do
    case Map.get(grants_by_node, node_id) do
      %NodeGrant{} = grant -> Render.address(grant)
      nil -> nil
    end
  end

  defp grants_by_node(org_id, node_ids) do
    NodeGrant
    |> where([grant], grant.organization_id == ^org_id and grant.node_id in ^node_ids)
    |> preload(:organization)
    |> Repo.all()
    |> Map.new(&{&1.node_id, &1})
  end

  defp causations_by_grant(_org_id, []), do: %{}

  defp causations_by_grant(org_id, reach_grant_ids) do
    ReachGrantEvent
    |> where([event], event.organization_id == ^org_id and event.kind == "granted")
    |> where([event], event.reach_grant_id in ^reach_grant_ids)
    |> select([event], {event.reach_grant_id, event.causation_id})
    |> Repo.all()
    |> Map.new()
  end

  @doc """
  Whether one endpoint may reach another on a port, answered from the
  renderer's own filters — never a second opinion.

  Both ends are resolved through `resolve_endpoint/2` (an overlay address, a
  node id, or this org's dns label). The allow/deny truth comes from
  `Sixnet.Overlay.Render.filters_for/1`; provenance (basis, reach grant,
  service) is a label read off the same rows, not a re-derivation. A `dst` this
  org cannot name answers `:cross_org` without confirming the address exists —
  naming an org you cannot see is not an oracle.
  """
  @spec check(Network.ref(), String.t(), String.t(), pos_integer(), String.t() | pos_integer()) ::
          {:allowed, map()} | {:denied, map()}
  def check(%{id: _} = org, src, dst, port, proto \\ 6) do
    with {:ok, src_grant} <- resolve_endpoint(org, src),
         {:ok, dst_grant} <- resolve_endpoint(org, dst),
         {:ok, proto_num} <- parse_check_proto(proto) do
      # An end whose claim has lapsed is told as that, and not as a path
      # nobody granted: the paths are all still there.
      case ClaimExpiry.view([src_grant, dst_grant], ClaimExpiry.clock()) do
        [%NodeGrant{status: status}, _dst] when status != src_grant.status ->
          {:denied, %{reason: :claim_expired, port: port}}

        [_src, %NodeGrant{status: status}] when status != dst_grant.status ->
          {:denied, %{reason: :claim_expired, port: port}}

        [_src, _dst] ->
          decide(org, src_grant, dst_grant, port, proto_num)
      end
    else
      :not_found -> {:denied, %{reason: :cross_org}}
      :invalid_proto -> {:denied, %{reason: :invalid_proto}}
    end
  end

  defp parse_check_proto(p) when is_integer(p) and p >= 1 and p <= 255, do: {:ok, p}

  defp parse_check_proto(p) when is_binary(p) do
    lower = p |> String.trim() |> String.downcase()

    case Map.fetch(Validator.named_protos(), lower) do
      {:ok, num} ->
        {:ok, num}

      :error ->
        case Integer.parse(lower) do
          {n, ""} when n >= 1 and n <= 255 -> {:ok, n}
          _ -> :invalid_proto
        end
    end
  end

  defp parse_check_proto(_), do: :invalid_proto

  defp decide(org, src_grant, dst_grant, port, proto) do
    now = DateTime.utc_now()

    from_reach =
      ReachGrant
      |> where([reach], reach.organization_id == ^org.id)
      |> where([reach], reach.grantee_node_id == ^src_grant.node_id)
      |> preload(:service)
      |> Repo.all()

    grants =
      NodeGrant
      |> where([grant], grant.organization_id == ^org.id)
      |> preload(:organization)
      |> Repo.all()
      |> ClaimExpiry.view(now)

    services =
      NodeService
      |> where([service], service.organization_id == ^org.id)
      |> preload(:organization)
      |> Repo.all()

    policy = Policies.get(org.id)
    src_addr = Render.address(src_grant) <> "/128"
    dst_addr = Render.address(dst_grant) <> "/128"

    {matching, allowing} =
      if policy.parsed_policy do
        link_ctx = OrgLinks.consumer_link_context(org.id)

        # The source's own rules and no other device's: the pair asked about
        # has one end there.
        filters =
          Render.filters_v2_for(%{
            node_id: src_grant.node_id,
            reach_grants: from_reach,
            grants: grants,
            services: services,
            policies: %{org.id => policy.parsed_policy},
            claims: %{org.id => Policies.claims_with_handles(org.id)},
            platform_machines: Policies.platform_machines([org.id]),
            links_by_org: %{org.id => link_ctx.links_by_id},
            link_ceilings_by_org: %{org.id => link_ctx.link_ceilings},
            now: now
          })

        m = Enum.filter(filters, &(&1["src"] == src_addr and &1["dst"] == dst_addr))

        a =
          Enum.find(m, fn f ->
            proto_allowed?(f["protos"], proto) and
              Enum.any?(f["port_ranges"], fn [first, last] -> port >= first and port <= last end)
          end)

        {m, a}
      else
        filters =
          Render.filters_for(%{
            reach_grants: from_reach,
            grants: grants,
            services: services,
            now: now
          })

        m = Enum.filter(filters, &(&1["src"] == src_addr and &1["dst"] == dst_addr))
        a = if proto in [6, 17, 58], do: Enum.find(m, &(port in &1["ports"])), else: nil
        {m, a}
      end

    to_dst_reach = Enum.filter(from_reach, &(&1.service.node_id == dst_grant.node_id))

    cond do
      allowing -> {:allowed, allowed_detail(from_reach, dst_grant, port, allowing)}
      matching != [] -> {:denied, %{reason: :port_not_declared, port: port}}
      to_dst_reach != [] -> {:denied, %{reason: :grant_expired, port: port}}
      true -> {:denied, %{reason: :no_grant, port: port}}
    end
  end

  defp proto_allowed?(nil, proto), do: proto in [6, 17, 58]
  defp proto_allowed?(protos, proto) when is_list(protos), do: proto in protos

  defp allowed_detail(from_reach, dst_grant, port, filter) do
    # A path to a service on a device that is there by a link draws no edge
    # (`Sixnet.Overlay.Render`), so it is not what allowed this: the policy
    # and the provider's export are.
    reach =
      if is_nil(dst_grant.link_id) do
        Enum.find(from_reach, fn reach ->
          reach.service.node_id == dst_grant.node_id and reach.service.port == port and
            live_reach?(reach)
        end)
      end

    %{
      reach_grant_id: reach && reach.id,
      basis: (reach && reach.basis) || :acl_policy,
      service: service_endpoint(reach && reach.service),
      filter: filter
    }
  end

  defp service_endpoint(nil), do: nil

  defp service_endpoint(%NodeService{} = service) do
    %{id: service.id, kind: service.kind, port: service.port, node_id: service.node_id}
  end

  # The renderer's own liveness gate, restated: an active grant whose expiry is
  # in the future, or one of the unbounded bases (bounded by grants and
  # services, not a clock).
  defp live_reach?(%ReachGrant{status: :active, basis: basis, expires_at: nil}),
    do: basis in ReachGrant.unbounded_bases()

  defp live_reach?(%ReachGrant{status: :active, expires_at: %DateTime{} = expires_at}),
    do: DateTime.compare(expires_at, DateTime.utc_now()) == :gt

  defp live_reach?(%ReachGrant{}), do: false

  @doc """
  Resolves an endpoint reference — an overlay address, a node id, or this org's
  dns label — to a `NodeGrant` in the organization, or `:not_found`.

  An address, id or label this org cannot name is `:not_found`, never an
  oracle, so `check/4` can answer `:cross_org` without confirming existence.
  """
  @spec resolve_endpoint(Network.ref(), String.t()) :: {:ok, NodeGrant.t()} | :not_found
  def resolve_endpoint(%{id: _} = org, ref) when is_binary(ref) do
    case resolve_grant(org, ref) do
      {:ok, grant} -> {:ok, grant}
      :not_found -> resolve_by_address(org, ref)
    end
  end

  def resolve_endpoint(_org, _ref), do: :not_found

  defp resolve_by_address(%{id: _} = org, ref) do
    NodeGrant
    |> where([grant], grant.organization_id == ^org.id)
    |> preload(:organization)
    |> Repo.all()
    |> Enum.find(&(Render.address(&1) == ref))
    |> case do
      %NodeGrant{} = grant -> {:ok, grant}
      nil -> :not_found
    end
  end

  @doc """
  Resolves a `node` reference — a node id or a `dns_label` — to the node's
  grant in the organization, or `:not_found`.

  A reference this organization cannot name is `:not_found`, never an oracle:
  naming a node in another tenant answers exactly as naming nothing does. A
  label is tried first (it can never be a UUID), then a node id.
  """
  @spec resolve_grant(Network.ref(), String.t()) :: {:ok, NodeGrant.t()} | :not_found
  def resolve_grant(%{id: _} = org, ref) when is_binary(ref) do
    by_label =
      NodeGrant
      |> where([grant], grant.organization_id == ^org.id and grant.dns_label == ^ref)
      |> preload(:organization)
      |> Repo.one()

    # The cast id is queried, not the ref: `Ecto.UUID.cast/1` reads any
    # 16-byte string as a raw uuid, and an overlay address can be 16 bytes
    # ("fd06:6e7:0:1::10"). Such a ref names no node and falls through to the
    # address lookup.
    case {by_label, Ecto.UUID.cast(ref)} do
      {%NodeGrant{} = grant, _cast} -> {:ok, grant}
      {nil, {:ok, node_id}} -> by_node_id(org, node_id)
      {nil, :error} -> :not_found
    end
  end

  def resolve_grant(_org, _ref), do: :not_found

  defp by_node_id(%{id: _} = org, node_id) do
    NodeGrant
    |> where([grant], grant.organization_id == ^org.id and grant.node_id == ^node_id)
    |> preload(:organization)
    |> Repo.one()
    |> case do
      %NodeGrant{} = grant -> {:ok, grant}
      nil -> :not_found
    end
  end

  @doc """
  The stored World and config documents for a node, exactly as the head and
  node received them (design §18).

  Reads `world_revisions` and `node_config_revisions` — never `Render`:
  re-rendering would answer what the renderer thinks *now*, which is the
  opposite of the question. `:current` returns each counter's latest; an integer
  returns the World and config revision numbered `revision` (each counter is
  independent, so a config with that number may not exist — its half is `nil`
  then). A World revision that does not exist is
  `{:error, {:no_such_revision, %{node_id:, revision:}}}`.
  """
  @spec world(Network.ref(), Ecto.UUID.t(), :current | pos_integer()) ::
          {:ok, %{world: map() | nil, config: map() | nil}}
          | {:error, {:no_such_revision, map()}}
  def world(%{id: _} = _org, node_id, :current) do
    {:ok,
     %{
       world: revision_map(Store.latest_world(node_id)),
       config: revision_map(Store.latest_config(node_id))
     }}
  end

  def world(%{id: _} = _org, node_id, revision) when is_integer(revision) do
    case fetch_revision(WorldRevision, node_id, revision) do
      nil ->
        {:error, {:no_such_revision, %{node_id: node_id, revision: revision}}}

      world ->
        {:ok,
         %{
           world: revision_map(world),
           config: revision_map(fetch_revision(NodeConfigRevision, node_id, revision))
         }}
    end
  end

  @default_timeline_limit 50

  @doc """
  The overlay ledgers and the network's decisions about places
  (`Sixnet.Overlay.PlaceDecision`) merged into one feed, newest first (design §18).

  `opts[:node]` (a node id) narrows every ledger to that node's own aggregates;
  omitted, the whole organization is in view. `opts[:limit]` (default
  #{@default_timeline_limit}) bounds the feed and `opts[:before]` (a `DateTime`)
  pages backwards through it.

  Ordering is by `occurred_at`, the one timestamp they all carry — a
  merged feed spanning ledgers cannot use any single ledger's `org_seq`, and
  `node_events` has none anyway (it is the one overlay ledger with no
  organization column). Events of one instant in one ledger are told the
  later written first, by `seq` and then by id, and decisions, which have no
  `seq`, by id, so that two reads of the same events tell them in the same order;
  across ledgers they keep the order the
  ledgers are listed in below. Payload bodies are **not** flattened: each entry names
  its ledger, its event id and its subject, and `net_world` / `net_reach` answer
  the detail.

  A subject has the `node_id` of the device it is about and the `name` this
  organization has for that device now, in its own claim. A path is about the
  device it leads to. An enrollment is about the device that joined with it,
  and until one has it has no `node_id`: a person's is named as it was
  labelled, and a machine's or runtime's as that is labelled now. The
  exit and the policy are the organization's: no `node_id`, and its name.

  Under a node filter, what has the organization for its subject and not a node is
  excluded: `org_egress_events`, `network_policy_events` and the two decisions
  about its asking for approval.

  `opts[:platform_nodes]` set to false leaves out the platform's own nodes'
  ledger, which says what its operators did to them and not what happened here.
  Their addresses, services and paths in this organization stay.

  ## What is told of a device itself

  A device is in no organization, and `node_events`, what happened to the device
  itself, names none. An organization is told of those:

    * what happened while the device had a place there, from the `granted` or
      `reactivated` that gave it to the `deactivated` that ended it, both
      included. That is read off the place's own events, and by time, since the
      two ledgers count apart and share no order. The time is the clock's of the
      host that wrote each, so one within the clocks' difference of a place's
      beginning or end can fall on either side of it;
    * the end of the device, `revoked` or `claim_ended`, where a place there ended
      with it. The `deactivated` says so (`:ended_with` of
      `Sixnet.Overlay.Grants.deactivate/4`), whatever the clocks do. One revocation
      is told in each organization it took a place in, and not in one the device
      had left before;
    * its joining, `enrolled` and `claimed`, which come before any place, where the
      enrollment the claim was made by is this organization's and the device has
      had a place here.

  What other ledgers say of the device is the organization's, and told whole. So
  is what it decided about the device, where that gave or ended a place there.

  What a person's keeping their device out ended is told as the end of a
  membership is, and not by them (`Sixnet.Overlay.PlaceAbsence`, "What is told of
  one").
  """
  @spec timeline(Network.ref(), keyword()) :: [map()]
  def timeline(%{id: _} = org, opts \\ []) do
    q_opts = %{
      limit: Keyword.get(opts, :limit, @default_timeline_limit),
      before: Keyword.get(opts, :before),
      node: Keyword.get(opts, :node),
      platform_nodes: Keyword.get(opts, :platform_nodes, true)
    }

    [
      enrollment_entries(org, q_opts),
      node_entries(org, q_opts),
      node_grant_entries(org, q_opts),
      node_service_entries(org, q_opts),
      reach_grant_entries(org, q_opts),
      org_egress_entries(org, q_opts),
      network_policy_entries(org, q_opts),
      place_decision_entries(org, q_opts)
    ]
    |> Enum.concat()
    |> Enum.sort_by(& &1.at, {:desc, DateTime})
    |> Enum.take(q_opts.limit)
    |> about_devices(org)
  end

  # The device each subject is about, looked up once for the entries that are
  # told and not for each ledger's page of them.
  defp about_devices(entries, org) do
    ids = Enum.group_by(entries, & &1.subject.kind, & &1.subject.id)

    devices =
      for {kind, ids} <- ids, {id, device} <- devices_of(kind, Enum.uniq(ids)), into: %{} do
        {{kind, id}, device}
      end

    names =
      devices
      |> Enum.flat_map(fn {_subject, {node_id, _label}} -> List.wrap(node_id) end)
      |> NodeClaims.names_in(org.id)

    Enum.map(entries, fn %{subject: subject} = entry ->
      {node_id, label} = Map.get(devices, {subject.kind, subject.id}, {nil, nil})
      name = Map.get(names, node_id) || label
      %{entry | subject: Map.merge(%{node_id: node_id, name: name}, subject)}
    end)
  end

  # `{node_id, label}` by the subject's id.
  defp devices_of(:node, ids), do: Map.new(ids, &{&1, {&1, nil}})

  defp devices_of(:node_grant, ids) do
    Repo.all(from(grant in NodeGrant, where: grant.id in ^ids, select: {grant.id, grant.node_id}))
    |> Map.new(fn {id, node_id} -> {id, {node_id, nil}} end)
  end

  defp devices_of(:node_service, ids) do
    from(service in NodeService, where: service.id in ^ids, select: {service.id, service.node_id})
    |> Repo.all()
    |> Map.new(fn {id, node_id} -> {id, {node_id, nil}} end)
  end

  defp devices_of(:reach_grant, ids) do
    from(reach in ReachGrant,
      join: service in assoc(reach, :service),
      where: reach.id in ^ids,
      select: {reach.id, service.node_id}
    )
    |> Repo.all()
    |> Map.new(fn {id, node_id} -> {id, {node_id, nil}} end)
  end

  defp devices_of(:enrollment, ids) do
    from(enrollment in Enrollment,
      left_join: owner in Subject,
      on: owner.id == coalesce(enrollment.machine_id, enrollment.case_runtime_id),
      where: enrollment.id in ^ids,
      select:
        {enrollment.id, {enrollment.node_id, coalesce(enrollment.machine_label, owner.label)}}
    )
    |> Repo.all()
    |> Map.new()
  end

  defp devices_of(:organization, _ids), do: %{}

  defp enrollment_entries(org, %{node: node_id} = q_opts) do
    base = where(EnrollmentEvent, [event], event.organization_id == ^org.id)

    base =
      if node_id do
        ids =
          from(en in Enrollment,
            where: en.organization_id == ^org.id and en.node_id == ^node_id,
            select: en.id
          )

        where(base, [event], event.enrollment_id in subquery(ids))
      else
        base
      end

    base
    |> scope_recent(q_opts)
    |> Repo.all()
    |> Enum.map(&entry(:enrollment_events, &1, %{kind: :enrollment, id: &1.enrollment_id}))
  end

  # Uncompiled (`Sixnet.Repo.uncompiled/1`): several things are asked of each
  # event, so PostgreSQL's estimate grows with their number, and from some
  # thousands on it would compile the statement at every read.
  defp node_entries(org, %{node: node_id} = q_opts) do
    base =
      if node_id do
        where(NodeEvent, [event], event.node_id == ^node_id)
      else
        node_ids =
          from(grant in NodeGrant,
            where: grant.organization_id == ^org.id,
            select: grant.node_id
          )

        where(NodeEvent, [event], event.node_id in subquery(node_ids))
      end

    base
    |> told_to(org.id, q_opts.platform_nodes)
    |> told_here(org.id, node_id)
    |> scope_recent(q_opts)
    |> then(&Repo.uncompiled(fn -> Repo.all(&1) end))
    |> Enum.map(&entry(:node_events, &1, %{kind: :node, id: &1.node_id}))
  end

  defp node_grant_entries(org, %{node: node_id} = q_opts) do
    base = where(NodeGrantEvent, [event], event.organization_id == ^org.id)

    base =
      if node_id do
        ids =
          from(grant in NodeGrant,
            where: grant.organization_id == ^org.id and grant.node_id == ^node_id,
            select: grant.id
          )

        where(base, [event], event.node_grant_id in subquery(ids))
      else
        base
      end

    base
    |> scope_recent(q_opts)
    |> Repo.all()
    |> Enum.map(&entry(:node_grant_events, &1, %{kind: :node_grant, id: &1.node_grant_id}))
  end

  defp node_service_entries(org, %{node: node_id} = q_opts) do
    base = where(NodeServiceEvent, [event], event.organization_id == ^org.id)

    base =
      if node_id do
        ids =
          from(service in NodeService,
            where: service.organization_id == ^org.id and service.node_id == ^node_id,
            select: service.id
          )

        where(base, [event], event.node_service_id in subquery(ids))
      else
        base
      end

    base
    |> scope_recent(q_opts)
    |> Repo.all()
    |> Enum.map(&entry(:node_service_events, &1, %{kind: :node_service, id: &1.node_service_id}))
  end

  defp reach_grant_entries(org, %{node: node_id} = q_opts) do
    base = where(ReachGrantEvent, [event], event.organization_id == ^org.id)

    base =
      if node_id do
        ids =
          from(reach in ReachGrant,
            join: service in NodeService,
            on: service.id == reach.service_id,
            where:
              reach.organization_id == ^org.id and
                (reach.grantee_node_id == ^node_id or service.node_id == ^node_id),
            select: reach.id
          )

        where(base, [event], event.reach_grant_id in subquery(ids))
      else
        base
      end

    base
    |> scope_recent(q_opts)
    |> Repo.all()
    |> Enum.map(&entry(:reach_grant_events, &1, %{kind: :reach_grant, id: &1.reach_grant_id}))
  end

  # The subject is the organization, not a node, so a node filter excludes it.
  defp org_egress_entries(_org, %{node: node_id}) when not is_nil(node_id), do: []

  defp org_egress_entries(org, q_opts) do
    OrgEgressEvent
    |> where([event], event.organization_id == ^org.id)
    |> scope_recent(q_opts)
    |> Repo.all()
    |> Enum.map(
      &entry(:org_egress_events, &1, %{kind: :organization, id: org.id, name: org.name})
    )
  end

  defp network_policy_entries(_org, %{node: node_id}) when not is_nil(node_id), do: []

  defp network_policy_entries(org, q_opts) do
    NetworkPolicyEvent
    |> where([event], event.organization_id == ^org.id)
    |> scope_recent(q_opts)
    |> Repo.all()
    |> Enum.map(
      &entry(:network_policy_events, &1, %{kind: :organization, id: org.id, name: org.name})
    )
  end

  defp place_decision_entries(org, %{node: node_id} = q_opts) do
    base = where(PlaceDecision, [event], event.organization_id == ^org.id)
    base = if node_id, do: where(base, [event], event.node_id == ^node_id), else: base

    base
    |> maybe_before(q_opts.before)
    |> order_by([event], desc: event.occurred_at, desc: event.id)
    |> limit(^q_opts.limit)
    |> Repo.all()
    |> Enum.map(&entry(:place_decisions, &1, decided_about(&1, org)))
  end

  defp decided_about(%PlaceDecision{node_id: nil}, org),
    do: %{kind: :organization, id: org.id, name: org.name}

  defp decided_about(%PlaceDecision{node_id: node_id}, _org), do: %{kind: :node, id: node_id}

  defp entry(ledger, event, subject) do
    %{
      ledger: ledger,
      event_id: event.id,
      type: event.kind,
      at: event.occurred_at,
      subject: subject,
      actor: told_actor(event),
      correlation_id: event.correlation_id,
      causation_id: event.causation_id
    }
  end

  defp told_actor(%{actor_principal: principal} = event) do
    if PlaceAbsence.by_its_person?(principal),
      do: Map.take(Actor.system(:overlay_membership), [:kind, :display]),
      else: %{kind: event.actor_kind, display: actor_display(event)}
  end

  defp actor_display(%{actor_principal: principal, actor_subject_id: subject_id}) do
    case principal do
      %{"display" => display} when is_binary(display) -> display
      %{"email" => email} when is_binary(email) -> email
      %{"name" => name} when is_binary(name) -> name
      _other -> subject_id
    end
  end

  defp scope_recent(query, q_opts) do
    query
    |> maybe_before(q_opts.before)
    |> order_by([event], desc: event.occurred_at, desc: event.seq, desc: event.id)
    |> limit(^q_opts.limit)
  end

  defp maybe_before(query, %DateTime{} = before),
    do: where(query, [event], event.occurred_at < ^before)

  defp maybe_before(query, _before), do: query

  # A node's stream is every tenant's that has had it. One tenant is told what
  # happened while it had the node, and nothing of another's claim. The
  # platform's own nodes are everyone's to see, unless the caller leaves them
  # out.
  defp told_to(events, org_id, platform_nodes?) do
    tenant_id = NodeClaims.tenant_of(org_id)
    platform = Network.platform_id()

    theirs =
      from(claim in NodeClaim,
        left_join: machine in Subject,
        on: machine.id == claim.machine_id,
        where: claim.node_id == parent_as(:event).node_id,
        where:
          fragment("? IS NOT DISTINCT FROM ?", claim.tenant_id, type(^tenant_id, :binary_id)) or
            (^platform_nodes? and machine.organization_id == ^platform),
        where: parent_as(:event).occurred_at >= claim.claimed_at,
        where: is_nil(claim.ended_at) or parent_as(:event).occurred_at <= claim.ended_at
      )

    others =
      from(claim in NodeClaim,
        where: claim.node_id == parent_as(:event).node_id,
        where: fragment("?->>'claim_id' = ?::text", parent_as(:event).payload, claim.id),
        where: fragment("? IS DISTINCT FROM ?", claim.tenant_id, type(^tenant_id, :binary_id))
      )

    from(event in events, as: :event, where: exists(theirs) and not exists(others))
  end

  # Of those, what is this organization's to be told: see `timeline/2`, "What is
  # told of a device itself". The stays are worked out once for the whole read,
  # and each event is held against those of its device.
  defp told_here(events, org_id, node_id) do
    ended_a_stay =
      from(ended in of_its_place(org_id),
        where: ended.kind == "deactivated",
        where:
          fragment("?->>'ended_with'", ended.payload) ==
            fragment(
              "coalesce(?->>'claim_id', ?::text)",
              parent_as(:event).payload,
              parent_as(:event).node_id
            )
      )

    joined_here =
      from(claim in NodeClaim,
        join: enrollment in assoc(claim, :enrollment),
        join: place in NodeGrant,
        on:
          place.node_id == claim.node_id and place.organization_id == enrollment.organization_id,
        where: claim.node_id == parent_as(:event).node_id,
        where: claim.claimed_at == parent_as(:event).occurred_at,
        where: enrollment.organization_id == ^org_id
      )

    from([event: event] in events,
      left_join: stays in subquery(stays(org_id, node_id)),
      on: stays.node_id == event.node_id,
      where:
        fragment("coalesce(? @> ?, false)", stays.during, event.occurred_at) or
          (event.kind in ["revoked", "claim_ended"] and exists(ended_a_stay)) or
          (event.kind in ["enrolled", "claimed"] and exists(joined_here))
    )
  end

  # When each device that has, or had, a place there was in it, as one
  # `tsmultirange`; of the one device where `node_id` names it. A stay runs from
  # the event that gave the place to the first, by time, of the ends that were
  # written after it, both included. An end that a clock behind the other's wrote
  # can be before the beginning, and then there is no time in the stay.
  defp stays(org_id, node_id) do
    places = where(NodeGrant, [place], place.organization_id == ^org_id)
    places = if node_id, do: where(places, [place], place.node_id == ^node_id), else: places

    # Read from the place's last event back, so that the ends seen by then are
    # those written after.
    events =
      from(event in NodeGrantEvent,
        join: place in subquery(places),
        on: place.id == event.node_grant_id,
        where: event.kind in ["granted", "reactivated", "deactivated"],
        windows: [later: [partition_by: event.node_grant_id, order_by: [desc: event.seq]]],
        select: %{
          node_id: place.node_id,
          kind: event.kind,
          began: event.occurred_at,
          ended: event.occurred_at |> min() |> filter(event.kind == "deactivated") |> over(:later)
        }
      )

    from(stay in subquery(events),
      where: stay.kind != "deactivated" and (is_nil(stay.ended) or stay.began <= stay.ended),
      group_by: stay.node_id,
      select: %{
        node_id: stay.node_id,
        during: fragment("range_agg(tsrange(?, ?, '[]'))", stay.began, stay.ended)
      }
    )
  end

  # The events of the place that the device of `:event` has, or had, there.
  defp of_its_place(org_id) do
    from(event in NodeGrantEvent,
      join: place in NodeGrant,
      on: place.id == event.node_grant_id,
      where: place.node_id == parent_as(:event).node_id,
      where: place.organization_id == ^org_id
    )
  end

  @default_changes_limit 100
  @max_changes_limit 500

  @doc """
  The render outbox after `since`, for the nodes this organization holds a grant
  over, in `seq` order.

  Walks `overlay_changes` — the same commit-ordered stream the head follows
  (master §2.3) — narrowed to the org's own nodes. `limit` defaults to
  #{@default_changes_limit} and is capped at #{@max_changes_limit}. Returns
  `%{changes:, next_cursor:, compaction_horizon:}`; `next_cursor` is the last
  seq walked (or `since` when the page is empty) and `compaction_horizon` is the
  oldest seq the stream still holds.

  A `since` below the horizon is `{:error, {:below_compaction_horizon,
  %{horizon:}}}` — the 410 the head gets (master §2.3), so an agent walking the
  stream full-refreshes rather than silently skipping the rows compaction
  removed.
  """
  @spec changes(Network.ref(), non_neg_integer(), pos_integer() | nil) ::
          {:ok, map()} | {:error, {:below_compaction_horizon, map()}}
  def changes(%{id: _} = org, since, limit)
      when is_integer(since) and since >= 0 do
    horizon = Store.horizon()

    if not is_nil(horizon) and since < horizon - 1 do
      {:error, {:below_compaction_horizon, %{horizon: horizon}}}
    else
      changes = org_changes(org.id, since, clamp_changes_limit(limit))

      {:ok,
       %{
         changes: Enum.map(changes, &change_row/1),
         next_cursor: next_cursor(changes, since),
         compaction_horizon: horizon
       }}
    end
  end

  defp org_changes(org_id, since, limit) do
    node_ids =
      from(grant in NodeGrant,
        where: grant.organization_id == ^org_id,
        select: grant.node_id
      )

    Change
    |> where([change], change.seq > ^since)
    |> where([change], change.node_id in subquery(node_ids))
    |> order_by([change], change.seq)
    |> limit(^limit)
    |> Repo.all()
  end

  defp change_row(%Change{} = change) do
    %{
      seq: change.seq,
      node_id: change.node_id,
      world_revision: change.world_revision,
      at: change.at
    }
  end

  defp next_cursor([], since), do: since
  defp next_cursor(changes, _since), do: List.last(changes).seq

  defp clamp_changes_limit(nil), do: @default_changes_limit

  defp clamp_changes_limit(limit) when is_integer(limit) and limit > @max_changes_limit,
    do: @max_changes_limit

  defp clamp_changes_limit(limit) when is_integer(limit) and limit >= 1, do: limit
  defp clamp_changes_limit(_limit), do: @default_changes_limit

  defp fetch_revision(schema, node_id, revision) do
    schema
    |> where([row], row.node_id == ^node_id and row.revision == ^revision)
    |> Repo.one()
  end

  defp revision_map(nil), do: nil

  defp revision_map(revision) do
    %{
      revision: revision.revision,
      renderer_version: revision.renderer_version,
      rendered: revision.rendered,
      at: revision.at
    }
  end

  defp version(%NodePresence{version: version}), do: version
  defp version(nil), do: nil

  defp capver(%NodePresence{capver: capver}), do: capver
  defp capver(nil), do: nil

  defp presence_map(nil), do: %{path: :offline, last_seen_at: nil}

  defp presence_map(%NodePresence{relayed: true} = presence),
    do: %{path: :relayed, last_seen_at: presence.last_seen_at}

  defp presence_map(%NodePresence{} = presence),
    do: %{path: :direct, last_seen_at: presence.last_seen_at}

  defp presences_by_node([]), do: %{}

  defp presences_by_node(node_ids) do
    NodePresence
    |> where([presence], presence.node_id in ^node_ids)
    |> Repo.all()
    |> Map.new(&{&1.node_id, &1})
  end

  defp services_by_node(_org_id, []), do: %{}

  defp services_by_node(org_id, node_ids) do
    NodeService
    |> where([service], service.organization_id == ^org_id and service.node_id in ^node_ids)
    |> where([service], service.status != :removed)
    |> order_by([service], asc: service.port)
    |> Repo.all()
    |> Enum.group_by(& &1.node_id, &service_map/1)
  end

  defp service_map(%NodeService{} = service) do
    %{id: service.id, kind: service.kind, port: service.port, state: service.status}
  end

  @doc """
  The owner of one node, as a list of machines shows it. Of the node as
  `Sixnet.Overlay.NodeClaims` gave it, so it is that tenant's owner.
  """
  @spec owner(Node.t()) :: %{kind: atom(), id: Ecto.UUID.t() | nil, name: String.t() | nil}
  def owner(%Node{id: id} = node), do: [node] |> owners_by_node() |> Map.fetch!(id)

  # One owner map per node id, resolving the three ownerships in three batched
  # reads rather than one per node.
  defp owners_by_node(nodes) do
    machines = load_by_id(Subject, for(n <- nodes, n.machine_id, do: n.machine_id))
    users = load_by_id(Subject, for(n <- nodes, n.user_id, do: n.user_id))
    runtimes = load_by_id(Subject, for(n <- nodes, n.case_runtime_id, do: n.case_runtime_id))

    Map.new(nodes, fn node -> {node.id, owner_of(node, machines, users, runtimes)} end)
  end

  defp owner_of(%{machine_id: id} = _node, machines, _users, _runtimes) when not is_nil(id) do
    %{kind: :machine, id: id, name: owner_name(Map.get(machines, id), :label)}
  end

  defp owner_of(%{user_id: id} = _node, _machines, users, _runtimes) when not is_nil(id) do
    %{kind: :user, id: id, name: owner_name(Map.get(users, id), :label)}
  end

  defp owner_of(%{case_runtime_id: id} = _node, _machines, _users, runtimes)
       when not is_nil(id) do
    %{kind: :case_runtime, id: id, name: owner_name(Map.get(runtimes, id), :label)}
  end

  defp owner_of(_unclaimed, _machines, _users, _runtimes), do: %{kind: nil, id: nil, name: nil}

  defp owner_name(nil, _field), do: nil
  defp owner_name(record, field), do: Map.get(record, field)

  defp load_by_id(_schema, []), do: %{}

  defp load_by_id(schema, ids) do
    schema
    |> where([row], row.id in ^Enum.uniq(ids))
    |> Repo.all()
    |> Map.new(&{&1.id, &1})
  end
end
