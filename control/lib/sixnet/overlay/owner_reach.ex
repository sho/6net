defmodule Sixnet.Overlay.OwnerReach do
  @moduledoc """
  A person's machines reach each other's approved `api` and `ssh` services,
  and nothing else: the rule, derived.

  Within one organization, every active node a person owns may reach every
  approved service of `kinds/0` on that person's other active nodes, each end
  holding an active grant there. Nothing else follows from owning two
  machines: not a teammate's machine, not a server, not the platform's
  gateway into `ssh` or `desk`, whose `reach` in `Sixnet.Overlay.Kinds` is
  the owner's alone (`Sixnet.Overlay.Grants.derive_platform_defaults/3`
  gives the gateway a path to the kinds of `Kinds.for_gateway/0` only, though
  it reaches every node's own `api`), and not the other direction unless the
  other machine serves too. `desk` is the Desk core's door for the phone app,
  and is as private as `ssh`.

  The rule is rows, with basis `same_owner`, rather than a rule inside the
  renderer, because the renderer draws no implicit edges
  (`Sixnet.Overlay.ReachGrants`, invariant 2): every path it draws is a
  persisted grant with a basis, a causation and a reference, so an operator can
  ask why a path exists and be answered from the row. The causation is the
  event that made the path derivable, and there are exactly two:
  `for_service/3` runs when such a service is approved
  (`Sixnet.Overlay.Services.approve/3`), and `for_grant/3` when one of the
  person's machines gains or regains its place in the organization
  (`Sixnet.Overlay.Grants`' `granted` and `reactivated`).

  Withdrawal is not this module's job. A `same_owner` path is bounded by the
  service and by both machines' grants, and each of those already withdraws
  every path hanging off it in its own transaction: `Services.remove/3`,
  `Grants.deactivate/3` and `Nodes.revoke/3`. A rejoin reopens a path on its
  original stream, through the idempotent core of
  `Sixnet.Overlay.ReachGrants.grant_same_owner/4`.

  Each end's place there must be the machine's own. One that is there by a
  link (`NodeGrant.link_id`) is given no path there and takes no service there
  (docs/policy.md, "Links between organisations"), so it is neither end of a
  path derived here, even beside its owner's own machines in that
  organization.

  ## Locks

  Both functions read across two ledgers — the grants of the person's other
  machines, and the services on them — and then open paths. They take the
  `node_service_events` org lock before they read, and that one lock is what
  closes the race between them: an approval holds it from its `approved`
  append onward, and a grant placement takes it before it derives, so a
  service approved while a sibling is being granted is seen by whichever of
  the two commits second. The paths are opened under the `reach_grant_events`
  org lock, after it, which is `Sixnet.Overlay`'s order.
  """

  import Ecto.Query

  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Kinds
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaims
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.NodeServiceEvent
  alias Sixnet.Overlay.ReachGrant
  alias Sixnet.Overlay.ReachGrants
  alias Sixnet.Overlay.Services
  alias Sixnet.AfterCommit
  alias Sixnet.Repo

  @doc """
  The kinds a person's other machines reach: every kind a person may declare
  on their own machine (`Sixnet.Overlay.Services.user_kinds/0`), so the
  two cannot drift. ssh was the proof of concept; refused reach opens `api`
  too.
  """
  @spec kinds() :: [atom()]
  def kinds, do: Services.user_kinds()

  @doc """
  An approved service on a person's machine: a path to it from every other
  active machine of the same person that holds an active grant in the
  service's organization.

  `:causation_id` in `opts` is the `approved` that made the paths derivable.
  Returns the paths it opened or reopened; one already open is left alone and
  not returned, so `{:ok, []}` answers both "already done" and "nothing to
  derive" — a service of another kind, one that is not approved, one on a
  machine or case node, or one whose host or host's grant is no longer active.
  """
  @spec for_service(term(), NodeService.t(), keyword()) ::
          {:ok, [ReachGrant.t()]} | {:error, term()}
  def for_service(actor, %NodeService{id: service_id, organization_id: org_id}, opts) do
    AfterCommit.transact(fn ->
      with :ok <- Grants.lock_org(NodeServiceEvent, org_id) do
        service = Repo.get!(NodeService, service_id)

        service
        |> siblings_of_host()
        |> Enum.map(fn {grantee_node_id, owner_id} -> {grantee_node_id, service, owner_id} end)
        |> open_each(actor, opts)
      end
    end)
  end

  @doc """
  A person's machine's active grant: a path from that machine to every approved
  service of `kinds/0` on the same person's other active machines, in the
  grant's organization.

  `:causation_id` in `opts` is the `granted` or `reactivated` that made the
  paths derivable. Returns what `for_service/3` returns, and `{:ok, []}` for a
  grant that is not active, a node that is not active, or a node that is not a
  person's.
  """
  @spec for_grant(term(), NodeGrant.t(), keyword()) :: {:ok, [ReachGrant.t()]} | {:error, term()}
  def for_grant(actor, %NodeGrant{id: grant_id, organization_id: org_id}, opts) do
    AfterCommit.transact(fn ->
      with :ok <- Grants.lock_org(NodeServiceEvent, org_id) do
        grant_id
        |> person_node_with_active_grant()
        |> services_on_siblings()
        |> open_each(actor, opts)
      end
    end)
  end

  # Every other active node of the host's owner with an active grant in the
  # service's organization, as `{grantee_node_id, owner_id}`. Empty unless the
  # service is an approved one of `kinds/0` on a person's active node whose own
  # grant here is active: the joins say the rest, so a host failing any of them
  # simply matches nothing.
  defp siblings_of_host(%NodeService{status: :approved} = service) do
    if for_owners_devices?(service), do: Repo.all(siblings_query(service)), else: []
  end

  defp siblings_of_host(%NodeService{}), do: []

  # One of `kinds/0`; or a service of a kind with no row in
  # `Sixnet.Overlay.Kinds` whose own `reach` lets other nodes in, which a
  # person's other devices are. `Kinds.where_for_owners_devices/1` asks the
  # same of a query.
  defp for_owners_devices?(%NodeService{kind: kind} = service),
    do: kind in kinds() or (not Kinds.known?(kind) and Kinds.for_others?(service))

  defp siblings_query(%NodeService{} = service) do
    owned = NodeClaims.live_in(service.organization_id)

    from(host in Node,
      join: host_claim in subquery(owned),
      on: host_claim.node_id == host.id,
      join: host_grant in NodeGrant,
      on: host_grant.node_id == host.id,
      join: grantee_claim in subquery(owned),
      on: grantee_claim.user_id == host_claim.user_id and grantee_claim.node_id != host.id,
      join: grantee in Node,
      on: grantee.id == grantee_claim.node_id,
      join: grantee_grant in NodeGrant,
      on: grantee_grant.node_id == grantee.id,
      where: host.id == ^service.node_id,
      where: not is_nil(host_claim.user_id),
      where: host.status == :active and grantee.status == :active,
      where: host_grant.organization_id == ^service.organization_id,
      where: grantee_grant.organization_id == ^service.organization_id,
      where: host_grant.status == :active and grantee_grant.status == :active,
      # Neither place a link's: see the moduledoc.
      where: is_nil(host_grant.link_id) and is_nil(grantee_grant.link_id),
      # Insertion order, the id breaking a tie, so a failure partway through
      # is reproducible rather than a property of the scan.
      order_by: [asc: grantee.inserted_at, asc: grantee.id],
      select: {grantee.id, host_claim.user_id}
    )
  end

  # The grant's node, when it is a person's active node and the grant (read
  # fresh, not from the caller's struct) is still active and the node's own.
  # `nil` otherwise.
  defp person_node_with_active_grant(grant_id) do
    with %NodeGrant{status: :active, link_id: nil, organization_id: org_id} = grant <-
           Repo.get(NodeGrant, grant_id),
         %Node{status: :active, user_id: owner_id} = node when is_binary(owner_id) <-
           Node |> Repo.get!(grant.node_id) |> NodeClaims.seen_in(org_id) do
      {node, org_id}
    else
      _not_a_persons -> nil
    end
  end

  # Every approved service of `kinds/0` on the person's other active nodes whose
  # grant in this organization is active, as `{grantee_node_id, service,
  # owner_id}`.
  defp services_on_siblings(nil), do: []

  defp services_on_siblings({%Node{id: node_id, user_id: owner_id}, org_id}) do
    Repo.all(
      from(service in NodeService,
        join: host in Node,
        on: host.id == service.node_id,
        join: host_claim in subquery(NodeClaims.live_in(org_id)),
        on: host_claim.node_id == host.id,
        join: host_grant in NodeGrant,
        on:
          host_grant.node_id == host.id and host_grant.organization_id == service.organization_id,
        where: service.organization_id == ^org_id,
        where: service.status == :approved,
        where: ^Kinds.where_for_owners_devices(kinds()),
        where: host_claim.user_id == ^owner_id and host.id != ^node_id,
        where: host.status == :active and host_grant.status == :active,
        where: is_nil(host_grant.link_id),
        order_by: [asc: host.inserted_at, asc: host.id, asc: service.port, asc: service.id]
      )
    )
    |> Enum.map(&{node_id, &1, owner_id})
  end

  defp open_each(paths, actor, opts) do
    paths
    |> Enum.reduce_while({:ok, []}, fn {grantee_node_id, service, owner_id}, {:ok, opened} ->
      case ReachGrants.grant_same_owner(
             actor,
             grantee_node_id,
             service,
             Keyword.put(Keyword.take(opts, [:causation_id]), :owner_id, owner_id)
           ) do
        {:ok, :exists} -> {:cont, {:ok, opened}}
        {:ok, reach} -> {:cont, {:ok, [reach | opened]}}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
    |> case do
      {:ok, opened} -> {:ok, Enum.reverse(opened)}
      {:error, error} -> {:error, error}
    end
  end
end
