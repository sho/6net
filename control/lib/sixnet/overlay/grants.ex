defmodule Sixnet.Overlay.Grants do
  @moduledoc """
  The only writer of `node_grants` and `node_grant_slots`.

  A grant is a node's place in one organization. Every entry point appends to
  `node_grant_events` and lets the ledger's projection write the row. Nothing
  here updates a projection column directly: a repair is
  `mix ledger.rebuild --ledger overlay_node_grants`, never an `UPDATE`.
  `put_names_right/1` says why it has the one exception.

  ## Host index allocation

  Sequential from 1 under the organization's advisory lock, taken through
  `Sixnet.Ledger.lock_now/4` so it is the ledger's own org lock and not a
  second one — two locks for one aggregate is two lock orders, and two lock
  orders is a deadlock waiting for load. The `max(host_index)` that decides the
  next slot is read under that lock, which is the whole of the concurrency
  story: two nodes granted at once serialize, and at our volumes that is free.

  **Slots are never recycled.** A deactivated grant keeps its host index
  forever, so an address never names two nodes in any log or filter (design
  §2) — and so does a grant whose node has been deleted, which is why the
  high-water mark is read from `Sixnet.Overlay.Grants.Slot` and not from
  `node_grants`. That table cascades away with its node; the slot table does
  not.

  The space is 32 bits wide (`Sixnet.Overlay.Prefix.max_host_index/0`): four
  billion lifetime nodes per organization, and an organization that spends them
  all gets `{:error, :host_space_exhausted}` rather than a second node on an
  address that is already in a filter somewhere.

  ## Lock order

  The global `overlay:prefix` lock first, then the ledger's per-org lock. So
  `grant/3` calls `Sixnet.Overlay.Prefix.ensure/1` **before** it opens the
  ledger's transaction, never inside it: one installation-wide lock taken
  underneath one of thousands of per-org locks is an inversion waiting for a
  writer that orders them the other way round. `address/1` takes neither — it
  reads.

  ## The address is not stored

  It is the organization's `/80` plus the grant's host index, rendered on
  demand by `address/1` out of `Sixnet.Overlay.Prefix`. An org's prefix and
  a node's address cannot disagree when only one of them is written down.

  ## The label is minted once

  `dns_label` is the node's name as it stood at grant time, slugified and made
  unique within the organization. **A rename does not relabel**: `renamed` is
  an event on the node's own stream, and this stream never hears it.

  A place that changes hands is one exception, because its name says whose
  it is: a link's is `<name>.<provider-slug>`, with the slug exactly as the
  provider has it (`NodeGrant.provider_part/1`), and the device's own `<name>`.
  One that passes to a link of another provider's has that provider's slug in
  its name, from the same event. One that passes to another link of the same
  provider's keeps its name.

  A name a device has had as its own in an organization is not given to another
  device there, and the device has it again when its place is its own again. The
  place's events are what say it had it. A name that a `relabeled` took from the
  place is no longer one of its own.

  The other exception is a place whose events give it a name that another
  device's place shows. It is given a new one, `<name>-2` or the next number that
  is free, by a `relabeled` of its own: at the next write to the place
  (`renamed_first/3`), or by `Sixnet.Release.misnamed_places/1`.

  No segment of a label given here is longer than 63 characters, its number
  included. A longer first segment is cut before the number, and the provider's
  slug at the end never is. A label written before is as it was until the place
  is next given one.

  ## A place is its device's own or a link's, and may change hands

  A device has one row in an organization, whichever way it came to be there:
  in its own right, or by a link (`NodeGrant.link_id`). A person's device is
  there in its own right while the person is a live member. While they are not,
  it is there by a link that is active and whose export names it. Otherwise it
  has no place there.

  So a place moves from the one to the other as a membership begins or ends,
  and `hand_over/5` is the one thing that moves it: the place ends with every
  service and path that rested on it, and is brought back as the other's, on
  the same host index, in one transaction. Nothing opened under one standing
  is alive under the other. `ensure/4` hands a link's place to its device's
  owner, and `ensure_link_guest/5` hands an ended one of the device's own to a
  link; both read the membership under the person's lock
  (`Sixnet.Overlay.UserGrants.lock/1`).

  A machine's or a runtime's device has no membership, and its place does not
  change hands.

  ## The platform's own edges

  `derive_platform_defaults/3` materialises design §8's three platform paths as
  `reach_grants` rows. It lives here because a grant is what they hang off:
  each one is an edge between the gateway and a node's place in one
  organization, and both ends of any path need a grant. `grant/3` calls it, and
  so does `Sixnet.Overlay.Services.approve/3` — which is the only moment the
  second and third edges can appear, since a service cannot exist before its
  node holds the grant this derives from.
  """

  import Ecto.Query

  alias Sixnet.Subjects.Subject
  alias Sixnet.Actor
  alias Sixnet.Overlay.DeviceApproval
  alias Sixnet.Overlay.Network
  alias Sixnet.Slug
  alias Sixnet.Ledger
  alias Sixnet.Overlay.Grants.Slot
  alias Sixnet.Overlay.Kinds
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaim
  alias Sixnet.Overlay.NodeClaims
  alias Sixnet.Overlay.NodeEvent
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeGrantEvent
  alias Sixnet.Overlay.NodeGrantReducer
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.NetworkPolicyEvent
  alias Sixnet.Overlay.NodeServiceEvent
  alias Sixnet.Overlay.OrgEgress
  alias Sixnet.Overlay.OrgEgressEvent
  alias Sixnet.Overlay.OrgLink
  alias Sixnet.Overlay.OrgLinks
  alias Sixnet.Overlay.OwnerReach
  alias Sixnet.Overlay.PlaceAbsence
  alias Sixnet.Overlay.PlaceDecision
  alias Sixnet.Overlay.PlaceStanding
  alias Sixnet.Overlay.Policies
  alias Sixnet.Overlay.Policy.Validator
  alias Sixnet.Overlay.Prefix
  alias Sixnet.Overlay.ReachGrant
  alias Sixnet.Overlay.ReachGrantEvent
  alias Sixnet.Overlay.ReachGrants
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Overlay.ResourceChanges
  alias Sixnet.Overlay.Services
  alias Sixnet.Overlay.UserGrants
  alias Sixnet.Subjects
  alias Sixnet.AfterCommit
  alias Sixnet.Repo

  # The one order this context's organization-scoped ledgers take their org
  # locks in — `Sixnet.Overlay`'s moduledoc says why it is this order and
  # what breaks without it. `deactivate/3` takes all five up front; every other
  # writer here reaches them in this order anyway.
  # The most characters one segment of a DNS name may have.
  @max_segment 63

  @lock_order [
    NodeGrantEvent,
    NodeServiceEvent,
    ReachGrantEvent,
    OrgEgressEvent,
    NetworkPolicyEvent
  ]

  @doc """
  The organizations in which a node currently holds an active grant, by id. A
  change to a node is announced to them one after another, in this order.
  """
  @spec active_organization_ids(Ecto.UUID.t()) :: [Ecto.UUID.t()]
  def active_organization_ids(node_id) do
    Repo.all(
      from(grant in NodeGrant,
        where: grant.node_id == ^node_id and grant.status == :active,
        order_by: grant.organization_id,
        select: grant.organization_id
      )
    )
  end

  @doc "`active_organization_ids/1`, of one tenant's organizations."
  @spec active_organization_ids(Ecto.UUID.t(), Ecto.UUID.t()) :: [Ecto.UUID.t()]
  def active_organization_ids(node_id, tenant_id) do
    Repo.all(
      from(grant in NodeGrant,
        join: network in Network,
        on: network.id == grant.organization_id,
        where: grant.node_id == ^node_id and grant.status == :active,
        where: network.tenant_id == ^tenant_id,
        order_by: grant.organization_id,
        select: grant.organization_id
      )
    )
  end

  @doc """
  Gives a node an address in an organization, and returns the row the
  projection wrote.

  The organization is explicit rather than the scope's, because that is the
  fact being written: a laptop is granted into every organization its owner
  belongs to, one grant at a time.

  A node that already holds a grant here is `{:error, changeset}` on the
  `(node_id, organization_id)` unique index — one node, one address, one
  organization.

  A node that is not `:active` gets no address anywhere:
  `{:error, :node_not_active}`. Revocation is terminal and terminal everywhere
  (`Sixnet.Overlay.Nodes.revoke/3`), so an organization that has never seen
  this node must refuse it too — otherwise a seized laptop re-enters the
  network through the one tenant that had no reason to know. A live node the
  organization's tenant has no claim on is `{:error, :node_not_claimed}`: it is
  somebody else's device (`Sixnet.Overlay.NodeClaims`), and one its person keeps
  out of the organization is `{:error, :absent}`. Read from the row
  rather than from the struct the caller is holding, which may have been
  enrolled long enough ago to be wrong.
  """
  @spec grant(term(), Node.t(), Network.ref()) :: {:ok, NodeGrant.t()} | {:error, term()}
  def grant(actor, %Node{} = node, %{id: org_id} = organization) do
    grant_id = UUIDv7.generate()

    # Outside the transaction below, and that is the lock order: see the
    # moduledoc. An organization is addressed once and every later grant finds
    # the prefix already there.
    with :ok <- node_active(node.id),
         {:ok, _prefix} <- Prefix.ensure(organization) do
      AfterCommit.transact(fn ->
        # Org locks precede the node lock, as in ensure/4. Recheck liveness
        # after waiting: a revoke may have committed since the initial read.
        # The unique index still supplies the strict duplicate refusal.
        with :ok <-
               Ledger.lock_now(NodeGrantEvent.ledger_spec(), grant_id, Repo,
                 organization_id: org_id
               ),
             :ok <- lock_org(NodeServiceEvent, org_id),
             :ok <- lock_org(ReachGrantEvent, org_id),
             :ok <- Ledger.lock_now(NodeEvent.ledger_spec(), node.id, Repo),
             :ok <- node_active(node.id),
             %Node{status: :active} = node <-
               Node |> Repo.get!(node.id) |> NodeClaims.seen_in(org_id),
             false <- PlaceAbsence.absent?(node.id, org_id),
             {:ok, grant} <- place_grant(actor, grant_id, node, org_id, []) do
          :ok = PlaceStanding.drop(node.id, org_id)
          {:ok, grant}
        else
          true -> {:error, :absent}
          %Node{} -> {:error, :node_not_claimed}
          {:error, reason} -> {:error, reason}
        end
      end)
    end
  end

  @doc """
  The concurrency-safe, idempotent grant the (future) `GrantWorker` runs — a
  `granted` that is safe to retry and safe to race against a revoke.

  `grant/3` is the synchronous door a human decision takes and it is strict:
  a duplicate is `{:error, changeset}` and a non-active node is
  `{:error, :node_not_active}`. `ensure/3` is the async writer's door and its
  contract is the worker's: a node already granted is `{:ok, grant}` (an
  idempotent no-op, no second append and no second slot), a node revoked out
  from under it is `{:error, :obsolete}` (the worker maps that to `:ok` — an
  obsolete job is done, not failed), and a node whose grant here was
  deactivated while the node stayed active is **reactivated**: the same row,
  the same slot, the same label, with a `reactivated` event and its platform
  edges derived afresh (the amendment's 'Several organisations': a membership
  that ends and returns is the same name at the same address). Its tags are
  the claim's they were set under: they return with it under that claim, and
  tags set before the tenant's present claim are cleared as it returns.

  ## The locks, and why all of them before any decision

  `Prefix.ensure/1` runs OUTSIDE the transaction, so the installation-wide
  `overlay:prefix` lock is never taken underneath a per-org lock (the moduledoc
  rule `grant/3` obeys too). Inside, the locks in the canonical order
  (`Sixnet.Overlay`'s moduledoc): `node_grant_events` (org, and this call's
  candidate grant subject) → `node_service_events` (org — pre-acquired because
  `Sixnet.Overlay.OwnerReach.for_grant/3` reads the person's services under
  it) → `reach_grant_events` (org — pre-acquired because both derivations
  append there, and taking either *after* the node's own lock would invert the
  order) → `org_egress_events` and `network_policy_events` (org — for the
  withdrawal of a place that changes hands, as `deactivate/3` has it) →
  `node_events` (the node's subject lock, last).

  All of them are held **before** the node's status is read, so the liveness
  check and the grant append are atomic against a concurrent revoke:
  `node_events` is the one lock a revoker also takes, so a node revoked first is
  `:obsolete` **before** any grant is read or written — no provisional append,
  no rollback, no leaked slot. The status check precedes the existing-grant
  branches, so a provisioned-then-revoked node's retried job is `:obsolete`,
  never a reactivation.

  `:causation_id` in `opts` is stamped on the `granted` event — the enrollment
  `registered` event the worker carries — or on the `reactivated`. The platform
  edges keep their own causation, the event this appends.

  `:owner_id` in `opts` is the person, machine or runtime the caller decided
  this for. A node that is somebody else's in this organization by the time the
  locks are held is `:obsolete`, as is one its tenant has no claim on at all.

  ## A network that asks for approval

  A person's device that it has not let in
  (`Sixnet.Overlay.DeviceApproval.unapproved?/2`)
  is `:obsolete`: no place is made, none is brought back and a link's is not
  taken over. It is asked under the locks, which the setting is written under too.
  `:approved` in `opts` says that somebody decided about this device in this
  network, and is `Sixnet.Overlay.UserGrants.put_place/4`'s alone. A place of its
  own that is active is answered as it stands, whatever the network asks.

  ## A device its person keeps out

  Where a place would be made or brought back for one that is absent from the
  network (`Sixnet.Overlay.PlaceAbsence`), whatever is in `opts`, none is. That it
  would have one is written down (`Sixnet.Overlay.PlaceStanding`) and the answer
  is `{:ok, :absent}`: not an `{:error, _}`, which would take what is written with
  it. It is asked under the locks an absence is written under, and so it is by
  `grant/3`, `{:error, :absent}`, and by `ensure_link_guest/5`.

  A device that the network took out meanwhile is `:obsolete`, and `:approved` is
  what brings it back. A place that is made ends the device's standing. One that
  somebody decided while the device was absent is made here later, by a job: its
  `granted` or `reactivated` is by whoever decided, with the time in its payload as
  `decided_at`, and the decision is told with it (`Sixnet.Overlay.PlaceDecision`).

  ## A place that is a link's

  A place a link made (`NodeGrant.link_id`) is the link's to make and to end:
  `ensure_link_guest/5` and `deactivate_link_guest/4`, for
  `Sixnet.Overlay.OrgLinks`, which follows the provider's exports.

  A person's device whose owner is a live member here is here in its own
  right, and that outranks a link: its place, active or ended, becomes its own
  ("A place is its device's own or a link's" in the moduledoc) and is answered
  as one. The membership is read here, under the person's lock, and not taken
  from the caller: a person who is no member is `:obsolete`, and so is one
  whose lock another transaction has, since that one is changing what this
  would decide by. A caller that means to hand a place over takes
  `Sixnet.Overlay.UserGrants.lock/1` before it takes any organization's lock.

  A machine's or a runtime's device is left as the link has it: a place that
  is active is answered as it stands, and one that has ended is `:obsolete`.
  """
  @spec ensure(term(), Node.t(), Network.ref(), keyword()) ::
          {:ok, NodeGrant.t() | :absent} | {:error, term()}
  def ensure(actor, node, organization, opts \\ [])

  def ensure(actor, %Node{} = node, %{id: org_id} = organization, opts) do
    # Prefix first and outside, exactly as `grant/3` does — see its comment.
    with {:ok, _prefix} <- Prefix.ensure(organization) do
      AfterCommit.transact(fn -> ensure_locking(actor, node.id, org_id, opts) end)
    end
  end

  @doc """
  `ensure/4` for a caller that is in a transaction of its own and goes on
  after `{:error, :obsolete}`: `Sixnet.Overlay.UserGrants`, which ensures a
  person's nodes one organization after another in one transaction.

  The same locks in the same order, the same decision and the same answers.
  What differs is that it opens no transaction frame around them. `ensure/4`
  does, and inside a caller's transaction a frame that answers `{:error, _}`
  marks the whole of it rolled back (`Sixnet.Ledger`, "Transactions"): the
  caller reads `:obsolete`, goes on, and is answered `{:error, :rollback}` at
  its commit, with everything it had written gone. `:obsolete` is decided
  here under the locks and before anything is written, so with no frame there
  is nothing to roll back, and the caller's transaction is as usable after it
  as before.

  Any other `{:error, _}` may come from a write below, which opens frames of
  its own. The caller must end its transaction on one, as it would on
  `ensure/4`'s.

  The organization must have its prefix already, and the pattern says so: a
  prefix is assigned under an installation-wide lock that is never taken
  inside another transaction (the moduledoc).
  """
  @spec ensure_in_transaction(term(), Node.t(), Network.ref(), keyword()) ::
          {:ok, NodeGrant.t() | :absent} | {:error, term()}
  def ensure_in_transaction(
        actor,
        %Node{} = node,
        %{id: org_id, overlay_prefix: %Postgrex.INET{}},
        opts \\ []
      ) do
    if not Repo.in_transaction?() do
      raise ArgumentError,
            "Sixnet.Overlay.Grants.ensure_in_transaction/4 must run inside a " <>
              "transaction; outside one, call ensure/4"
    end

    ensure_locking(actor, node.id, org_id, opts)
  end

  # The canonical locks, in order, before any decision: the grant ledger's
  # (org + this call's candidate subject), the other ledgers' org locks
  # (pre-acquired for the derivations below, and for the withdrawal a place
  # that changes hands makes), then the node's own subject lock last. In the
  # caller's transaction, and with no frame of its own:
  # `ensure_in_transaction/4` says why.
  defp ensure_locking(actor, node_id, org_id, opts) do
    grant_id = UUIDv7.generate()

    with :ok <-
           Ledger.lock_now(NodeGrantEvent.ledger_spec(), grant_id, Repo, organization_id: org_id),
         :ok <- lock_ledgers_in_order(org_id),
         :ok <- Ledger.lock_now(NodeEvent.ledger_spec(), node_id, Repo) do
      ensure_under_locks(actor, grant_id, node_id, org_id, opts)
    end
  end

  # The whole decision, under those locks. The node is RELOADED here, not
  # taken from the caller's struct: the worker loaded it before this transaction,
  # so a concurrent revoke or `Nodes.rename/3` may have committed under the
  # `node_events` lock we now hold. Liveness FIRST — a revoked (or deleted) node
  # is `:obsolete` before any grant branch, so a provisioned-then-revoked node's
  # retry is `:obsolete`, not a reactivation — and the fresh row is what
  # `place_grant/5` mints the `dns_label` from, so the label reflects the name as
  # it stands at grant time (the moduledoc rule) and not a pre-lock snapshot.
  defp ensure_under_locks(actor, grant_id, node_id, org_id, opts) do
    case owned_node(node_id, org_id, opts[:owner_id]) do
      %Node{status: :active} = node ->
        case existing_grant(node_id, org_id) do
          %NodeGrant{status: :active, link_id: nil} = own ->
            {:ok, own}

          place ->
            standing = PlaceStanding.get(node_id, org_id)
            ensure_own_place(actor, grant_id, node, org_id, place, standing, opts)
        end

      _revoked_or_gone ->
        {:error, :obsolete}
    end
  end

  defp ensure_own_place(actor, grant_id, node, org_id, place, standing, opts) do
    approved? = opts[:approved] == true

    cond do
      not approved? and match?(%PlaceStanding{standing: :removed}, standing) ->
        {:error, :obsolete}

      not approved? and DeviceApproval.unapproved?(node.id, org_id) ->
        {:error, :obsolete}

      PlaceAbsence.absent?(node.id, org_id) ->
        :ok = PlaceStanding.put(node.id, org_id, :in, if(approved?, do: actor))
        {:ok, :absent}

      true ->
        at = DateTime.utc_now()
        {actor, payload} = in_whose_name(actor, if(not approved?, do: standing))
        opts = opts |> Keyword.take([:causation_id]) |> Keyword.put(:payload, payload)

        with {:ok, own} <- own_place(actor, grant_id, node, org_id, place, opts) do
          if payload != %{}, do: :ok = let_in_before(actor, node.id, org_id, at)
          :ok = PlaceStanding.drop(node.id, org_id)
          {:ok, own}
        end
    end
  end

  # A place that was decided while its device was kept out is made by a job, later.
  # Its event is by whoever decided, and says when they did.
  defp in_whose_name(actor, standing) do
    case PlaceStanding.decision(standing) do
      {decider, at} -> {decider, %{"decided_at" => DateTime.to_iso8601(at)}}
      nil -> {actor, %{}}
    end
  end

  # The decision is told with the place it gives, as that of any other device is.
  defp let_in_before(decider, node_id, org_id, at) do
    claim = NodeClaims.live_for(node_id, NodeClaims.tenant_of(org_id))
    PlaceDecision.about_device(decider, :let_in, claim, org_id, at)
  end

  defp own_place(actor, grant_id, node, org_id, nil, opts),
    do: place_grant(actor, grant_id, node, org_id, opts)

  defp own_place(actor, _grant_id, _node, _org_id, %NodeGrant{link_id: nil} = ended, opts),
    do: reactivate(actor, ended, opts)

  defp own_place(actor, _grant_id, node, _org_id, %NodeGrant{} = a_links, opts),
    do: take_from_link(actor, a_links, node, opts)

  # A place that is a link's, asked for in the device's own right.
  defp take_from_link(_actor, %NodeGrant{status: status} = place, %Node{user_id: nil}, _opts),
    do: if(status == :active, do: {:ok, place}, else: {:error, :obsolete})

  defp take_from_link(actor, %NodeGrant{organization_id: org_id} = place, %Node{} = node, opts) do
    if UserGrants.member_under_lock?(org_id, node.user_id) do
      own = %{link_id: nil, segments: returning_segments(own_label(place), node)}

      with {:ok, grant, event_id} <- hand_over(actor, place, own, "its owner is a member", opts),
           {:ok, _derived} <- derive_for_grant(actor, grant, event_id) do
        {:ok, grant}
      end
    else
      {:error, :obsolete}
    end
  end

  # Moves a place between its device's own and a link's. The caller holds every
  # one of the organization's ledger locks and has decided, under the person's
  # lock, whose the place is to be.
  #
  # The place ends first, as `deactivate/3` ends any: with it go the services
  # on it, the paths to them and the paths it holds, those left on a place that
  # had ended already among them. Then it is brought back as the other's. The
  # host index, and so the address, is the row's and stays; the label is minted
  # for the new standing, since the old one names the other.
  #
  # Its tags are the owner's and are kept through a time as a link's, when
  # nothing reads them (`NodeGrant.tags/1`). As the device's own place again it
  # has them on the terms of any that comes back (`reactivate/3`).
  #
  # The renders are those of the events: each service and path withdrawn queues
  # its far ends, and the return the device's node, with the organization's
  # others where a policy may name it (`enqueue_after_grant_change/1`).
  #
  # One transaction, so a hand-over that stops part way has not happened.
  defp hand_over(
         actor,
         %NodeGrant{id: grant_id, organization_id: org_id} = place,
         to,
         reason,
         opts
       ) do
    with {:ok, %NodeGrant{status: :inactive}} <- end_place(actor, place, reason) do
      moved = %{
        kind: "reactivated",
        payload:
          with_decision(
            %{
              "link_id" => to.link_id,
              "dns_label" => mint_dns_label(to.segments, org_id, grant_id)
            },
            opts
          )
      }

      opts = Keyword.take(opts, [:causation_id])

      events = if(is_nil(to.link_id), do: clear_tags(place), else: []) ++ [moved]

      with {:ok, appended, grant} <- append_projected(actor, grant_id, org_id, events, opts),
           do: {:ok, grant, List.last(appended).id}
    end
  end

  # The name the place had when it was last the device's own, or nil.
  defp own_label(%NodeGrant{id: grant_id}) do
    from([event, place] in own_labels(),
      where: place.id == ^grant_id,
      order_by: [desc: event.seq],
      limit: 1,
      select: fragment("?->>'dns_label'", event.payload)
    )
    |> Repo.one()
  end

  # The events that gave a place that is a link's, active or ended, a label as
  # its device's own: those that carry one and name no link. Not one that a
  # `relabeled` of the device's own place took from it since: that is another
  # device's, which is to have it again as its own.
  defp own_labels do
    from(event in NodeGrantEvent,
      as: :event,
      join: place in NodeGrant,
      on: place.id == event.node_grant_id and place.organization_id == event.organization_id,
      where: not is_nil(place.link_id),
      where: fragment("?->>'dns_label' IS NOT NULL", event.payload),
      where: fragment("?->>'link_id' IS NULL", event.payload),
      where:
        not exists(
          from(later in NodeGrantEvent,
            where: later.node_grant_id == parent_as(:event).node_grant_id,
            where: later.seq > parent_as(:event).seq and later.kind == "relabeled",
            where: fragment("?->>'link_id' IS NULL", later.payload)
          )
        )
    )
  end

  # The node as this organization's tenant has it: its name is the one the label
  # is minted from. `nil` when it is gone, or is not `owner_id`'s.
  defp owned_node(node_id, org_id, owner_id) do
    with %Node{} = node <- Repo.get(Node, node_id) do
      seen = NodeClaims.seen_in(node, org_id)
      owners = [seen.machine_id, seen.user_id, seen.case_runtime_id]
      if is_nil(owner_id) or owner_id in owners, do: seen
    end
  end

  defp existing_grant(node_id, org_id) do
    Repo.get_by(NodeGrant, node_id: node_id, organization_id: org_id)
  end

  @doc """
  Takes one overlay ledger's ORG lock, and only it, inside the caller's
  transaction.

  For a writer that must hold a ledger's organization lock before it reads, or
  before a lock that comes later in `Sixnet.Overlay`'s order, with no
  subject to name: a path that does not exist yet, a set of services about to
  be read. `event` is the ledger's event schema (`ReachGrantEvent`,
  `NodeServiceEvent`, …). Re-entrant, so a writer below that takes the same
  lock again takes nothing.
  """
  @spec lock_org(module(), Ecto.UUID.t()) :: :ok | {:error, term()}
  def lock_org(event, org_id) do
    spec = event.ledger_spec()

    # `lock_now/4` takes the org lock and then the subject's. There is no
    # subject here, so the subject key is overridden to the org's own, and the
    # second take is that same re-entrant lock rather than a hash for a subject
    # that does not exist.
    Ledger.lock_now(spec, org_id, Repo,
      organization_id: org_id,
      key: spec.org_lock_key.(org_id)
    )
  end

  # The `granted` append shared by both doors: spend the org's next slot, append
  # the `granted` (carrying whatever causation the caller knows — the
  # enrollment's `registered` for `ensure/3`, none for `grant/3`), and derive
  # the paths caused by that `granted`. The caller has already taken the grant
  # ledger's org lock, so the slot read-then-write below is serialized. A node
  # that has an address but cannot reach the mothership is a node nobody can
  # manage, and there is no window in which it is one.
  defp place_grant(actor, grant_id, %Node{} = node, org_id, opts) do
    with {:ok, host_index} <- spend_slot(org_id, node.id) do
      payload = %{
        "node_id" => node.id,
        "organization_id" => org_id,
        "host_index" => host_index,
        "dns_label" => mint_dns_label(own_segments(node.name), org_id)
      }

      with {:ok, appended, grant} <-
             append_projected(
               actor,
               grant_id,
               org_id,
               [%{kind: "granted", payload: with_decision(payload, opts)}],
               Keyword.take(opts, [:causation_id])
             ),
           {:ok, _derived} <- derive_for_grant(actor, grant, List.last(appended).id) do
        {:ok, grant}
      end
    end
  end

  defp with_decision(payload, opts), do: Map.merge(payload, Keyword.get(opts, :payload, %{}))

  # A grant deactivated while its node stayed active — a membership that ended
  # and came back — is the same grant again: the slot was never given up and
  # the label was never freed, so the node returns at the address and under
  # the name it had. The paths `deactivate/3` withdrew are derived afresh,
  # caused by the `reactivated` itself; a reopened path keeps its own stream.
  #
  # Its tags come back with it only under the claim they were set under: a tag
  # is the claim's, and one set before the present claim is cleared, whenever
  # the place ended. That is in the same append, so no reader sees the place
  # active with it.
  defp reactivate(actor, %NodeGrant{id: grant_id, organization_id: org_id} = ended, opts) do
    events = clear_tags(ended) ++ [%{kind: "reactivated", payload: with_decision(%{}, opts)}]
    opts = Keyword.take(opts, [:causation_id])

    # This grant's subject lock is taken here, after `node_events`. Safe: we
    # already hold its org lock, and every holder of that subject lock takes
    # the org lock first, so no one can hold it while waiting on us.
    with {:ok, appended, grant} <- append_projected(actor, grant_id, org_id, events, opts),
         {:ok, _derived} <- derive_for_grant(actor, grant, List.last(appended).id) do
      {:ok, grant}
    end
  end

  # Of a place that is, or is about to be, the device's own.
  # `set_before_the_claim/0` is the question, and the report asks it too
  # (`tagged_under_an_earlier_claim/0`): what one clears the other would list.
  defp clear_tags(%NodeGrant{id: grant_id, tags: tags}) when tags not in [nil, []] do
    earlier? =
      set_before_the_claim()
      |> where([place: place], place.id == ^grant_id)
      |> Repo.exists?()

    if earlier?, do: [%{kind: "tags_set", payload: %{"tags" => []}}], else: []
  end

  defp clear_tags(%NodeGrant{}), do: []

  # The places that carry tags, the last of which were set before the network's
  # tenant made the claim it has on the device now. A link's place may hold
  # some too, from when it was the device's own: they are asked about as it
  # becomes that again.
  #
  # The two times compared are the `occurred_at` of the place's last `tags_set`
  # and the claim's `claimed_at`, which is the `occurred_at` of its `claimed`:
  # each is the clock of the host of this service that wrote the event, so
  # between two hosts the answer is as good as their clocks agree.
  defp set_before_the_claim do
    last_set =
      from(event in NodeGrantEvent,
        where: event.node_grant_id == parent_as(:place).id and event.kind == "tags_set",
        order_by: [desc: event.seq],
        limit: 1,
        select: %{occurred_at: event.occurred_at}
      )

    from(place in NodeGrant,
      as: :place,
      join: network in assoc(place, :organization),
      as: :network,
      join: claim in NodeClaim,
      as: :claim,
      on:
        claim.node_id == place.node_id and is_nil(claim.ended_at) and
          fragment("? IS NOT DISTINCT FROM ?", claim.tenant_id, network.tenant_id),
      inner_lateral_join: set in subquery(last_set),
      on: true,
      where: place.tags != ^[],
      where: set.occurred_at < claim.claimed_at
    )
  end

  # Every path a grant's arrival makes derivable, caused by the `granted` or
  # `reactivated` that arrived: the platform's edges, and — for a person's
  # machine — its paths to the services its owner's other machines serve to it
  # (`Sixnet.Overlay.OwnerReach`). Both
  # callers hold the service and reach ledgers' org locks already, so no
  # derivation takes a lock out of order.
  defp derive_for_grant(actor, %NodeGrant{} = grant, causation_id) do
    with {:ok, defaults} <- derive_platform_defaults(actor, grant, causation_id: causation_id),
         {:ok, owned} <- OwnerReach.for_grant(actor, grant, causation_id: causation_id) do
      {:ok, defaults ++ owned}
    end
  end

  @doc """
  Materialises design §8's platform edges for one node grant, as `reach_grants`
  rows with basis `platform_default`.

  Three edges, and no more:

    * this node → the organization's `gateway` listener, on the port that
      listener declares and no other;
    * the gateway → every **approved** service this node publishes in the org,
      of a kind `Sixnet.Overlay.Kinds.for_gateway/0` names: every kind
      of the nine but `ssh` and `desk`, and no kind this release has no row
      for;
    * the gateway → this node's own `api` service, which is the second edge
      read for one particular kind.

  `ssh` and `desk` are the one exception among the nine to "the gateway
  reaches every approved service". Such a service is a person's machine opened to that person's other
  machines alone (`same_owner`), and nothing inbound reaches a person's
  machine unless they turned it on for that reach (outpost design, decision
  2). They turned it on for their machines, not for the platform.

  They are rows rather than a rule inside the renderer because the renderer has
  no implicit edges: every path it draws is a persisted grant with a basis, a
  causation and an expiry, and the platform's own are not exempt.

  Idempotent — see `Sixnet.Overlay.ReachGrants.grant_default/4` — so calling
  it on every grant and every approval is safe. Returns only the paths it
  actually opened, so `{:ok, []}` is the answer both for "already done" and for
  an organization with **no gateway yet**, which is the ordinary state of a dev
  worktree before S4.

  Neither a grant that is not `:active` nor a node that is not `:active`
  derives anything: the first had its paths withdrawn by `deactivate/3`, the
  second by `Sixnet.Overlay.Nodes.revoke/3`, and re-deriving is not how
  either comes back — a grant comes back through `ensure/4`'s `reactivated`,
  which derives afresh once the grant is active again.

  Nor does a place that is a link's (`NodeGrant.link_id`). A device that is in
  an organization by a link is given no path there and takes no service there
  (docs/policy.md, "Links between organisations"), so it gets no path to the
  gateway and the gateway none to it. The caller that meets one is the
  gateway's approval, which derives every active grant in the organization;
  `ensure/4` brings no such place back. `Sixnet.Overlay.ReachGrants` would
  refuse such a path; a derivation has other paths to open and must not stop
  at one.
  """
  @spec derive_platform_defaults(term(), NodeGrant.t(), keyword()) ::
          {:ok, [ReachGrant.t()]} | {:error, term()}
  def derive_platform_defaults(actor, grant, opts \\ [])

  def derive_platform_defaults(_actor, %NodeGrant{status: status}, _opts) when status != :active,
    do: {:ok, []}

  # A place that is a link's: see the doc above.
  def derive_platform_defaults(_actor, %NodeGrant{link_id: link_id}, _opts)
      when not is_nil(link_id),
      do: {:ok, []}

  def derive_platform_defaults(actor, %NodeGrant{} = grant, opts) do
    AfterCommit.transact(fn ->
      with true <- active_node?(grant.node_id),
           gateway = %NodeService{} <- gateway_service(grant.organization_id) do
        open_each(actor, edges(grant, gateway), opts)
      else
        _no_gateway_or_no_node -> {:ok, []}
      end
    end)
  end

  @doc """
  The default paths to a service that are held by a node that is not the
  organization's gateway: one whose listener there is removed or not approved,
  or that never had one.

  `Sixnet.Overlay.Render` draws none of them ("A default path to a service is
  the gateway's"). These are the ones that nothing else keeps out of a World:
  active, to an approved service that is not a gateway's listener and that
  others may reach, with both ends holding a place in an open organization. An
  end whose claim has lapsed counts as there (`Sixnet.Overlay.ClaimExpiry`):
  the path is not drawn after the renewal either. For
  `Sixnet.Release.policy_platform_machine_report/0`. Reads only.
  """
  @spec default_paths_beside_the_gateway() :: [
          %{
            network: Network.t(),
            node_id: Ecto.UUID.t(),
            service: NodeService.t(),
            from: String.t(),
            to: String.t()
          }
        ]
  def default_paths_beside_the_gateway do
    gateways =
      from(listener in NodeService,
        where: listener.kind == :gateway and listener.status == :approved,
        select: {listener.organization_id, listener.node_id}
      )
      |> Repo.all()
      |> Map.new()

    from(path in ReachGrant,
      join: service in NodeService,
      on: service.id == path.service_id,
      join: network in Network,
      on: network.id == service.organization_id,
      join: holder in NodeGrant,
      on: holder.node_id == path.grantee_node_id and holder.organization_id == network.id,
      join: host in NodeGrant,
      on: host.node_id == service.node_id and host.organization_id == network.id,
      where: path.basis == :platform_default and path.status == :active,
      where: service.status == :approved and service.kind != :gateway,
      where: holder.status == :active and host.status == :active,
      where: is_nil(network.closed_at),
      order_by: [asc: network.id, asc: service.port, asc: path.id],
      select: {network, service, holder, host}
    )
    |> Repo.all()
    |> Enum.reject(fn {network, service, holder, _host} ->
      Map.get(gateways, network.id) == holder.node_id or
        Kinds.reach(service) in [:gateway, :closed]
    end)
    |> Enum.map(fn {network, service, holder, host} ->
      cidr = fn %NodeGrant{host_index: host_index} ->
        %Postgrex.INET{address: address} = Prefix.address(network.overlay_prefix, host_index)
        "#{:inet.ntoa(address)}/128"
      end

      %{
        network: network,
        node_id: holder.node_id,
        service: service,
        from: cidr.(holder),
        to: cidr.(host)
      }
    end)
  end

  # The node's status is read rather than taken off the grant: a grant stays
  # `:active` in an organization the node was never removed from, and a revoked
  # node holds no address anywhere.
  defp active_node?(node_id) do
    Repo.exists?(from(node in Node, where: node.id == ^node_id, where: node.status == :active))
  end

  # The same question where the answer is a refusal rather than "nothing to
  # derive": `grant/3` is a decision somebody took and gets told why it failed,
  # `derive_platform_defaults/3` is a consequence and simply has no work.
  defp node_active(node_id) do
    if active_node?(node_id), do: :ok, else: {:error, :node_not_active}
  end

  @doc """
  The platform gateway in one organization, or `nil` while it has none.

  The approved `gateway` listener declared there. The kind IS the identity — a
  shape (an `api` service on 443) was one anybody could copy, and one the
  gateway lost by moving port.

  `nil` is an ordinary answer and not a failure: an organization gets its
  gateway when S4 stands one up, and until then `derive_platform_defaults/3`
  opens no platform edges and `Sixnet.Overlay.RenderWorker` renders no
  documents. Both read this, which is why it is a door rather than a private
  helper — "which listener is the mothership here" has one answer.
  """
  @spec gateway_service(Ecto.UUID.t()) :: NodeService.t() | nil
  def gateway_service(org_id)

  # The machine join stays as defence in depth. `Sixnet.Overlay.Services.declare/3`
  # already refuses the kind to a node whose machine is not the platform's, so
  # this can only ever narrow a set of one; what it buys is that a row inserted
  # around that door — a bad migration, a hand-written repair — still cannot
  # make a customer's listener the mothership.
  #
  # `status == :approved` is also what makes the gateway's own grant live
  # without a join: `deactivate/3` removes every service a grant carried, so an
  # approved service cannot outlive the grant behind it.
  def gateway_service(org_id) do
    Repo.one(
      from(service in gateway_services(),
        where: service.organization_id == ^org_id,
        # `node_services_one_gateway_per_org` says there is at most one, so the
        # ordering decides nothing today. The id breaks the tie anyway: two rows
        # inserted in the same transaction share an `inserted_at`, and a query
        # that answers differently on two runs is a query nobody can debug.
        order_by: [asc: service.inserted_at, asc: service.id],
        limit: 1
      )
    )
  end

  # Every listener that is some network's gateway. One rule, so that
  # `gateway_service/1` and `networks_without_gateway/0` cannot disagree about
  # a network.
  defp gateway_services do
    machines =
      from(claim in NodeClaims.of_platform_machines(), select: %{node_id: claim.node_id})

    from(service in NodeService,
      join: machine in subquery(machines),
      on: machine.node_id == service.node_id,
      where: service.kind == :gateway,
      where: service.status == :approved
    )
  end

  @doc """
  The open networks in which a node holds a place and there is no gateway, in
  the order of their ids.

  "No gateway" is `gateway_service/1` answering `nil`, which is what a render
  waits for. A place is any node's: a device's, or the gateway's own where a
  placement gave it an address and stopped before its listener was approved.
  For `Sixnet.Overlay.GatewayPlacementWorker`. One query, whatever the number
  of networks.
  """
  @spec networks_without_gateway() :: [Network.t()]
  def networks_without_gateway do
    placed =
      from(grant in NodeGrant,
        where: grant.organization_id == parent_as(:network).id and grant.status == :active
      )

    serving =
      from(service in gateway_services(),
        where: service.organization_id == parent_as(:network).id
      )

    from(network in Network.open(),
      as: :network,
      where: exists(placed) and not exists(serving),
      order_by: network.id
    )
    |> Repo.all()
  end

  @doc """
  Where to dial the organization's gateway: `%{address: , port: }`.

  `gateway_service/1` says WHICH listener is the mothership; this says how to
  reach it, which takes two more rows — the gateway node's grant in this
  organization for the address, and the service itself for the port.

  The grant must be `:active`. A deactivated grant's address is worse than no
  address at all: a node handed one dials it, waits out its exchange timeout and
  restarts, forever, with nothing said. So an inactive grant is
  `{:error, :no_gateway}` — the same answer as an organization that never had
  one, because there is nothing here a caller could reach either way.

  A door rather than a private helper because every caller must agree — the
  device flow's token response hands it to an external server. Two lookups
  drifting apart is how one of them came to ignore `status` (review P2-6).
  """
  @spec gateway_endpoint(Ecto.UUID.t()) ::
          {:ok, %{address: String.t(), port: pos_integer()}} | {:error, :no_gateway}
  def gateway_endpoint(org_id) do
    with %NodeService{node_id: node_id, port: port} <- gateway_service(org_id),
         %NodeGrant{} = grant <-
           Repo.get_by(NodeGrant, node_id: node_id, organization_id: org_id, status: :active),
         {:ok, %Postgrex.INET{address: address}} <- address(grant) do
      {:ok, %{address: address |> :inet.ntoa() |> to_string(), port: port}}
    else
      _unreachable -> {:error, :no_gateway}
    end
  end

  # `{grantee_node_id, service}` for every edge design §8 names, minus the ones
  # that would point a node at itself: the gateway holds a grant like any other
  # node, so deriving ITS defaults would otherwise draw a path from the gateway
  # to its own listener.
  defp edges(%NodeGrant{} = grant, %NodeService{} = gateway) do
    [{grant.node_id, gateway} | Enum.map(published(grant), &{gateway.node_id, &1})]
    |> Enum.reject(fn {grantee_node_id, service} -> grantee_node_id == service.node_id end)
  end

  # Every service this node has approved in this organization — which is the
  # second and third edges at once: a node's own `api` listener is one of them.
  # Only the services the gateway is given a path to (`Sixnet.Overlay.Kinds`),
  # so the owner-only kinds are not here: see `derive_platform_defaults/3`.
  # Named, and not every kind but those, so a kind with no row that carries no
  # `reach` the gateway is in is left out too.
  defp published(%NodeGrant{node_id: node_id, organization_id: org_id}) do
    Repo.all(
      from(service in NodeService,
        where: service.node_id == ^node_id,
        where: service.organization_id == ^org_id,
        where: service.status == :approved,
        where: ^Kinds.where_for_gateway()
      )
    )
  end

  defp open_each(actor, edges, opts) do
    edges
    |> Enum.reduce_while({:ok, []}, fn {grantee_node_id, service}, {:ok, opened} ->
      case ReachGrants.grant_default(actor, grantee_node_id, service, opts) do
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

  # The reason stamped on a case runtime's egress path when the runtime ends.
  # Distinct from a `deactivate/3` withdrawal so an operator reading the row can
  # tell "the case finished" from "the node's grant was pulled".
  @runtime_ended_reason "the case runtime ended"

  @doc """
  The reach grant a starting case runtime earns from its org's egress selection.

  Design §8: there are **no implicit edges**. "The org selected a relay" does
  not by itself open a path — the renderer reads `reach_grants` and nothing
  else — so the path is this row, with basis `org_egress_selection`, a
  `basis_ref` at the selected service, a causation at the `service_selected`
  event that implied it, and an expiry the caller gives (`:expires_at` in
  `opts`, required only once a selection is found). A case that outlives its
  grant loses its exit, which is the correct failure.

  There is **no `expires_at` on `agent_runs`** and no `case_runtimes` table
  (master §6): the design's "expires when the runtime ends" is honoured by
  `withdraw_for_runtime_end/2`, which withdraws the path in the same transaction
  the runtime ends in. `:expires_at` here is the backstop for the runtime that
  never signals its end — a dead VM — and the reach-grant expiry sweeper
  (`Sixnet.Overlay.ReachGrantSweeper`) reaps it. S6, which wires the case
  lifecycle, supplies the runtime's own deadline.

  Idempotent, through `Sixnet.Overlay.ReachGrants.grant_egress_selection/4`:
  a re-derive on a restart finds the live path and appends nothing when it
  already lasts at least as long; a later `:expires_at` extends it on its own
  stream, and a dead one is reopened. Returns the
  live `org_egress_selection` paths the runtime's case nodes hold afterwards, so
  a first derive and an idempotent re-derive answer the same row.

  Returns `{:ok, []}` when the org has selected nothing — not an error: a case
  in an org with no egress simply has no exit, and the relay would refuse it
  anyway (`Sixnet.Overlay.Egress.admit/2` → `not_selected`). The runtime's
  node is resolved through `node → case_runtime_id → agent_runs`, the only
  direction that linkage runs.

  `{:ok, []}` too when the selected relay is on a device that is in the
  organization by a link. Such a device takes no service there (docs/policy.md,
  "Links between organisations") and
  `Sixnet.Overlay.EgressSelection.select_service/3` refuses to select one, but
  a selection made before that rule was enforced still stands as the
  organization made it. `Sixnet.Overlay.ReachGrants` refuses a path to it, and
  a case that starts must not fail for that: it has no exit, as in an
  organization that selected none. A relay stands on a machine's node and
  on no person's (`Sixnet.Overlay.Kinds`), so its place does not change hands
  between this read and the path.
  """
  @spec derive_for_runtime_start(term(), Subject.t(), keyword()) ::
          {:ok, [ReachGrant.t()]} | {:error, term()}
  def derive_for_runtime_start(actor, %Subject{kind: "runtime"} = runtime, opts \\ []) do
    AfterCommit.transact(fn ->
      case selected_egress(runtime.organization_id) do
        nil ->
          {:ok, []}

        {%NodeService{} = service, causation_id} ->
          if there_by_a_link?(service.node_id, service.organization_id) do
            {:ok, []}
          else
            open_for_runtime(actor, runtime, service, causation_id, opts)
          end
      end
    end)
  end

  defp open_for_runtime(actor, runtime, service, causation_id, opts) do
    expires_at = Keyword.fetch!(opts, :expires_at)

    runtime.id
    |> case_node_ids()
    |> Enum.reduce_while({:ok, :opened}, fn node_id, {:ok, :opened} ->
      case ReachGrants.grant_egress_selection(actor, node_id, service,
             expires_at: expires_at,
             causation_id: causation_id
           ) do
        {:ok, _reach} -> {:cont, {:ok, :opened}}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
    |> case do
      {:ok, :opened} -> {:ok, active_egress_grants(runtime.id)}
      {:error, error} -> {:error, error}
    end
  end

  # A node has one place in an organization, its own or a link's, never both.
  defp there_by_a_link?(node_id, org_id) do
    Repo.exists?(
      from(place in NodeGrant,
        where: place.node_id == ^node_id and place.organization_id == ^org_id,
        where: not is_nil(place.link_id)
      )
    )
  end

  @doc """
  Withdraws the egress paths a case runtime holds, in the caller's transaction.

  Design §8 invariant 4 is "synchronously, in the same transaction" — so this
  takes no transaction of its own and is meant to be called from inside the one
  that ends the runtime (S6 wires that). Each `Sixnet.Overlay.ReachGrants.revoke/3`
  appends `revoked` and queues the render that closes the path; a job that
  revoked a moment later would be a moment during which a finished case still
  had an exit.

  Only the runtime's own `org_egress_selection` paths are withdrawn. A case
  node's `platform_default` edges to the gateway are the node's, not the
  runtime's, and go when the node's grant is deactivated
  (`Sixnet.Overlay.Nodes.revoke/3`). Withdrawing on a runtime that holds no
  such path is `{:ok, []}`, not an error.
  """
  @spec withdraw_for_runtime_end(term(), Subject.t()) ::
          {:ok, [ReachGrant.t()]} | {:error, term()}
  def withdraw_for_runtime_end(actor, %Subject{kind: "runtime"} = runtime) do
    runtime.id
    |> active_egress_grants()
    |> Enum.reduce_while({:ok, []}, fn reach, {:ok, revoked} ->
      case ReachGrants.revoke(actor, reach, @runtime_ended_reason) do
        {:ok, reach} -> {:cont, {:ok, [reach | revoked]}}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
    |> case do
      {:ok, revoked} -> {:ok, Enum.reverse(revoked)}
      {:error, error} -> {:error, error}
    end
  end

  # The org's current egress selection as `{service, causation_event_id}`, or
  # `nil` when nothing is selected. The causation is the latest
  # `org_egress_events.service_selected` — the decision currently in effect, and
  # the one whose `selected_service_id` this projection reflects.
  defp selected_egress(org_id) do
    case Repo.get_by(OrgEgress, organization_id: org_id) do
      %OrgEgress{selected_service_id: service_id} when not is_nil(service_id) ->
        {Repo.get!(NodeService, service_id), current_selection_event(org_id)}

      _no_selection ->
        nil
    end
  end

  defp current_selection_event(org_id) do
    Repo.one(
      from(event in OrgEgressEvent,
        where: event.organization_id == ^org_id and event.kind == "service_selected",
        order_by: [desc: event.org_seq],
        limit: 1,
        select: event.id
      )
    )
  end

  # The runtime's case nodes — `node → case_runtime_id → agent_runs` is the only
  # direction the linkage runs (there is no `node_id` on `agent_runs`). Active
  # only: a revoked node holds no address to render a path's `src` from.
  defp case_node_ids(run_id) do
    for node <- NodeClaims.active_nodes(:case_runtime_id, run_id), do: node.id
  end

  # The live egress paths the runtime's case nodes hold — the derivation's
  # result and the withdrawal's subject. Basis `org_egress_selection` only, so
  # the platform's own edges are left to the node's own lifecycle.
  defp active_egress_grants(run_id) do
    node_ids = case_node_ids(run_id)

    Repo.all(
      from(reach in ReachGrant,
        where: reach.grantee_node_id in ^node_ids,
        where: reach.basis == :org_egress_selection,
        where: reach.status == :active
      )
    )
  end

  @doc """
  Ends a grant, keeping its slot — and takes both ends of every path that grant
  was holding up down with it.

  The row stays and so does its host index: the address it named is spent
  forever (design §2). What does not stay is anything the grant was the reason
  for, and there are two halves of that, because a rendered path needs a grant
  at **each** end:

    * the **service** end — a service exists only where its node holds a grant,
      so every service the node published in this tenant is `removed`, which
      withdraws the paths pointing at it;
    * the **grantee** end — a path's `src` is rendered from the grantee's
      address in this organization, and a deactivated grant leaves no address
      to render, so every path the node holds here as grantee is `revoked`.

  Both in this transaction (design §8 invariant 4), so the renderer never sees
  the in-between. In this organization and no other: the same node keeps the
  addresses and the paths it holds elsewhere.

  The grant row is not deleted, which is why this is the writer's job rather
  than a foreign key's: `node_services`' and `reach_grants`' composite keys
  only fire on a DELETE.

  A grant already ended is `{:ok, grant}` and appends no second `deactivated`.
  The status is re-read under the locks below, not taken from the caller's
  struct, exactly as `ensure/4` re-decides under its own: two writers that
  both read the grant as active — `Sixnet.Overlay.UserGrants.reconcile/1`
  and a node revocation, say — end it once. The withdrawal still runs for an
  ended grant, and finds nothing to do unless something was opened against it
  after it ended: a path's composite key asks whether the grant row exists,
  not whether it is active, and `Sixnet.Overlay.Nodes.revoke/3` relies on
  this call to sweep those too. Both halves act only on live rows, so on a
  clean ended grant they write nothing.

  ## Why the five org locks are taken up front

  This is the widest cascade in the context — it writes every
  organization-scoped stream but the policy's — and the order it would take
  their locks in *emergently* is not stable: `remove_services/4` reaches `reach_grant_events`
  only when a path exists and `org_egress_events` always, so a grant carrying a
  selected relay that nothing reaches, on a node that is itself a grantee
  somewhere, would take org egress **before** the reach grants and invert the
  order in `Sixnet.Overlay`'s moduledoc. Taking all five here, in that
  order, before anything else, makes every lock below a re-entrant no-op and
  the order structural rather than a property of which rows happen to exist.
  An advisory lock nobody contends is a hash and a memory write; five of them
  are cheaper than one deadlock.

  `:claim_id` in `opts` is the tenant's claim on the device that a decision
  about the place was made under, or that ends with it, and is kept with the
  reason
  (`Sixnet.Overlay.UserGrants.ended_by_an_administrator?/1`).

  `:ended_with` is what the place ends with, where that is the device's own end:
  the node's id for one that is revoked, and the claim's for a claim that ends. It
  is kept too, here and with the places the device has by links from this one, and
  is how a network's timeline tells that end among what happened there
  (`Sixnet.Overlay.Inspection.timeline/2`).
  """
  @spec deactivate(term(), NodeGrant.t(), String.t(), keyword()) ::
          {:ok, NodeGrant.t()} | {:error, term()}
  def deactivate(actor, place, reason, opts \\ [])

  def deactivate(
        actor,
        %NodeGrant{node_id: node_id, organization_id: org_id} = place,
        reason,
        opts
      ) do
    case end_place(actor, place, reason, opts) do
      {:ok, %NodeGrant{link_id: nil} = grant} ->
        OrgLinks.deactivate_node_exports(
          actor,
          node_id,
          org_id,
          Keyword.take(opts, [:ended_with])
        )

        {:ok, grant}

      other ->
        other
    end
  end

  # The end of a place with everything that rested on it, in one transaction.
  defp end_place(
         actor,
         %NodeGrant{id: grant_id, node_id: node_id, organization_id: org_id},
         reason,
         opts \\ []
       ) do
    withdrawal = "the node's grant was deactivated: #{reason}"

    AfterCommit.transact(fn ->
      with :ok <- lock_ledgers_in_order(org_id),
           {:ok, grant} <- end_once(actor, grant_id, org_id, reason, opts),
           :ok <- remove_services(actor, node_id, org_id, withdrawal),
           {:ok, _withdrawn} <-
             ReachGrants.revoke_for_grantee_in_org(actor, node_id, org_id, withdrawal) do
        {:ok, grant}
      end
    end)
  end

  defp end_once(actor, grant_id, org_id, reason, opts) do
    case Repo.get!(NodeGrant, grant_id) do
      %NodeGrant{status: :active, node_id: node_id} ->
        # What was said of the device while it had no place is over.
        :ok = PlaceStanding.drop(node_id, org_id)

        under =
          for {key, id} <- opts,
              key in [:claim_id, :ended_with],
              into: %{},
              do: {to_string(key), id}

        payload = Map.put(under, "reason", reason)
        append(actor, grant_id, org_id, [%{kind: "deactivated", payload: payload}])

      %NodeGrant{} = ended ->
        {:ok, ended}
    end
  end

  @doc """
  Replaces the org-scoped tags (`tag:*`) on a node's active non-guest grant in
  `org_id`.

  Tags are orthogonal to node ownership (`NodeClaim` / `user_id`): tagging a
  person's device never strips their ownership or breaks `autogroup:self`.

  They last as long as the claim they were set under. A place that ends and
  comes back under one claim keeps them; one that comes back under a later
  claim has none (`ensure/4`).
  """
  @spec set_tags(term(), Ecto.UUID.t(), Ecto.UUID.t(), [String.t()]) ::
          {:ok, NodeGrant.t()} | {:error, :not_found | :invalid_tag | term()}
  def set_tags(actor, node_id, org_id, tags) when is_list(tags) do
    with {:ok, normalized} <- normalize_tags(tags),
         :ok <- Policies.check_tag_owners(org_id, actor, normalized) do
      AfterCommit.transact(fn ->
        with :ok <- lock_org(NodeGrantEvent, org_id),
             %NodeGrant{id: grant_id, status: :active, link_id: nil} <-
               Repo.get_by(NodeGrant, node_id: node_id, organization_id: org_id) do
          append(actor, grant_id, org_id, [%{kind: "tags_set", payload: %{"tags" => normalized}}])
        else
          nil -> {:error, :not_found}
          %NodeGrant{} -> {:error, :not_found}
          {:error, reason} -> {:error, reason}
        end
      end)
      |> case do
        {:ok, grant} ->
          OrgLinks.sync_provider(actor, org_id)
          {:ok, grant}

        other ->
          other
      end
    end
  end

  @typedoc "A device's place in a network, with tags set before the present claim."
  @type tagged_earlier :: %{
          network: Network.t(),
          node_id: Ecto.UUID.t(),
          label: String.t(),
          tags: [String.t()],
          claimed_at: DateTime.t()
        }

  @doc """
  The active places whose tags were set before the claim their network's tenant
  has on the device now: `claimed_at` is that claim's. For
  `Sixnet.Release.earlier_claim_tags_report/0`. Reads only.

  A tag goes with the claim it was set under. `ensure/4` clears such tags when
  it brings a place back, by this same comparison, so a place that has ended is
  not listed: it has none when it returns, and until then nobody can set any.
  In the order of the network's slug, then the device's label there.
  """
  @spec tagged_under_an_earlier_claim() :: [tagged_earlier()]
  def tagged_under_an_earlier_claim do
    from([place: place, network: network, claim: claim] in set_before_the_claim(),
      where: place.status == :active and is_nil(place.link_id),
      select: %{
        network: network,
        node_id: place.node_id,
        label: place.dns_label,
        tags: place.tags,
        claimed_at: claim.claimed_at
      }
    )
    |> Repo.all()
    # Sorted here and not by the database, whose collation is not this order.
    |> Enum.sort_by(&{&1.network.slug, &1.label, &1.node_id})
  end

  defp normalize_tags(tags) do
    tags
    |> Enum.reduce_while({:ok, []}, fn tag, {:ok, acc} ->
      if is_binary(tag) and Validator.valid_tag?(String.trim(tag)) do
        {:cont, {:ok, [String.trim(tag) | acc]}}
      else
        {:halt, {:error, :invalid_tag}}
      end
    end)
    |> case do
      {:ok, list} -> {:ok, list |> Enum.uniq() |> Enum.sort()}
      error -> error
    end
  end

  @doc """
  Projects or reactivates a scoped link-guest `NodeGrant` for `node_id` inside
  `consumer_org`'s `/80`.

  Guest grants never derive `platform_default` gateway reach, never participate
  in `OwnerReach`, and never match `*` or `autogroup:member` in the consumer's
  ACL policy.

  A person's device whose owner is a live member of `consumer_org` is there in
  its own right, or is to be: `{:ok, :already_member}`, and nothing is written.
  So is any device with an active place of its own there, and a machine's with
  one that has ended. A person's own place that has ended is the link's to take
  once the person is no member: it is the same row, on the same host index,
  under the link's name for it. One of a device that a decision took out is not
  (`Sixnet.Overlay.UserGrants.taken_out?/3`), and is
  `{:ok, :already_member}` as well.

  A place that is active under another link stays that link's for as long as the
  link is active, whether or not that link's provider is closed: `{:ok, :left}`,
  and nothing is written. Any other place of a link's is this link's to take, by
  one event that carries the link and, where the place is not named for this
  link's provider, its name (`NodeGrant.named_for?/2`). That event is written
  for a place that is this link's already and has another provider's name, too.

  The membership is read under the person's lock, which this takes before the
  consumer's. A device that has another owner by then is `{:ok, :left}` as well,
  for the next pass to decide, and so is one its person keeps out of
  `consumer_org` (`Sixnet.Overlay.PlaceAbsence`).

  The link is read again under the consumer's grant lock, and a link that is
  not active there, or is not into this organization, is
  `{:error, :link_not_active}` and nothing is written. The caller's own read
  of the link is older than the lock: `Sixnet.Overlay.OrgLinks.revoke/3`
  ends a link's guests under this same lock, so a guest asked for while a
  link is being revoked is either made before the revoke reads its guests,
  and ended by it, or refused here after it.
  """
  @spec ensure_link_guest(term(), Ecto.UUID.t(), Network.t(), Ecto.UUID.t(), link_name()) ::
          {:ok, NodeGrant.t() | :already_member | :left} | {:error, :link_not_active | term()}
  def ensure_link_guest(
        actor,
        node_id,
        %Network{id: org_id} = consumer_org,
        link_id,
        {_source_label, _provider_slug} = name
      ) do
    with :ok <- node_active(node_id),
         {:ok, _prefix} <- Prefix.ensure(consumer_org) do
      owner_id = person_of(node_id, org_id)

      AfterCommit.transact(fn ->
        with :ok <- if(owner_id, do: UserGrants.lock(owner_id), else: :ok) do
          link_guest_locking(actor, node_id, org_id, {link_id, name}, owner_id)
        end
      end)
    end
  end

  @doc """
  `ensure_link_guest/5` for the reconcile that has just ended the device's own
  place in `consumer_org`, in its transaction: the place becomes the link's
  before anybody sees the device gone.

  The caller holds the lock of the person whose device it is and every
  ledger's lock of the organization, and `owner_id` is that person. It opens no
  transaction frame, as `ensure_in_transaction/4` does not and for the same
  reason: `:link_not_active` and `:node_not_active` are decided before anything
  is written, and the caller goes on after either. Any other `{:error, _}` must
  end the caller's transaction.
  """
  @spec ensure_link_guest_in_transaction(
          term(),
          Ecto.UUID.t(),
          Network.t(),
          {Ecto.UUID.t(), link_name()},
          Ecto.UUID.t()
        ) ::
          {:ok, NodeGrant.t() | :already_member | :left}
          | {:error, :link_not_active | :node_not_active | term()}
  def ensure_link_guest_in_transaction(
        actor,
        node_id,
        %Network{id: org_id, overlay_prefix: %Postgrex.INET{}},
        {_link_id, {_source_label, _provider_slug}} = link,
        owner_id
      )
      when is_binary(owner_id) do
    if not Repo.in_transaction?() do
      raise ArgumentError,
            "Sixnet.Overlay.Grants.ensure_link_guest_in_transaction/5 must run inside a " <>
              "transaction; outside one, call ensure_link_guest/5"
    end

    link_guest_locking(actor, node_id, org_id, link, owner_id)
  end

  # `owner_id` is the person whose lock the caller holds, nil for a device that
  # is no person's.
  defp link_guest_locking(actor, node_id, org_id, {link_id, name}, owner_id) do
    with :ok <- lock_ledgers_in_order(org_id),
         :ok <- Ledger.lock_now(NodeEvent.ledger_spec(), node_id, Repo),
         :ok <- node_active(node_id),
         :ok <- link_active(link_id, org_id) do
      cond do
        person_of(node_id, org_id) != owner_id ->
          {:ok, :left}

        owner_id && PlaceAbsence.absent?(node_id, org_id) ->
          {:ok, :left}

        owner_id && Subjects.live_membership(org_id, owner_id) ->
          {:ok, :already_member}

        true ->
          place_link_guest(actor, node_id, org_id, {link_id, name}, owner_id)
      end
    end
  end

  defp place_link_guest(actor, node_id, org_id, link, owner_id) do
    place = existing_grant(node_id, org_id)

    if owner_id && UserGrants.taken_out?(node_id, org_id, place),
      do: {:ok, :already_member},
      else: link_place(actor, node_id, org_id, link, owner_id, place)
  end

  defp link_place(actor, node_id, org_id, {link_id, name}, owner_id, place) do
    {_source_label, provider_slug} = name

    case place do
      %NodeGrant{link_id: nil, status: :inactive} = own when not is_nil(owner_id) ->
        to = %{link_id: link_id, segments: link_segments(name)}

        with {:ok, grant, _event_id} <-
               hand_over(actor, own, to, "its owner is not a member", []),
             do: {:ok, grant}

      %NodeGrant{link_id: nil} ->
        {:ok, :already_member}

      %NodeGrant{} = place ->
        named? = NodeGrant.named_for?(place, provider_slug)

        cond do
          place.status == :active and place.link_id == link_id and named? ->
            {:ok, place}

          place.status == :active and place.link_id != link_id and
              link_active(place.link_id, org_id) == :ok ->
            {:ok, :left}

          true ->
            take_for_link(actor, place, {link_id, name}, named?)
        end

      nil ->
        with {:ok, host_index} <- spend_slot(org_id, node_id) do
          payload = %{
            "node_id" => node_id,
            "organization_id" => org_id,
            "host_index" => host_index,
            "dns_label" => mint_dns_label(link_segments(name), org_id),
            "link_id" => link_id
          }

          append(actor, UUIDv7.generate(), org_id, [%{kind: "granted", payload: payload}])
        end
    end
  end

  # A link's place, active or ended, as this link's from here on.
  defp take_for_link(actor, place, {link_id, name}, named?) do
    %NodeGrant{id: grant_id, organization_id: org_id} = place

    name =
      if named?,
        do: %{},
        else: %{"dns_label" => mint_dns_label(link_segments(name), org_id, grant_id)}

    append(actor, grant_id, org_id, [
      %{kind: "reactivated", payload: Map.put(name, "link_id", link_id)}
    ])
  end

  @typedoc "What a link's place is named from: the device's name with the provider, and its slug."
  @type link_name :: {source_label :: String.t(), provider_slug :: String.t()}

  @typedoc """
  A place whose row has another name (`label`) than its events give it
  (`named`). `holder` is the node that keeps that name in the network, or nil
  where it is this place's to have.
  """
  @type misnamed :: %{
          id: Ecto.UUID.t(),
          network: Network.t(),
          node_id: Ecto.UUID.t(),
          label: String.t(),
          named: String.t(),
          holder: Ecto.UUID.t() | nil
        }

  @doc """
  The places, active and ended, of this network or of all, whose row has another
  name than their events give them: the one the last event that carries a name
  has (`Sixnet.Overlay.NodeGrantReducer`). For
  `Sixnet.Release.misnamed_places/1`. Reads only, in two statements. In the
  order of the network's slug, then the name in the row.

  Where the events of several places give one name, one of them keeps it: the
  one whose row shows it, and otherwise the one that was given it first. It is
  the `holder` of the others. A row that shows a name its own events do not
  give it holds nothing.
  """
  @spec misnamed(Ecto.UUID.t() | :all) :: [misnamed()]
  def misnamed(network_id \\ :all) do
    places =
      Repo.all(
        from([place, name] in placed_names(network_id),
          join: network in assoc(place, :organization),
          where: place.dns_label != name.label,
          select: %{
            id: place.id,
            network: network,
            node_id: place.node_id,
            label: place.dns_label,
            named: name.label
          }
        )
      )

    holders = holders(places, network_id)

    places
    |> Enum.map(fn place ->
      # Its own where the second statement no longer finds the name.
      {holder_id, holder} =
        Map.get(holders, {place.network.id, place.named}, {place.id, place.node_id})

      Map.put(place, :holder, if(holder_id != place.id, do: holder))
    end)
    # Sorted here and not by the database, whose collation is not this order.
    |> Enum.sort_by(&{&1.network.slug, &1.label, &1.node_id})
  end

  # Of each name these places' events give, the place that keeps it and its node.
  defp holders([], _network_id), do: %{}

  defp holders(places, network_id) do
    names = places |> Enum.map(& &1.named) |> Enum.uniq()
    networks = places |> Enum.map(& &1.network.id) |> Enum.uniq()

    from([place, name] in placed_names(network_id),
      where: place.organization_id in ^networks and name.label in ^names,
      order_by: [desc: place.dns_label == name.label, asc: name.org_seq],
      select: {{place.organization_id, name.label}, {place.id, place.node_id}}
    )
    |> Repo.all()
    # The first of each name is the one that keeps it.
    |> Enum.reverse()
    |> Map.new()
  end

  # Each place with the name its events give it.
  defp placed_names(network_id) do
    given =
      from(event in naming_events(),
        distinct: event.node_grant_id,
        order_by: [desc: event.seq],
        select: %{
          node_grant_id: event.node_grant_id,
          organization_id: event.organization_id,
          org_seq: event.org_seq,
          label: fragment("?->>'dns_label'", event.payload)
        }
      )

    given = if network_id == :all, do: given, else: where(given, organization_id: ^network_id)

    from(place in NodeGrant,
      join: name in subquery(given),
      on: name.node_grant_id == place.id and name.organization_id == place.organization_id
    )
  end

  # The events that give a place its name, as `NodeGrantReducer` reads them.
  defp naming_events do
    from(event in NodeGrantEvent,
      where: event.kind in ["granted", "reactivated", "relabeled"],
      where: fragment("?->>'dns_label' IS NOT NULL", event.payload)
    )
  end

  @doc """
  Gives each place of a network that `misnamed/1` lists the name its events give
  it, or a new one where another device keeps that name, and queues the renders
  it owes. All of them, or none: one transaction under the network's grant lock,
  which every writer of a place takes first, and the places are read again under
  it.

  A place that has its name to itself has its row written again, and no event. A
  place whose name another keeps has a `relabeled` appended, as in a write to it
  (`renamed_first/3`).

  The rows are first set aside under a name that is no device's, the place's own
  id, so that places with each other's names can each have their own: the
  database refuses two rows of one name at any moment. It is the one update of
  the projection outside the ledger. No other transaction sees it, since each of
  those rows is written from its events before this one commits.

  Answers the places as they were, each with the name it has now as `now`. A
  refusal, or a statement the database did not answer in time, is an
  `{:error, _}`, so that a caller with several networks can go on.
  """
  @spec put_names_right(Network.ref()) ::
          {:ok, [%{required(:now) => String.t(), optional(atom()) => term()}]} | {:error, term()}
  def put_names_right(%{id: org_id}) do
    AfterCommit.transact(fn ->
      with :ok <- lock_org(NodeGrantEvent, org_id) do
        places = misnamed(org_id)
        set_aside(places)
        {renamed, kept} = Enum.split_with(places, & &1.holder)

        with {:ok, written} <- each_named(kept, &written_again(&1, org_id)),
             {:ok, relabeled} <- each_named(renamed, &relabel(&1, org_id)),
             do: {:ok, written ++ relabeled}
      end
    end)
  rescue
    refusal in [
      Postgrex.Error,
      DBConnection.ConnectionError,
      Ecto.ConstraintError,
      Ecto.StaleEntryError
    ] ->
      {:error, refusal}
  end

  defp set_aside(places) do
    ids = Enum.map(places, & &1.id)

    Repo.update_all(
      from(place in NodeGrant,
        where: place.id in ^ids,
        update: [set: [dns_label: fragment("?::text", place.id)]]
      ),
      []
    )
  end

  defp each_named(places, write) do
    Enum.reduce_while(places, {:ok, []}, fn place, {:ok, done} ->
      case write.(place) do
        {:ok, %NodeGrant{dns_label: now}} -> {:cont, {:ok, [Map.put(place, :now, now) | done]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp written_again(%{id: grant_id}, org_id) do
    with {:ok, %NodeGrant{} = grant} <-
           Ledger.rebuild(NodeGrantEvent.ledger_spec(), grant_id, organization_id: org_id),
         {:ok, _renders} <- enqueue_after_grant_change(grant) do
      ResourceChanges.announce(org_id, "node_grants", grant.node_id)
      ResourceChanges.refusals_changed(org_id)
      {:ok, grant}
    end
  end

  defp relabel(%{id: grant_id, named: named}, org_id) do
    actor = Actor.system(:misnamed_places, network_id: org_id)
    append(actor, grant_id, org_id, [relabeled(grant_id, org_id, named)])
  end

  # A new name for a place, from the one its events give it, as an event. The
  # link it is by, if any, is in the event so that a link's name is not read as
  # one the device has had as its own (`own_labels/0`).
  defp relabeled(grant_id, org_id, named) do
    %{link_id: link_id} =
      Ledger.replay(NodeGrantEvent.ledger_spec(), grant_id, organization_id: org_id)

    # Nor a name that is another place's by its events and not in its row.
    given =
      Repo.all(from([place, name] in placed_names(org_id), select: {place.id, name.label}))

    label = named |> String.split(".") |> mint_dns_label(org_id, grant_id, given)
    %{kind: "relabeled", payload: %{"dns_label" => label, "link_id" => link_id}}
  end

  # The events of a write to a place that is there already, begun with a
  # `relabeled` where the row is about to be given a name that another place's
  # row has. Every write folds the whole stream into the row, so whichever write
  # comes first gives it.
  #
  # It costs a write one statement: the place's row by its id and the last of
  # its own events that has a name. Where the two agree, as they do but for a
  # place `misnamed/1` lists, that is all. An event that carries a name is given
  # one nobody has where it is made, and nothing is asked.
  #
  # The caller holds the organization's grant lock.
  defp renamed_first([_ | _] = events, grant_id, org_id) do
    with false <- Enum.any?(events, &is_binary(&1.payload["dns_label"])),
         named when is_binary(named) <- owed_name(grant_id, org_id),
         true <- shown_by_another?(named, grant_id, org_id) do
      [relabeled(grant_id, org_id, named) | events]
    else
      _its_own -> events
    end
  end

  # The name the place's events give it where its row has another, or nil.
  defp owed_name(grant_id, org_id) do
    last =
      from(event in naming_events(),
        where: event.node_grant_id == ^grant_id and event.organization_id == ^org_id,
        order_by: [desc: event.seq],
        limit: 1,
        select: %{label: fragment("?->>'dns_label'", event.payload)}
      )

    Repo.one(
      from(place in NodeGrant,
        join: name in subquery(last),
        on: name.label != place.dns_label,
        where: place.id == ^grant_id,
        select: name.label
      )
    )
  end

  defp shown_by_another?(name, grant_id, org_id) do
    Repo.exists?(
      from(place in NodeGrant,
        where: place.organization_id == ^org_id and place.dns_label == ^name,
        where: place.id != ^grant_id
      )
    )
  end

  @doc """
  What kind of refusal this is, for a line in the log or a report: the error's
  name, with the database's code or the fields a changeset refused. None of the
  values it was refused for.
  """
  @spec refusal_kind(term()) :: String.t()
  def refusal_kind(%Postgrex.Error{postgres: %{code: code}}), do: "Postgrex.Error #{code}"

  def refusal_kind(%Ecto.Changeset{errors: errors}),
    do: Enum.join(["Ecto.Changeset" | errors |> Keyword.keys() |> Enum.uniq()], " ")

  def refusal_kind(%module{}), do: inspect(module)
  def refusal_kind(kind) when is_atom(kind), do: inspect(kind)

  def refusal_kind(other) when is_tuple(other) and is_atom(elem(other, 0)),
    do: inspect(elem(other, 0))

  def refusal_kind(_other), do: "an error of no kind"

  # The person the organization's tenant has a device for, or nil.
  defp person_of(node_id, org_id) do
    Repo.one(
      from(claim in NodeClaims.live_in(org_id),
        where: claim.node_id == ^node_id,
        select: claim.user_id
      )
    )
  end

  # Read with no row lock. A foreign key's check and a revoke's own lock on
  # this row are both compatible with a plain read, and the consumer's grant
  # lock, which the caller holds, is what orders this read against a revoke.
  defp link_active(link_id, org_id) do
    case Repo.get(OrgLink, link_id) do
      %OrgLink{status: :active, consumer_org_id: ^org_id} -> :ok
      _other -> {:error, :link_not_active}
    end
  end

  @doc """
  Ends a link-guest `NodeGrant`, and queues a render of the consumer's nodes
  and of the guest's own node in the same transaction.

  The guest's node is named apart from the consumer's because it is no longer
  one of them once this has ended its grant:
  `Sixnet.Overlay.RenderWorker.enqueue_organization/1` reads the nodes that
  hold an active grant. It is the provider's host, and its World is the one
  that admits the consumer's members.

  A guest already ended is `{:ok, grant}` and writes no second `deactivated`;
  the renders are queued all the same.

  This ends the place and nothing else. A device that is there by a link is
  given no path there, and one it holds from before stays in the ledger and
  opens nothing (`Sixnet.Overlay.Render`, "A device that is there by a link
  takes no service"). Such a path is ended by itself, with the service it is
  to, with the device's node, or when the place becomes the device's own.
  `Sixnet.Release.link_guest_services_report/0` lists them.

  ## `:only`, for a caller that read the guest before this takes the lock

  The guest is one row for a node in the consumer, whichever link holds it. A
  new link's sync takes over a guest left by a link that is no longer active
  (`reactivated`, under the consumer's grant lock), and after that the row is
  the new link's; and it is the device's own once its owner is a member. A
  caller that read the guest earlier and ends it by its id would end a place
  that is no longer the link's.
  So the guest is read again under the lock, and left alone as `{:ok, :left}`,
  with nothing written and nothing queued, unless it is still:

    * `only: :under_link` — active under the link the caller read it under;
    * `only: :stray` — that, and the link is still not active.

  `:ended_with` is as in `deactivate/4`.
  """
  @spec deactivate_link_guest(term(), NodeGrant.t(), String.t(),
          only: :under_link | :stray,
          ended_with: Ecto.UUID.t()
        ) ::
          {:ok, NodeGrant.t() | :left} | {:error, term()}
  def deactivate_link_guest(actor, guest, reason, opts \\ [])

  def deactivate_link_guest(
        actor,
        %NodeGrant{id: grant_id, node_id: node_id, organization_id: org_id, link_id: link_id},
        reason,
        opts
      )
      when not is_nil(link_id) do
    AfterCommit.transact(fn ->
      with :ok <- lock_org(NodeGrantEvent, org_id) do
        if still?(Keyword.get(opts, :only), grant_id, link_id) do
          with {:ok, grant} <- end_once(actor, grant_id, org_id, reason, opts),
               {:ok, _renders} <- RenderWorker.enqueue_organization(org_id),
               {:ok, _render} <- RenderWorker.enqueue([node_id]) do
            {:ok, grant}
          end
        else
          {:ok, :left}
        end
      end
    end)
  end

  # Read under the consumer's grant lock, which the caller holds: the same
  # lock a sync takes a guest over under.
  defp still?(nil, _grant_id, _link_id), do: true

  defp still?(:under_link, grant_id, link_id),
    do: match?(%NodeGrant{status: :active, link_id: ^link_id}, Repo.get(NodeGrant, grant_id))

  defp still?(:stray, grant_id, link_id) do
    still?(:under_link, grant_id, link_id) and
      not match?(%OrgLink{status: :active}, Repo.get(OrgLink, link_id))
  end

  @doc """
  The end of `deactivate_link_guest/4` for a caller that ends several guests
  in one transaction and must commit the rest when one of them is refused:
  `Sixnet.Overlay.OrgLinks.revoke/3`.

  The guest's end is written under a savepoint. Refused, it is rolled back to
  the savepoint and answered as `{:error, reason}`, and the caller's
  transaction is as usable as it was before the call.

  ## Why this does not go through `deactivate_link_guest/4`

  That function, and the append under it, each open a `Repo.transact/2`
  frame. Inside a transaction such a frame that answers `{:error, _}` marks
  the connection rolled back, and every later statement on it is refused,
  `ROLLBACK TO SAVEPOINT` among them (`Sixnet.Ledger`, "Transactions"). So
  the event is appended here with `Sixnet.Ledger.append/5`, which opens no
  frame, and nothing between the savepoint and its release does.

  ## What counts as refused

  An `{:error, _}` from the append or its projection, and a write of theirs
  the database refuses, which arrives raised:

    * `Postgrex.Error` — the database's own error: a trigger that raises, a
      lock that cannot be had;
    * `Ecto.ConstraintError` — a constraint no changeset declares, which is
      how a check or a key the schema does not know about arrives from
      `Repo.insert/2` and `Repo.insert_or_update/2`;
    * `Ecto.StaleEntryError` — the grant's row was not updated, because a
      trigger turned the update away or the row is gone.

  Each is rolled back to the savepoint. Anything else that is raised is not
  a refusal and is not caught: it fails the caller's transaction.

  ## What the caller owes

  It must be in a transaction and hold the consumer's grant lock, and `guest`
  must be the row as it read it under that lock: it is not read again here,
  which is one statement fewer for each guest while that lock is held. A
  guest that was not active then is `:ok` and nothing is written.

  No render is queued here. The caller queues the consumer's nodes and the
  guests' own nodes once, in this transaction, however many guests it ends;
  a guest's node is no longer one of the consumer's once its grant is ended,
  so it has to be named.

  About twelve statements a guest: the savepoint and its release, the question
  about its name, the stream's two locks, two sequence reads, the event, the
  fold's read of the stream, the grant's row read and written, and the change
  feed's row.
  """
  @spec deactivate_link_guest_under_savepoint(term(), NodeGrant.t(), String.t()) ::
          :ok | {:error, term()}
  def deactivate_link_guest_under_savepoint(actor, guest, reason)

  def deactivate_link_guest_under_savepoint(
        actor,
        %NodeGrant{
          id: grant_id,
          node_id: node_id,
          organization_id: org_id,
          link_id: link_id,
          status: :active
        },
        reason
      )
      when not is_nil(link_id) do
    if not Repo.in_transaction?() do
      raise ArgumentError,
            "Sixnet.Overlay.Grants.deactivate_link_guest_under_savepoint/3 must run " <>
              "inside a transaction: a savepoint exists only in one."
    end

    Repo.query!("SAVEPOINT link_guest_end")

    case end_without_frame(actor, grant_id, org_id, reason) do
      {:ok, _appended} ->
        Repo.query!("RELEASE SAVEPOINT link_guest_end")
        ResourceChanges.announce(org_id, "node_grants", node_id)
        ResourceChanges.refusals_changed(org_id)
        :ok

      {:error, reason} ->
        Repo.query!("ROLLBACK TO SAVEPOINT link_guest_end")
        Repo.query!("RELEASE SAVEPOINT link_guest_end")
        {:error, reason}
    end
  end

  def deactivate_link_guest_under_savepoint(_actor, %NodeGrant{link_id: link_id}, _reason)
      when not is_nil(link_id),
      do: :ok

  # The `deactivated` of `end_once/4`, with no `Repo.transact/2` frame
  # anywhere under it.
  defp end_without_frame(actor, grant_id, org_id, reason) do
    append =
      Ledger.append(
        NodeGrantEvent.ledger_spec(),
        grant_id,
        actor,
        renamed_first(
          [%{kind: "deactivated", payload: %{"reason" => reason}}],
          grant_id,
          org_id
        ),
        organization_id: org_id
      )

    append.(Repo, %{})
  rescue
    refusal in [Postgrex.Error, Ecto.ConstraintError, Ecto.StaleEntryError] ->
      {:error, refusal}
  end

  @doc """
  Takes every organization-scoped overlay lock, for every organization named,
  in the two orders that matter: `organization_id` ascending, and within each
  organization the inter-ledger order above.

  For a caller whose decision cascades into more than one tenant and which must
  hold a lock of its own — `Sixnet.Overlay.Nodes.revoke/3` and the node
  subject lock — so that every org lock is taken before it rather than after.
  A caller acting on ONE organization does not need this: `deactivate/3` takes
  the same locks itself and every other writer here reaches them in order
  anyway.

  Duplicates are folded and the list is sorted here rather than trusted from
  the caller, because an order the caller has to remember is an order that
  eventually gets remembered wrong.
  """
  @spec lock_organizations([Ecto.UUID.t()]) :: :ok | {:error, term()}
  def lock_organizations(organization_ids) when is_list(organization_ids) do
    organization_ids
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.reduce_while(:ok, fn org_id, :ok ->
      case lock_ledgers_in_order(org_id) do
        :ok -> {:cont, :ok}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end

  defp lock_ledgers_in_order(org_id) do
    Enum.reduce_while(@lock_order, :ok, fn event, :ok ->
      case lock_org(event, org_id) do
        :ok -> {:cont, :ok}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end

  # Every service the node still publishes in this organization, withdrawn.
  # `Services.remove/3` is what withdraws the paths to each of them, so this
  # walks one level and the reach grants follow from there.
  defp remove_services(actor, node_id, org_id, reason) do
    from(service in NodeService,
      where: service.node_id == ^node_id,
      where: service.organization_id == ^org_id,
      where: service.status != :removed
    )
    |> Repo.all()
    |> Enum.reduce_while(:ok, fn service, :ok ->
      case Services.remove(actor, service, reason) do
        {:ok, _service} -> {:cont, :ok}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end

  @doc """
  The address this grant names: the organization's `/80` plus its host index.

  Derived on every read, never stored. **The arithmetic lives in
  `Sixnet.Overlay.Prefix.address/2`**, and this is the row-shaped door onto
  it: S3's ingress resolves an attributed address back to a node through here,
  and `Sixnet.Overlay.Render` calls the same `Prefix` function directly on
  the rows it was already handed rather than issuing a query per grant.

  A **read**: an organization that somehow holds a grant without a prefix is
  `{:error, :organization_has_no_prefix}`, not an allocation. Allocating here
  would take the installation-wide prefix lock on the ingress path, and the
  organization was addressed by `grant/3` before this grant existed.
  """
  @spec address(NodeGrant.t()) :: {:ok, Postgrex.INET.t()} | {:error, term()}
  def address(%NodeGrant{organization_id: org_id, host_index: host_index}) do
    # A grant's organization_id is a foreign key: a missing row is a broken
    # database, not a case to handle.
    case Repo.get!(Network, org_id) do
      %{overlay_prefix: nil} ->
        {:error, :organization_has_no_prefix}

      %{overlay_prefix: %Postgrex.INET{} = prefix} ->
        with %Postgrex.INET{} = address <- Prefix.address(prefix, host_index) do
          {:ok, address}
        end
    end
  end

  # The next slot, taken. Read and written under the ledger's org lock, which
  # is the only thing that makes `max + 1` safe — and read from the slot table,
  # whose rows outlive the nodes that spent them.
  defp spend_slot(org_id, node_id) do
    with {:ok, host_index} <- next_host_index(org_id) do
      %Slot{organization_id: org_id, host_index: host_index, node_id: node_id}
      |> Repo.insert()
      |> case do
        {:ok, _slot} -> {:ok, host_index}
        {:error, changeset} -> {:error, changeset}
      end
    end
  end

  @doc false
  # The high-water mark over the org's slots, plus one. Every index ever issued
  # has a row here, including the ones whose node is gone: that is what "never
  # recycled" means in code.
  @spec next_host_index(Ecto.UUID.t()) ::
          {:ok, pos_integer()} | {:error, :host_space_exhausted}
  def next_host_index(org_id) do
    high_water =
      Repo.one(
        from(slot in Slot,
          where: slot.organization_id == ^org_id,
          select: coalesce(max(slot.host_index), 0)
        )
      )

    candidate = high_water + 1

    if candidate > Prefix.max_host_index() do
      {:error, :host_space_exhausted}
    else
      {:ok, candidate}
    end
  end

  # The node's name, as a label the organization has not used. Read under the
  # same lock as the host index, for the same reason. Minted once: see the
  # moduledoc on why a rename does not reach this.
  #
  # The name comes as its segments (`own_segments/1`, `link_segments/1`), so
  # `harbor.ada` keeps its dot — the dot is what says which segment is the
  # machine and which the person — and is made unique on the FIRST segment:
  # two Macs called harbor are `harbor.ada` and `harbor-2.ada`, and the
  # person's own name is never the thing misspelt.
  #
  # A name a device has had as its own here is used, though its place is a
  # link's now and shows the link's name: the place's events have it. A place
  # that is its device's own shows its own name, so its events are not read.
  #
  # `but` is the place being named, whose own label is not taken from it, and
  # `given` is any other names that are used, each with its place.
  #
  # No segment is longer than a DNS name can have it: the first is cut to what
  # leaves room for its number (`fit/2`), and a name is looked for among the used
  # ones as cut.
  defp mint_dns_label([head | rest], org_id, but \\ nil, given \\ []) do
    shown =
      Repo.all(
        from(grant in NodeGrant,
          where: grant.organization_id == ^org_id,
          select: {grant.id, grant.dns_label}
        )
      )

    kept =
      Repo.all(
        from([event, place] in own_labels(),
          where: place.organization_id == ^org_id,
          select: {place.id, fragment("?->>'dns_label'", event.payload)}
        )
      )

    taken =
      (shown ++ kept ++ given)
      |> Enum.reject(fn {id, _label} -> id == but end)
      |> MapSet.new(fn {_id, label} -> label end)

    rest = Enum.map_join(rest, ".", &fit(&1, ""))

    Stream.iterate(1, &(&1 + 1))
    |> Stream.map(fn
      1 -> fit(head, "")
      n -> fit(head, "-#{n}")
    end)
    |> Enum.find(fn candidate -> not MapSet.member?(taken, join(candidate, rest)) end)
    |> join(rest)
  end

  # A name's segments, each slugged on its own.
  defp own_segments(name), do: name |> String.split(".") |> Enum.map(&Slug.slugify/1)

  # From the label the device had as its own there, or from its name.
  defp returning_segments(nil, node), do: own_segments(node.name)
  defp returning_segments(label, _node), do: label_segments(label)

  # A link's place's: from the label the device has with the provider, and then
  # the provider's slug as such a name carries it (`NodeGrant.provider_part/1`,
  # which is never too long).
  defp link_segments({label, provider_slug}),
    do: label_segments(label) ++ [NodeGrant.provider_part(provider_slug)]

  # A label's segments, each slugged but for the slug's cut in length, which
  # would take the number from a long one. A segment of this form is what a slug
  # is, so the cut is all that slugging it again could change.
  defp label_segments(label) do
    for segment <- String.split(label, ".") do
      if segment =~ ~r/\A[a-z0-9]+(-[a-z0-9]+)*\z/, do: segment, else: Slug.slugify(segment)
    end
  end

  # The segment with its number, cut before the number where the two are longer
  # than a segment may be.
  defp fit(segment, number) do
    room = @max_segment - byte_size(number)

    if byte_size(segment) <= room,
      do: segment <> number,
      else: (segment |> String.slice(0, room) |> String.trim_trailing("-")) <> number
  end

  defp join(head, ""), do: head
  defp join(head, rest), do: "#{head}.#{rest}"

  defp append(actor, grant_id, org_id, events) do
    with {:ok, _appended, grant} <- append_projected(actor, grant_id, org_id, events) do
      {:ok, grant}
    end
  end

  # `append/4` for the one caller that needs the events back as well as the
  # row: `grant/3` passes the `granted` it just wrote as the causation of the
  # platform edges it derives, and nothing derives a causation for it.
  #
  # The render is queued in the SAME transaction as the fact that owes it —
  # see `Sixnet.Overlay.RenderWorker.enqueue/1`. The granted node and no
  # other: a grant is its address, its name and its DNS answer in one tenant,
  # all three of them its own. What the grant CARRIES — the services it
  # publishes, the paths that end on it — is withdrawn by `deactivate/3`
  # through the writers that own those streams, and each of those queues the
  # far ends from the stream it lands on.
  #
  # The caller holds the organization's grant lock, for `renamed_first/3`.
  defp append_projected(actor, grant_id, org_id, events, opts \\ []) do
    AfterCommit.transact(fn ->
      events = renamed_first(events, grant_id, org_id)

      with {:ok, appended, grant} <-
             Ledger.append_now_projected(
               Repo,
               NodeGrantEvent.ledger_spec(),
               grant_id,
               actor,
               events,
               [organization_id: org_id] ++ Keyword.take(opts, [:causation_id])
             ),
           {:ok, _renders} <- enqueue_after_grant_change(grant) do
        ResourceChanges.announce(org_id, "node_grants", grant.node_id)
        ResourceChanges.refusals_changed(org_id)
        {:ok, {appended, grant}}
      end
    end)
    |> case do
      {:ok, {appended, grant}} -> {:ok, appended, grant}
      {:error, reason} -> {:error, reason}
    end
  end

  defp enqueue_after_grant_change(grant) do
    if Policies.has_policy?(grant.organization_id) do
      RenderWorker.enqueue_organization(grant.organization_id)
    else
      RenderWorker.enqueue([grant.node_id])
    end
  end

  @doc false
  # The projection AND the rebuild. Folds the whole stream and writes the
  # `node_grants` row it describes, so the row is always a cache of its stream
  # and never an independent opinion.
  #
  # The organization narrows the stream: this ledger has an org column, and a
  # fold that does not say which tenant it is folding is one schema change away
  # from folding two.
  @spec project(Ecto.Repo.t(), Ecto.UUID.t(), Ecto.UUID.t()) ::
          {:ok, NodeGrant.t()} | {:error, term()}
  def project(repo, grant_id, org_id) do
    state =
      NodeGrantEvent.ledger_spec()
      |> Ledger.stream(grant_id, repo, organization_id: org_id)
      |> NodeGrantReducer.reduce()

    attrs = %{
      node_id: state.node_id,
      organization_id: state.organization_id,
      host_index: state.host_index,
      dns_label: state.dns_label,
      status: state.status,
      tags: state.tags,
      link_id: state.link_id
    }

    # An empty stream folds to `node_id: nil, status: nil`, and
    # `NodeGrant.changeset` requires both — so rebuilding a subject that has no
    # events is `{:error, changeset}` by design.
    grant = repo.get(NodeGrant, grant_id) || %NodeGrant{id: grant_id}

    grant
    |> NodeGrant.changeset(attrs)
    |> repo.insert_or_update()
  end
end
