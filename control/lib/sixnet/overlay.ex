defmodule Sixnet.Overlay do
  @moduledoc """
  The org overlay network: orgs → IPv6 prefixes, nodes, grants, declared
  services and reach grants.

  Every organization holds one `/80` inside 6net's own ULA, `fd06:6e7::/48`
  (`Sixnet.Overlay.Prefix`); every machine, laptop and build sandbox that
  joins becomes a *node* with one address per org it belongs to. A headscale fork
  (the **head**) is the control plane and holds no truth this context cannot
  regenerate: Sixnet owns the facts as ledgers, and a renderer turns them
  into a per-node `World` for the head and a `config` document for the node.

  Overlay is the sole writer of `organizations.overlay_prefix`: the column is
  allocated here, under this context's advisory lock, and reconciled against
  the `overlay_prefixes` high-water table on every allocation.

  Customer copy calls the installed product the **Connector**. "Node" is an
  internal word and never appears in a user-facing string.

  Design: `protocol/2026-08-28-org-overlay-network-design.md`. Phase 1 plan:
  `docs/plans/2026-08-28-overlay-phase1-master.md`, whose §0 decisions override
  the design where they differ.

  ## What lives here, slice by slice

    * S0 — `Sixnet.Overlay.Prefix` (org `/80` allocation),
      `Sixnet.Overlay.Capver` (`node_capver`)
    * S1 — the ledgers: enrollments, nodes, node grants, node services, reach
      grants, org egress
    * S2 — the renderer and the head's channels
    * S3 — enrollment and join; S4 — the gateway; S5 — egress

  ## The ledgers lock in one order

  One decision here cascades into several streams — revoking a node ends its
  grants, which remove its services, which withdraw the paths to them and
  deselect the relay the organization was leaving through. Each of those is a
  ledger with a per-organization advisory lock, so a writer that takes two of
  them in one order and a writer that takes them in the other deadlock the
  moment they overlap, and Postgres kills one at random.

  So every writer in this context takes the org locks it needs in this order,
  and no other:

      node_grant_events → node_service_events → reach_grant_events →
      org_egress_events → network_policy_events

  It is the order the cascade already runs in, which is what makes it free to
  obey: a grant is upstream of the services it carries, a service is upstream
  of the paths to it, and a removed relay is upstream of the selection that
  named it. `Sixnet.Ledger`'s own rule — org lock, then subject lock, then
  the aggregate's row — still holds inside each of them; this is the rule
  BETWEEN them. `node_events` is absent because it has no org lock at all
  (`org_seq: false`), and a node is not org-scoped.

  `network_policy_events` is last. No cascade writes a policy, and a policy
  write (`Sixnet.Overlay.Policies`) takes that ledger's lock and, in the same
  transaction, none of the others after it: the guests its exports give other
  organizations are made and ended once it has committed. A caller that takes every ledger's lock up front
  (`Sixnet.Overlay.Grants.lock_organizations/1`) takes this one too.

  `enrollment_events` sits **in front of** all five.
  `Sixnet.Overlay.EnrollmentFlow.register/1` holds the enrollment's lock
  across a decision that then enrols a node and grants it an address, so the
  enrollment is upstream of the grant exactly as the grant is upstream of the
  services it carries. In front rather than behind because nothing in the
  cascade ever reaches back to an enrollment.

  Two consequences worth naming. `Sixnet.Overlay.Nodes.revoke/3` deactivates
  a node's grants rather than reaching past them to the services and paths
  itself — going straight to the services would take `node_service_events`
  before `node_grant_events`. And
  `Sixnet.Overlay.EgressSelection.deselect_removed_service/2` takes its lock
  unconditionally, before it reads: a writer that takes a lock only sometimes
  has no place in an order.

  ### Where the node's own lock goes

  `node_events` has no org lock (`org_seq: false`), but it does have a subject
  lock, and a subject lock takes its place in an order like any other. It goes
  after the organization locks:

      user_grants (person) → enrollment_events → node_grant_events →
      node_service_events → reach_grant_events → org_egress_events →
      network_policy_events → node_events (subject)

  Membership changes and personal enrollment take the person's `user_grants`
  lock first. Revocation then takes `overlay:render`, under which the removal
  row is written and commits with the revoke, before it updates the node
  projection, which may take `overlay:derp_revocations`.

  A transaction that needs the locks of several organizations takes them all
  in one sorted pass and none after it, because one taken later may sort before
  one it holds. A node may gain a place in another tenant's organization after
  that pass, under that tenant's locks. What turns out to need a lock it does
  not hold rolls back and starts again
  (`Sixnet.Overlay.Nodes.with_fresh_orgs/1`).

  A Desk door's declaration takes the reach and egress org locks up front too:
  approval or withdrawal may need them later in the transaction
  (`Sixnet.Overlay.Services.lock_door_organizations/1`). Other kinds of service
  do not.

  A node is the thing every one of those decisions is about, and it is reached
  from all of them: an enrollment binds one, a grant places one, a service is
  published by one, a path runs between two. Nothing goes the other way — no
  org-scoped writer here is reached FROM a node's stream — so the node is
  downstream of all of it and its lock is taken after all of it.

  The one call that has to be made to obey this is
  `Sixnet.Overlay.Nodes.revoke/3`, which appends to the node's own stream
  first and cascades into four org ledgers afterwards. It takes every
  organization's locks up front, through
  `Sixnet.Overlay.Grants.lock_organizations/1`, before its own append —
  otherwise it holds `node_events:<id>` while waiting for org locks that every
  other writer in this context takes first.

  **One exception, and it is the only one:**
  `Sixnet.Overlay.EnrollmentFlow.register/1`'s FIRST registration enrols a
  node and then grants it an address, so it takes `node_events:<new id>` before
  `node_grant_events:org:<id>`. That id was minted microseconds earlier inside
  the same call and is not yet written anywhere, so no other writer can name it
  and it cannot be half of a cycle. Inverting it is not available either:
  `Sixnet.Overlay.Grants.grant/3` takes the installation-wide
  `overlay:prefix` lock outside the org lock on purpose, and hoisting the org
  lock above the enrolment would put that global lock underneath it. A REBIND
  takes no org lock at all and is bound by the rule in the ordinary way.

  ### `overlay:derp_revocations` is last

  The node projection writes a closed key's `derp_revocations` row under
  `overlay:derp_revocations` (`Sixnet.Overlay.DerpRevocations`), and takes
  it only when it has a row to write. It is taken last, after the node's own
  lock, and nothing is ever held waiting beneath it except locks the same
  transaction already owns the way to: a revocation's grant cascade takes
  each grant's subject lock afterwards, under organization locks it took
  before any of this.

  So no node's lock is taken after it. A transaction that revokes several
  nodes locks every one of them before the first revoke: a machine's removal
  (`Sixnet.Accounts`) and a person's last membership ending
  (`Sixnet.Overlay.UserGrants.reconcile_locked/2`). Otherwise the second
  node's lock would wait beneath this one, while a rotation of that node from
  head holds the node's lock and waits for this one.
  `Sixnet.Overlay.DerpLockOrderTest` pins it.

  `Sixnet.Overlay.LockOrderTest` reads the advisory locks a call actually
  issues and asserts the sequence — the org locks per organization, and the
  subject locks in the whole order above.

  It does not read try-locks, and there is one out of this order:
  `Sixnet.Overlay.UserGrants.member_under_lock?/2` asks for the person's
  `user_grants` lock while it holds the organizations'. It never waits for it,
  so it cannot be half of a cycle.

  The row of a call's `Idempotency-Key` is no advisory lock. A call that shares
  its transaction with its key holds that row from before everything above. A
  policy's save takes it after everything above, and nothing after it
  (`Sixnet.Idempotency`).

  ## What a reducer does with a word it does not know

  Both halves of this are deliberate, and they are opposite:

    * an unknown event **KIND** is ignored. A stream written by a newer deploy
      must not break an older reader mid-rollout, and the events an older
      reducer does understand still fold to a state it can act on.
    * an unknown enum **VALUE** inside a known kind raises. `basis` and
      `status` are `Ecto.Enum` columns whose vocabularies are closed and
      spelled out clause by clause; a payload naming something else is not a
      newer deploy's word, it is a corrupt stream, and a projection written
      from it would disagree with its own events forever.

  So every reducer here ends its `apply_kind/3` with a total catch-all, and
  none of its value-mapping helpers has a last clause.

  A service's own `kind` is the one exception, because it is not an enum: it
  is a word, and a newer deploy may define one this deploy has no row for. It
  folds and loads as the word it is, and such a service is reached by nobody
  (`Sixnet.Overlay.Kinds`).

  ## Who may change an organization's overlay

  The `:overlay` LetMe object, through `Sixnet.Access.check/3`: `read` is any
  member of the organization, `manage` is its owners and admins. It is checked
  **here**, on the doors below, and not in the writers — because the writers are
  also the cascade. Revoking a node in organization A removes its services in
  organization B, and a check inside `Sixnet.Overlay.Services.remove/3` would
  refuse that as a tenant mismatch. A consequence is not a decision, and only
  decisions are authorized.

  ### Which writers are decisions, and which are cascades

  A **decision** is a door somebody knocks on. It is gated here, against the
  organization it acts on, read off the struct it was handed:

    * `grant_address/3` and `deactivate_address/3` — a node's place in one
      tenant. `grant_address/3` is checked against the organization NAMED, not
      the actor's own, because that is whose address is being spent.
    * `put_place/4` and `end_place/4` — a person's device in one tenant's
      organization, checked against the organization named. So are
      `keep_out/4` and `end_absence/4`, which are also the person's alone.
    * `create_enrollment_for_machine/3` — putting a machine on the network,
      checked against the machine's own organization.
    * `place_gateway/3` — the one decision here that is not the tenant's at
      all. See its own doc and `Sixnet.Overlay.Platform`.
    * `declare_service/3` is **not** among them — see below — but
      `approve_service/3` and `remove_service/3` are.
    * `declare_own_service/3` and `remove_own_service/3` — a person's listener
      on their own machine. Their check is ownership of the node, read off its
      row, and not only a tenant role: see their own docs.
    * `grant_reach/2`, `revoke_reach/3` and `expire_reach/3` — one path.
    * `select_egress_service/3` and `set_egress_allowlist/3` — the tenant's
      egress.
    * `revoke_node/4` — the widest of them, and the only one whose object is
      not the organization it affects: see its own doc.

  A **cascade** is a consequence, and it is gated nowhere, because a
  consequence is not a decision. `Sixnet.Overlay.Services.remove/3`,
  `Sixnet.Overlay.ReachGrants.revoke/3`,
  `revoke_for_service/3`, `revoke_for_grantee/3`,
  `revoke_for_grantee_in_org/4`, `Sixnet.Overlay.Grants.derive_platform_defaults/3`,
  `Sixnet.Overlay.ReachGrants.grant_default/4` and
  `Sixnet.Overlay.EgressSelection.deselect_removed_service/2` are all
  reached from a decision that was already authorized in a possibly different
  tenant — revoking a node in organization A removes its services in
  organization B — and a check inside any of them would refuse that as a
  tenant mismatch. They are internal to this context precisely so that
  "authorized" and "reachable" stay the same set.

  `Sixnet.Overlay.UserGrants.reconcile/1` is a cascade of the same kind,
  from a membership and a node rather than from a decision: it grants the
  person's nodes where they belong
  (`Sixnet.Overlay.Grants.ensure_in_transaction/4`), and first places the
  platform's gateway in each of those organizations that has none, through
  `Sixnet.Overlay.Platform.place_gateway/3` — the facts `place_gateway/3`
  writes, not that door, whose `:overlay_platform_manage` is a role rule no
  system principal holds.

  ### The two reads

  `active_reach_grants/2` and `egress_for/2` ask `:overlay_read` against the
  organization. **Neither has a production caller yet**: S9's console and the
  `net_*` MCP tools are the first, and until they land these two doors are
  exercised by tests alone. The check is here rather than owed because a read
  that grows its first caller ungated grows it ungated everywhere.

  ### What is still ungated, and why

  Enrolment and join — `enroll_node/2`, `issue_runtime_token/3`,
  `rename_node/3`, `rotate_node_key/4`, `issue_node_credential/3`,
  `declare_service/3` and the rest of the enrollment family — are S3's, where
  the caller is a node presenting a credential rather than a person holding a
  role. `create_enrollment_for_machine/3` is the exception and says why.
  `record_presence/2` and `declare_advertised_services/2` are authenticated by
  the credential the node presented — the second is the presence surface
  turning the node's own advertisement into declarations, authorized by the
  node's owner in the writer (design §10), not by a role. Gating those on a
  tenant role now would be gating the wrong question.

  `head_register/1` and `head_rotate/1` take **no scope at all**, which is not
  the same as being ungated. The head has no membership anywhere and never
  will: it is authenticated by `HEAD_SHARED_SECRET` at the controller, and what
  authorizes a particular call is the pre-auth key id it presents plus the
  state machine in `Sixnet.Overlay.EnrollmentFlow`. A key nobody minted is
  refused; a key presented with a binding that does not match the one recorded
  declares the enrollment compromised. A `%Actor{}` on those two would be a
  scope with nothing in it, and a tenant check against a caller that belongs to
  no tenant answers nothing.
  """

  require Ecto.Query
  require Logger

  alias Sixnet.Access
  alias Sixnet.Subjects
  alias Sixnet.Subjects.Subject
  alias Sixnet.Overlay.Network
  alias Sixnet.Actor
  alias Sixnet.Overlay.CA
  alias Sixnet.Overlay.Capver
  alias Sixnet.Overlay.Config
  alias Sixnet.Overlay.DerpPlane
  alias Sixnet.Overlay.DeviceApproval
  alias Sixnet.Overlay.Credentials
  alias Sixnet.Overlay.Egress
  alias Sixnet.Overlay.EgressPicture
  alias Sixnet.Overlay.EgressSelection
  alias Sixnet.Overlay.EnrollmentFlow
  alias Sixnet.Overlay.Enrollments
  alias Sixnet.Overlay.FirstClient
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Ingress
  alias Sixnet.Overlay.Health
  alias Sixnet.Overlay.Inspection
  alias Sixnet.Overlay.Kinds
  alias Sixnet.Overlay.InternalToken
  alias Sixnet.Overlay.NetworkPolicy
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeGrantEvent
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.NodeServiceEvent
  alias Sixnet.Overlay.NodeClaims
  alias Sixnet.Overlay.Nodes
  alias Sixnet.Overlay.OrgEgress
  alias Sixnet.Overlay.OrgLink
  alias Sixnet.Overlay.OrgLinks
  alias Sixnet.Overlay.OwnerReach
  alias Sixnet.Overlay.Platform
  alias Sixnet.Overlay.Policies
  alias Sixnet.Overlay.Prefix
  alias Sixnet.Overlay.Presence
  alias Sixnet.Overlay.Renders
  alias Sixnet.Overlay.ReachGrant
  alias Sixnet.Overlay.ReachGrants
  alias Sixnet.Overlay.Refusals
  alias Sixnet.Overlay.Render
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Overlay.Revocation
  alias Sixnet.Overlay.Services
  alias Sixnet.Overlay.SelfRevocation
  alias Sixnet.Overlay.Traffic
  alias Sixnet.Overlay.UserGrantWorker
  alias Sixnet.Overlay.NodeSubject
  alias Sixnet.Overlay.UserGrants
  alias Sixnet.AfterCommit
  alias Sixnet.Repo

  @doc """
  The DERP relay's authorize: a signed lease or revocation for one node key,
  for the region of the relay that asked. See `Sixnet.Overlay.DerpPlane`.
  """
  defdelegate derp_authorize(node_key, region_id), to: DerpPlane, as: :authorize

  @doc "The DERP relay's revocation stream. See `Sixnet.Overlay.DerpPlane`."
  defdelegate derp_next_revocation(cursor, wait_ms), to: DerpPlane, as: :next_revocation

  @doc "The DERP relay's reconcile page. See `Sixnet.Overlay.DerpPlane`."
  defdelegate derp_reconcile(cursor), to: DerpPlane, as: :reconcile

  @doc "The organizations in which a node currently holds an active grant."
  @spec node_organization_ids(Ecto.UUID.t()) :: [Ecto.UUID.t()]
  defdelegate node_organization_ids(node_id), to: Grants, as: :active_organization_ids

  @doc "The `node_capver` this deploy speaks. See `Sixnet.Overlay.Capver`."
  @spec capver() :: pos_integer()
  defdelegate capver, to: Capver, as: :current

  @doc """
  The organization's overlay `/80`, allocating one if it has none.

  See `Sixnet.Overlay.Prefix` for the allocation rule and why slots are
  never recycled.
  """
  @spec prefix(Sixnet.Accounts.Organization.t()) ::
          {:ok, Postgrex.INET.t()} | {:error, term()}
  defdelegate prefix(organization), to: Prefix, as: :ensure

  @doc """
  Records a node's enrolment. See `Sixnet.Overlay.Nodes.enroll/2`.
  """
  defdelegate enroll_node(actor, attrs), to: Nodes, as: :enroll

  @doc """
  Issues a runtime token against a node. See
  `Sixnet.Overlay.Nodes.issue_token/3`.
  """
  defdelegate issue_runtime_token(actor, node, attrs), to: Nodes, as: :issue_token

  @doc "Renames a node. See `Sixnet.Overlay.Nodes.rename/3`."
  defdelegate rename_node(actor, node, name), to: Nodes, as: :rename

  @doc """
  Records a key rotation. See `Sixnet.Overlay.Nodes.rotate_key/4`.
  """
  defdelegate rotate_node_key(actor, node, old_key, new_key), to: Nodes, as: :rotate_key

  @doc """
  Revokes a node, if the actor manages an organization the node is in.

  The organization is **explicit**, and it is the tenant the decision is taken
  in: `:overlay_manage` is a tenant role, so somebody has to be exercising it
  somewhere, and the node itself has no organization to read one off (design
  §3 — a node's tenancy is its grants). The node must be one this organization
  is carrying — a grant row or a durable enrollment binding there (see below) —
  or the actor is deciding about a machine no tenant of theirs is carrying:
  `{:error, :node_not_in_organization}`.

  **The effect is every organization of the tenant at once, and no other
  tenant's.** Saying "this laptop was stolen" in one of a tenant's networks ends
  the node's place in all of them: a half-revoked node is a node somebody can
  still reach. But a device two tenants have is not one tenant's to take from
  the other. So this ends the tenant's claim (`Sixnet.Overlay.Nodes.release/4`),
  and the node itself is revoked only when no tenant has it any longer.

  Answers the node as the tenant now has it, which is revoked either way.

  **The head is told by a durable job**, when the node itself ends.
  `Nodes.revoke/3` commits the
  revocation, removal event and `HeadRemovalWorker` job together. The worker
  deletes the node on the head without network I/O in the owner request.

  The node must be one this organization is carrying — it holds a grant row
  there **or** it has a durable enrollment binding there
  (`Sixnet.Overlay.Nodes.revocable_in/2`, the union). The enrollment half is
  what makes a **pending** node revocable: a first registration now defers its
  grant to `Sixnet.Overlay.GrantWorker`, so a node the head has registered
  may hold no grant row for a moment (or forever, if its enrollment was
  compromised in that window) while its enrollment still records which tenant
  accepted it. A node with neither a grant nor an enrollment in the organization
  is one no tenant of the actor's is carrying: `{:error, :node_not_in_organization}`.
  """
  @spec revoke_node(Actor.t(), Node.t(), Network.t(), String.t()) ::
          {:ok, Node.t()} | {:error, term()}
  def revoke_node(actor, %Node{} = node, %Network{} = organization, reason) do
    with :ok <- manages(actor, organization),
         :ok <- Nodes.revocable_in(node, organization),
         {:ok, revoked} <- Nodes.release(actor, node, organization.tenant_id, reason) do
      {:ok, revoked}
    end
  end

  @doc """
  Issues the node's bearer credential, recording only its hash. See
  `Sixnet.Overlay.Nodes.issue_credential/3`.
  """
  defdelegate issue_node_credential(actor, node, hash), to: Nodes, as: :issue_credential

  @doc """
  Gives a node an address in an organization, if the actor manages **that**
  organization. See `Sixnet.Overlay.Grants.grant/3`.

  The tenant is the one named, never the actor's own: a laptop is granted into
  every organization its owner belongs to, one grant at a time, and each of
  those tenants decides for itself who may hold an address in it. So a scope
  bound elsewhere is `:tenant_mismatch` before any rule runs — including the
  platform's own scope, which is why the gateway has a door of its own:
  `place_gateway/3`, on the platform's authority rather than a customer
  admin's.

  The platform's own edges (design §8) are materialised by this call and by
  `approve_service/3`, and there is no door for deriving them on their own:
  derivation is a consequence of a decision, not a decision, so it stays inside
  `Sixnet.Overlay.Grants` where the decision is written down.
  """
  @spec grant_address(Actor.t(), Node.t(), Network.t()) ::
          {:ok, NodeGrant.t()} | {:error, term()}
  def grant_address(actor, %Node{} = node, %Network{} = organization) do
    with :ok <- manages(actor, organization), do: Grants.grant(actor, node, organization)
  end

  @doc "See `Sixnet.Overlay.UserGrants.reconcile/1`."
  @spec reconcile_user_grants(Ecto.UUID.t()) :: {:ok, UserGrants.outcome()} | {:error, term()}
  defdelegate reconcile_user_grants(user_id), to: UserGrants, as: :reconcile

  @doc "Locks device approval against membership removal inside the caller's transaction."
  defdelegate lock_user_admission(user_id), to: UserGrants, as: :lock

  # What `Sixnet.Accounts` takes and writes inside its own membership,
  # machine and organization transactions. Each runs under locks the caller
  # already holds or is taking in order, and authorizes nothing.

  @doc "Locks a person's full organization set after their person lock: `Sixnet.Overlay.UserGrants.lock_organizations/2`."
  defdelegate lock_user_organizations(user_id, extra_org_ids \\ []),
    to: UserGrants,
    as: :lock_organizations

  @doc "The organizations `lock_user_organizations/2` would lock for these people, as one set: `Sixnet.Overlay.UserGrants.organization_ids_for_users/1`."
  defdelegate organization_ids_for_users(user_ids), to: UserGrants

  @doc "Reconciles a person's grants for a caller that already holds their person lock and the organization locks `lock_user_organizations/2` answered: `Sixnet.Overlay.UserGrants.reconcile_locked/2`."
  defdelegate reconcile_locked_user_grants(user, locked_org_ids),
    to: UserGrants,
    as: :reconcile_locked

  @doc "Removes a machine and everything it holds on the network: `Sixnet.Overlay.Roster.remove_machine/2`."
  defdelegate remove_machine(actor, machine), to: Sixnet.Overlay.Roster

  @doc "Removes a computer, a computer's machine or a runtime and everything it holds on the network: `Sixnet.Overlay.Roster.remove_subject/2`."
  defdelegate remove_subject(actor, subject), to: Sixnet.Overlay.Roster

  @doc "Adds a person to a network: `Sixnet.Overlay.Roster.add_membership/2`."
  defdelegate add_membership(user, network), to: Sixnet.Overlay.Roster

  @doc "Ends a person's membership and the addresses it gave: `Sixnet.Overlay.Roster.end_membership/2`."
  defdelegate end_membership(user, network), to: Sixnet.Overlay.Roster

  @doc "Ends every membership a person holds and marks them removed: `Sixnet.Overlay.Roster.remove_person/1`."
  defdelegate remove_person(user), to: Sixnet.Overlay.Roster

  @doc "Closes a network: `Sixnet.Overlay.Roster.close_network/1`."
  defdelegate close_network(network), to: Sixnet.Overlay.Roster

  @doc "Reopens a closed network: `Sixnet.Overlay.Roster.reopen_network/1`."
  defdelegate reopen_network(network), to: Sixnet.Overlay.Roster

  @doc """
  Has a network ask for approval of people's devices, or stop, if the actor
  manages it. See `Sixnet.Overlay.DeviceApproval.put/3`.
  """
  @spec put_device_approval(Actor.t(), Network.t(), boolean()) ::
          {:ok, Network.t()} | {:error, term()}
  def put_device_approval(actor, %Network{} = network, asks?) do
    with :ok <- manages(actor, network), do: DeviceApproval.put(actor, network, asks?)
  end

  @doc "The devices that wait for approval in a network: `Sixnet.Overlay.DeviceApproval.list/1`."
  defdelegate waiting_devices(network), to: DeviceApproval, as: :list

  @doc "The devices that a network has taken out: `Sixnet.Overlay.DeviceApproval.removed/1`."
  defdelegate removed_devices(network), to: DeviceApproval, as: :removed

  @doc "What a person keeps out of a tenant's networks: `Sixnet.Overlay.PlaceAbsence.of_person/2`."
  defdelegate absences_of_person(tenant_id, person_id),
    to: Sixnet.Overlay.PlaceAbsence,
    as: :of_person

  @doc "Queues a render of every node with an address in the network: `Sixnet.Overlay.RenderWorker.enqueue_organization/1`."
  defdelegate enqueue_network_render(network_id), to: RenderWorker, as: :enqueue_organization

  @doc "Locks the complete organization set before a machine's deletion or admission takes subject locks: `Sixnet.Overlay.NodeSubject.lock_machine_organizations/1`."
  defdelegate lock_machine_organizations(org_ids), to: NodeSubject

  @doc "The organizations a revoke of this node must lock: `Sixnet.Overlay.Nodes.revocation_org_ids/1`."
  defdelegate node_revocation_org_ids(node_id), to: Nodes, as: :revocation_org_ids

  @doc """
  Revokes a node inside the caller's transaction, under the organization set
  the caller has already locked: `Sixnet.Overlay.Nodes.release/5`. A scope's
  own revoke, which authorizes and locks for itself, is `revoke_node/4`.
  """
  defdelegate release_node_under_locks(actor, node, tenant_id, reason, locked_org_ids),
    to: Nodes,
    as: :release

  @doc "Whether a node's control channel is refused because its organization is closed: `Sixnet.Overlay.Nodes.control_closed?/1`."
  defdelegate node_control_closed?(node), to: Nodes, as: :control_closed?

  @doc "`node_control_closed?/1` of one tenant's networks alone."
  defdelegate node_control_closed?(node, tenant_id), to: Nodes, as: :control_closed?

  @doc """
  Lets go of a node for one tenant, in every network of that tenant's at once:
  `Sixnet.Overlay.Nodes.release/4`. For a caller that found the node through
  the tenant, which is all that authorizes it. `revoke_node/4` is for an actor
  in one network.
  """
  defdelegate release_node(actor, node, tenant_id, reason), to: Nodes, as: :release

  @doc """
  Takes back an enrollment one tenant issued, used or not:
  `Sixnet.Overlay.EnrollmentFlow.cancel/4`. For a caller that found the
  enrollment through the tenant, as with `release_node/4`.
  """
  defdelegate cancel_enrollment(actor, enrollment, tenant_id, reason),
    to: EnrollmentFlow,
    as: :cancel

  @doc """
  Confirms a node's own credential and withdraws only that node, even off the
  overlay, and even while an organization it is granted in is closed.
  """
  defdelegate self_revoke_node(node_id, credential), to: SelfRevocation, as: :revoke

  @doc """
  Queues a render of every node granted in the organization, in the caller's
  transaction: for the close or reopen of an organization, which no overlay
  ledger records. See `Sixnet.Overlay.RenderWorker.enqueue_organization/1`.
  """
  @spec enqueue_organization_render(Ecto.UUID.t()) :: {:ok, [Oban.Job.t()]}
  defdelegate enqueue_organization_render(organization_id),
    to: RenderWorker,
    as: :enqueue_organization

  @doc """
  Queues `reconcile_user_grants/1` for one person, off the request path that
  noticed them. A membership write enqueues it in its own transaction, and a
  failed enqueue fails the write; a socket connect or a token poll enqueues it
  as the second net, logs a failed enqueue and carries on, because the overlay
  is never what that request was for. The job is unique per person, so a
  reconnect loop costs one run. See
  `Sixnet.Overlay.UserGrantWorker`.
  """
  @spec enqueue_user_grant_reconciliation(Ecto.UUID.t()) ::
          {:ok, Oban.Job.t()} | {:error, Ecto.Changeset.t()}
  defdelegate enqueue_user_grant_reconciliation(user_id), to: UserGrantWorker, as: :enqueue

  @doc """
  The person's organizations their node is granted in: every live membership
  less those with no placed gateway and the platform organization, in
  organization prefix order. See `Sixnet.Overlay.UserGrants.organizations_for/1`.
  """
  @spec user_grant_organizations(Subject.t()) :: [Network.t()]
  defdelegate user_grant_organizations(user), to: UserGrants, as: :organizations_for

  @doc """
  Stands the platform's gateway up in one organization: an address, a declared
  `gateway` listener and its approval.

  The one decision here that is **not** the tenant's. `grant_address/3` and
  `approve_service/3` are checked against the organization they act on, which
  is right for a customer's own network and impossible for this: the gateway is
  a machine node the platform owns, it needs an address out of the customer's
  `/80` before any node in that tenant can reach the mothership, and there is
  no customer admin in the loop when a deployment brings its own gateway up.
  Until this door existed the only recipe was
  `Sixnet.OverlayFixtures.gateway_fixture/1` borrowing the customer's admin,
  which is a shape a real deployment has no way to produce.

  So the authority is the platform's own — `:overlay_platform_manage`, checked
  against the platform organization, so an owner or admin THERE may place the
  gateway anywhere and a customer's admin is a `:tenant_mismatch` at this door
  exactly as a platform admin is at every other one. `organization` is an
  argument rather than the scope's, and it is one organization at a time: the
  gateway holds a grant in every tenant it serves and each of those is its own
  fact.

  See `Sixnet.Overlay.Platform` for what is appended, why it is three
  transactions rather than one, and what a second call finds.
  """
  @spec place_gateway(Actor.t(), Node.t(), Network.t()) ::
          {:ok, Platform.placement()} | {:error, term()}
  def place_gateway(actor, %Node{} = node, %Network{} = organization) do
    with :ok <- platform_manages(actor) do
      Platform.place_gateway(actor, node, organization)
    end
  end

  @doc """
  The network's gateway endpoint, placing the platform's gateway there first
  if the network has none and the platform has one. A network gets its
  gateway with its first enrolment. `{:error, :no_gateway}` when the
  installation has no gateway, or it could not be placed.
  """
  @spec ensure_gateway(Network.t()) ::
          {:ok, %{address: String.t(), port: pos_integer()}} | {:error, :no_gateway}
  def ensure_gateway(%Network{id: id} = network) do
    with {:error, :no_gateway} <- gateway_endpoint(id),
         %Node{} = gateway <- Platform.gateway_node() do
      actor = Actor.system(:overlay_enrolment, network_id: Network.platform_id())
      :ok = UserGrants.place_gateway_in(actor, gateway, network)
      gateway_endpoint(id)
    else
      {:ok, endpoint} -> {:ok, endpoint}
      nil -> {:error, :no_gateway}
    end
  end

  @doc """
  The platform organization — the tenant `place_gateway/3`'s authority is
  checked against.

  The two reads a caller needs before it can call that door: this says whose
  authority to build a scope on, `platform_gateway_node/0` says what to place.
  Both are `Sixnet.Overlay.Platform`'s, and both are here so a caller outside
  this context never has to name a module the facade keeps to itself.
  """
  @spec platform_organization() :: Network.t()
  defdelegate platform_organization, to: Platform, as: :organization

  @doc """
  The node the platform's gateway runs on, or `nil` while none is placed.
  See `Sixnet.Overlay.Platform.gateway_node/0`.
  """
  @spec platform_gateway_node() :: Node.t() | nil
  defdelegate platform_gateway_node, to: Platform, as: :gateway_node

  @doc """
  Where to dial an organization's gateway, or `{:error, :no_gateway}`.
  See `Sixnet.Overlay.Grants.gateway_endpoint/1`.

  The surface's door onto that read, and scopeless like the read itself: an
  organization's gateway endpoint is not a secret and not a decision — it is
  the precondition a caller checks BEFORE it decides anything. Both surface
  callers are past their own authorization when they ask.
  `SixnetWeb.DeviceController` has taken the approver through
  `:overlay_manage` and is refusing on the page rather than provisioning a
  server that could never finish joining; `SixnetWeb.MCPAuthController` is
  redeeming a device code that was approved through that same gate and refuses
  before it mints one-time material nothing could spend.
  """
  @spec gateway_endpoint(Ecto.UUID.t()) ::
          {:ok, %{address: String.t(), port: pos_integer()}} | {:error, :no_gateway}
  defdelegate gateway_endpoint(organization_id), to: Grants

  @doc """
  Places the service of the organization's dedicated Sites computer. See
  `Sixnet.Overlay.Services.place_site_runtime/2`.
  """
  defdelegate place_site_runtime(organization_id), to: Services

  @doc "`place_site_runtime/1`, recording who asked for it."
  defdelegate place_site_runtime(organization_id, actor), to: Services

  @doc "The organization's Sites service as it is now, to be asked before every connection."
  defdelegate site_runtime_service(organization_id), to: Services

  @doc """
  Leases one connection through the platform gateway to an approved service:
  `Sixnet.Overlay.Gateway.Lease.acquire/1`. It authorizes nothing; the
  caller has already decided this service may be reached.
  """
  defdelegate lease_gateway_connection(node_service_id),
    to: Sixnet.Overlay.Gateway.Lease,
    as: :acquire

  @doc """
  What a client asks the gateway for a lease with, when it dials the gateway
  itself: `Sixnet.Overlay.Gateway.Lease.request/1`. It authorizes nothing,
  as `lease_gateway_connection/1` does not.
  """
  defdelegate gateway_lease_request(node_service_id),
    to: Sixnet.Overlay.Gateway.Lease,
    as: :request

  @doc """
  Ends a node's grant, keeping its slot, if the actor manages the organization
  the grant is in. See `Sixnet.Overlay.Grants.deactivate/3`.
  """
  @spec deactivate_address(Actor.t(), NodeGrant.t(), String.t()) ::
          {:ok, NodeGrant.t()} | {:error, term()}
  def deactivate_address(actor, %NodeGrant{} = grant, reason) do
    with :ok <- manages(actor, grant), do: Grants.deactivate(actor, grant, reason)
  end

  @doc """
  Gives a person's device its own place in an organization, if the actor
  manages that organization. See `Sixnet.Overlay.UserGrants.put_place/4`.
  """
  @spec put_place(Actor.t(), Node.t(), Network.t(), Ecto.UUID.t() | nil) ::
          {:ok, NodeGrant.t() | :absent} | {:error, term()}
  def put_place(actor, %Node{} = node, %Network{} = organization, enrollment_id) do
    with :ok <- manages(actor, organization),
         do: UserGrants.put_place(actor, node, organization, enrollment_id)
  end

  @doc """
  Ends a person's device's own place in an organization, if the actor manages
  that organization. See `Sixnet.Overlay.UserGrants.end_place/4`.
  """
  @spec end_place(Actor.t(), Node.t(), Network.t(), Ecto.UUID.t() | nil) ::
          {:ok, NodeGrant.t() | :removed} | {:error, term()}
  def end_place(actor, %Node{} = node, %Network{} = organization, enrollment_id) do
    with :ok <- manages(actor, organization),
         do: UserGrants.end_place(actor, node, organization, enrollment_id)
  end

  @doc """
  Keeps a person's device out of an organization, for the person, if the actor
  manages that organization and is that person. See
  `Sixnet.Overlay.UserGrants.keep_out/4`.
  """
  @spec keep_out(Actor.t(), Node.t(), Network.t(), Ecto.UUID.t() | nil) ::
          {:ok, UserGrants.absence()} | {:error, term()}
  def keep_out(actor, %Node{} = node, %Network{} = organization, enrollment_id) do
    with :ok <- manages(actor, organization),
         do: UserGrants.keep_out(actor, node, organization, enrollment_id)
  end

  @doc "Ends `keep_out/4`. See `Sixnet.Overlay.UserGrants.end_absence/4`."
  @spec end_absence(Actor.t(), Node.t(), Network.t(), Ecto.UUID.t() | nil) ::
          {:ok, UserGrants.absence()} | {:error, term()}
  def end_absence(actor, %Node{} = node, %Network{} = organization, enrollment_id) do
    with :ok <- manages(actor, organization),
         do: UserGrants.end_absence(actor, node, organization, enrollment_id)
  end

  @doc """
  Declares a listener on a node. See `Sixnet.Overlay.Services.declare/3`.
  """
  defdelegate declare_service(actor, node, attrs), to: Services, as: :declare

  @doc """
  Admits a declared service, if the actor manages the organization it was
  declared in. See `Sixnet.Overlay.Services.approve/3`.
  """
  @spec approve_service(Actor.t(), NodeService.t(), String.t()) ::
          {:ok, NodeService.t()} | {:error, term()}
  def approve_service(actor, %NodeService{} = service, reason) do
    with :ok <- manages(actor, service), do: Services.approve(actor, service, reason)
  end

  @doc """
  Says what listens on a port of a node in an organization, if the actor
  manages that organization. Sending it again answers the same service.

  `attrs` names the `:kind`, the `:port` and the `:destination`. A withdrawn
  service of the same kind is declared again on its own history and waits for
  approval again. A port that holds anything else, a live service of another
  kind or destination or a withdrawn one of another kind, is
  `{:error, {:port_taken, held}}`: withdraw a live one first. A node with no
  active address in the organization is `{:error, :node_not_active}`, asked
  under the lock that ending an address takes.

  A `:vmrunner` is `{:error, :server_only}`: its server declares it, in its
  heartbeat.

  `attrs` may name the `:desk_machine_id` whose door this is. `opts` are for
  that door too, and neither is for a kind no client declares
  (`Sixnet.Overlay.Services.server_kinds/0`), which is `{:error,
  :server_only}`:

    * `rekind: :listener` lets a withdrawn service of another kind become this
      one, as `Sixnet.Overlay.Services.declare_or_reenter/4` says. A live one
      still keeps its port.
    * `approve: reason` approves it in the same transaction, so it is never
      seen waiting. One already approved is left as it is.
  """
  @spec put_service(Actor.t(), Network.t(), Node.t(), map(), [
          {:rekind, :listener} | {:approve, String.t()}
        ]) :: {:ok, NodeService.t()} | {:error, term()}
  def put_service(actor, %Network{id: org_id} = organization, %Node{} = node, attrs, opts \\ []) do
    with :ok <- manages(actor, organization),
         :ok <- declarable_by_client(attrs.kind, opts) do
      AfterCommit.transact(fn ->
        with :ok <- Grants.lock_org(NodeGrantEvent, org_id),
             :ok <- holds_address(node, org_id),
             {:ok, service} <-
               Services.declare_or_reenter(
                 actor,
                 node,
                 Map.put(attrs, :organization_id, org_id),
                 Keyword.take(opts, [:rekind])
               ),
             :ok <- as_declared(service, attrs) do
          approve_put(actor, service, opts[:approve])
        end
      end)
    end
  end

  # A runner's door first, whatever the call says besides
  # (`Sixnet.Overlay.FirstClient`).
  defp declarable_by_client(kind, opts) do
    with :ok <- FirstClient.put_by_a_client(kind), do: declarable_with(kind, opts)
  end

  defp declarable_with(_kind, []), do: :ok

  defp declarable_with(kind, _opts),
    do: if(kind in Services.server_kinds(), do: {:error, :server_only}, else: :ok)

  defp approve_put(_actor, service, nil), do: {:ok, service}
  defp approve_put(_actor, %NodeService{status: :approved} = service, _reason), do: {:ok, service}
  defp approve_put(actor, service, reason), do: Services.approve(actor, service, reason)

  defp holds_address(%Node{id: node_id}, org_id) do
    case Repo.get_by(NodeGrant, node_id: node_id, organization_id: org_id) do
      %NodeGrant{status: :active} -> :ok
      _ended_or_none -> {:error, :node_not_active}
    end
  end

  defp as_declared(%NodeService{kind: kind, destination: destination}, %{
         kind: kind,
         destination: destination
       }),
       do: :ok

  defp as_declared(%NodeService{} = held, _attrs),
    do: {:error, {:port_taken, Map.take(held, [:kind, :destination])}}

  @doc """
  Withdraws a service, if the actor manages the organization it was declared
  in. See `Sixnet.Overlay.Services.remove/3`.
  """
  @spec remove_service(Actor.t(), NodeService.t(), String.t()) ::
          {:ok, NodeService.t()} | {:error, term()}
  def remove_service(actor, %NodeService{} = service, reason) do
    with :ok <- manages(actor, service), do: Services.remove(actor, service, reason)
  end

  @doc """
  Declares and approves a bound Desk host's door, the `desk` service on its
  machine's node, which the machine's operators then reach
  (`Sixnet.Overlay.OperatorReach`). See
  `Sixnet.Overlay.Services.declare_machine_service/3`.

  Ungated here, as the binding's `ssh` is: `Sixnet.Sessions.Door.open/4`
  decides it, on the host's own scope and the machine its address names.
  """
  @spec declare_machine_door(Subject.t(), pos_integer(), Ecto.UUID.t() | nil) ::
          {:ok, NodeService.t()} | {:error, term()}
  def declare_machine_door(%Subject{kind: "machine"} = machine, port, desk_machine_id \\ nil),
    do:
      Services.declare_machine_service(machine, :desk, port,
        desk_machine_id: desk_machine_id,
        rekind: :listener
      )

  @doc """
  Withdraws a Desk core's door, the `desk` service on `port` of `node`, as the
  core closes it. Ungated here as `declare_machine_door/3` is:
  `Sixnet.Sessions.Door.withdraw/4` decides it. See
  `Sixnet.Overlay.Services.remove_door/5`.
  """
  @spec withdraw_door(term(), Node.t(), Ecto.UUID.t(), pos_integer(), Ecto.UUID.t() | nil) ::
          {:ok, NodeService.t()} | {:error, term()}
  defdelegate withdraw_door(actor, node, organization_id, port, desk_machine_id),
    to: Services,
    as: :remove_door

  @doc """
  Withdraws the doors a Desk install declared before `door` on its node.
  Ungated: the declaring door's own transaction calls it
  (`Sixnet.Sessions.Door`). See
  `Sixnet.Overlay.Services.withdraw_earlier_doors/3`.
  """
  defdelegate withdraw_earlier_doors(actor, door, desk_machine_id), to: Services

  @doc """
  The live `desk` services off the door's port, for an operator's review.
  See `Sixnet.Overlay.Services.stale_doors/1`.
  """
  defdelegate stale_doors(door_port), to: Services

  @doc """
  Withdraws one reviewed stale door, as an operator.
  See `Sixnet.Overlay.Services.withdraw_stale_door/2`.
  """
  defdelegate withdraw_stale_door(service_id, door_port), to: Services

  @doc """
  Declares a listener on the caller's OWN machine, and approves it in the same
  call when the caller manages the organization.

  The person's decision, made through the mothership with their own
  credential rather than claimed by the node's heartbeat, which may not name
  these kinds at all (`Sixnet.Overlay.Services`' `@user_self_declarable`).
  Only `Sixnet.Overlay.OwnerReach.kinds/0` come through this door — `api`,
  `ssh` and `desk`, the kinds a person opens to their own other machines — and
  anything else is `{:error, :kind_not_allowed}`. The platform's gateway
  reaches the `api` as it reaches every node's own, and never the `ssh` or
  the `desk` (`Sixnet.Overlay.Kinds.for_gateway?/1`).

  `node_ref` is an overlay address, a node id or a DNS label, resolved in the
  scope's organization and nowhere else. The checks run in this order, and
  none of them appends:

    * a scope with no person behind it — an API key — is
      `{:error, :person_required}`: "your machine" means nothing to a key;
    * the caller must be a member of the organization (`:overlay_read`);
    * a reference this organization cannot name is `{:error, :node_not_found}`,
      saying nothing about whose node it might be elsewhere;
    * a node this organization CAN name but that is not the caller's —
      `node.user_id`, read off the row — is `{:error, :not_your_machine}`;
    * a node whose address here has ended is `{:error, :node_not_granted}`.

  Then, in one transaction, `Services.declare_or_reenter/3` — so declaring
  twice is one service, and declaring after `remove_own_service/3` re-enters
  the same one — and, when the service is not yet approved, `Services.approve/3`,
  whose `approved` derives the person's paths. The service is approved at once
  when the person manages the organization, or when it is a `:desk` door the
  core itself opened, which `Sixnet.Sessions.Door.open/4` says with
  `approve: :desk_door`: only its owner's own nodes reach a desk door and the
  core admits only its owner, so an admin's word adds nothing. A `:desk`
  declared any other way (`net_service_declare`, on whatever port it names)
  waits for an admin like `:ssh` and `:api`, so this door never opens sshd's
  port without one. A plain member's services wait as `declared` for an
  admin's approval, as every other service does: the approval is still an
  `approved` written by somebody entitled to write it. A port already holding a live
  service of another kind is `{:error, {:port_taken, %{kind: kind}}}`, and
  nothing is appended.

  `desk_machine_id:` names the Desk install whose door is declaring, which
  the `declared` records, and `rekind: :listener` says the declaring process
  is the one listening on the port, which may re-kind a withdrawn row
  (`Services.declare_or_reenter/4`); only `Sixnet.Sessions.Door` says it.

  Returns the service, whether it is approved, and the name the machine
  answers to in this organization.
  """
  @spec declare_own_service(
          Actor.t(),
          String.t(),
          %{kind: atom(), port: pos_integer()},
          [
            {:approve, :desk_door}
            | {:desk_machine_id, Ecto.UUID.t() | nil}
            | {:rekind, :listener}
          ]
        ) ::
          {:ok, %{service: NodeService.t(), approved?: boolean(), name: String.t()}}
          | {:error, term()}
  def declare_own_service(%Actor{} = actor, node_ref, %{kind: kind, port: port}, opts \\ []) do
    with {:ok, user} <- person(actor),
         :ok <- reads(actor, acting_in(actor)),
         :ok <- own_kind(kind),
         {:ok, grant} <- named_node(acting_in(actor), node_ref),
         :ok <- owned_by(grant.node, user),
         :ok <- still_granted(grant) do
      attrs = %{
        organization_id: grant.organization_id,
        kind: kind,
        port: port,
        desk_machine_id: Keyword.get(opts, :desk_machine_id)
      }

      AfterCommit.transact(fn ->
        with {:ok, service} <-
               Services.declare_or_reenter(
                 actor,
                 grant.node,
                 attrs,
                 Keyword.take(opts, [:rekind])
               ),
             :ok <- same_kind(service, kind),
             {:ok, service} <- approve_own(actor, service, Keyword.get(opts, :approve)) do
          {:ok,
           %{
             service: service,
             approved?: service.status == :approved,
             name: Render.hostname(grant, overlay_base_domain())
           }}
        end
      end)
    end
  end

  @doc """
  Withdraws the live service on a port of a machine, when the caller owns the
  machine or manages the organization; through `Services.remove/3`, every
  path to it goes in the same transaction.

  `target` names the `:port` and, optionally, the `:kind` the caller means to
  withdraw. `node_ref` resolves as in `declare_own_service/3`, and an unnamed
  node is `{:error, :node_not_found}`. No live service on that port — never
  declared, or already withdrawn — is `{:error, :service_not_found}`. A named
  kind the port does not hold is `{:error, {:kind_mismatch, %{kind: held}}}`:
  `net unserve ssh` withdraws ssh, never whatever else the port carries.

  Owners withdraw what owners open: a person's machine holds only the kinds
  of `Sixnet.Overlay.OwnerReach.kinds/0`, `api`, `ssh` and `desk`, so its
  owner may withdraw anything on it, an `api` its heartbeat declared and an
  admin approved included. A caller who neither owns the node nor manages the
  organization is `{:error, :not_your_machine}`.
  """
  @spec remove_own_service(Actor.t(), String.t(), %{
          optional(:kind) => atom() | nil,
          port: pos_integer()
        }) :: {:ok, NodeService.t()} | {:error, term()}
  def remove_own_service(%Actor{} = actor, node_ref, %{port: port} = target) do
    with :ok <- reads(actor, acting_in(actor)),
         {:ok, grant} <- named_node(acting_in(actor), node_ref),
         {:ok, service} <- Services.live_on_port(grant.node_id, grant.organization_id, port),
         :ok <- named_kind(service, Map.get(target, :kind)),
         {:ok, reason} <- withdrawal_reason(actor, grant.node) do
      Services.remove(actor, service, reason)
    end
  end

  @doc """
  A person revokes a node they own — a phone they lost, a laptop they sold —
  in every organization of their tenant it is granted in, with no admin in the
  loop. The door's check is ownership read off their tenant's claim, as
  `declare_own_service/3` reads it; a teammate of any role is told
  `not_your_machine`.
  """
  @spec revoke_own_node(Actor.t(), Ecto.UUID.t(), String.t()) ::
          {:ok, Node.t()} | {:error, :unknown | :not_your_machine | term()}
  def revoke_own_node(%Actor{} = actor, node_id, reason)
      when is_binary(node_id) and is_binary(reason) do
    with {:ok, user} <- person(actor),
         %Node{} = node <- Repo.get(Node, node_id) || {:error, :unknown},
         :ok <- owned_by(NodeClaims.seen_by(node, user.tenant_id), user),
         {:ok, revoked} <- Nodes.release(actor, node, user.tenant_id, reason) do
      {:ok, revoked}
    end
  end

  defp person(%Actor{kind: "user", id: id}) when is_binary(id) do
    case Subjects.get(id) do
      %Subject{kind: "user", removed_at: nil} = user -> {:ok, user}
      _other -> {:error, :person_required}
    end
  end

  defp person(%Actor{}), do: {:error, :person_required}

  # The network the actor is acting in, or `nil`, which every check refuses.
  defp acting_in(%Actor{network_id: nil}), do: nil
  defp acting_in(%Actor{network_id: id}), do: Repo.get(Network, id)

  defp owned_by_actor?(%Node{user_id: user_id}, %Actor{kind: "user", id: user_id})
       when is_binary(user_id),
       do: true

  defp owned_by_actor?(%Node{}, %Actor{}), do: false

  defp own_kind(kind) do
    if kind in OwnerReach.kinds(), do: :ok, else: {:error, :kind_not_allowed}
  end

  defp named_node(%Network{} = organization, node_ref) do
    case Inspection.resolve_endpoint(organization, node_ref) do
      {:ok, grant} -> {:ok, seen(grant)}
      :not_found -> {:error, :node_not_found}
    end
  end

  # The grant with its node as the grant's own organization has it.
  defp seen(%NodeGrant{organization_id: org_id} = grant),
    do: [Repo.preload(grant, :node)] |> NodeClaims.with_nodes_seen(org_id) |> hd()

  # The owner is the tenant's claim on the node. A machine's or a case runtime's
  # node has no `user_id`, so it is nobody's "own" machine.
  defp owned_by(%Node{user_id: user_id}, %Subject{kind: "user", id: user_id}), do: :ok
  defp owned_by(%Node{}, _not_the_owner), do: {:error, :not_your_machine}

  defp still_granted(%NodeGrant{status: :active}), do: :ok
  defp still_granted(%NodeGrant{}), do: {:error, :node_not_granted}

  # A live service already on the port keeps the kind it was declared with
  # (`Services.declare_or_reenter/3`), and approving it here would admit a
  # listener nobody asked this door for.
  defp same_kind(%NodeService{kind: kind}, kind), do: :ok
  defp same_kind(%NodeService{kind: other}, _kind), do: {:error, {:port_taken, %{kind: other}}}

  defp approve_own(_actor, %NodeService{status: :approved} = service, _approve),
    do: {:ok, service}

  # A person's own desk door, opened by their core, is approved whoever they
  # are in the organization: only that person's own nodes reach it
  # (OwnerReach's owner-only kinds) and the core admits only that person, so
  # an admin's word adds nothing. A desk declared any
  # other way names any port it likes, sshd's included, so it takes the
  # admin rule below.
  defp approve_own(actor, %NodeService{} = service, approve) do
    case FirstClient.approved_for_its_owner(service, approve) do
      {:ok, reason} -> Services.approve(actor, service, reason)
      :error -> approve_as_admin(actor, service)
    end
  end

  defp approve_as_admin(actor, %NodeService{} = service) do
    case manages(actor, service) do
      :ok -> Services.approve(actor, service, "declared and approved by its owner, an admin")
      {:error, _not_an_admin} -> {:ok, service}
    end
  end

  defp named_kind(%NodeService{}, nil), do: :ok
  defp named_kind(%NodeService{kind: kind}, kind), do: :ok
  defp named_kind(%NodeService{kind: held}, _kind), do: {:error, {:kind_mismatch, %{kind: held}}}

  # The owner's own reason first: a person's machine holds only kinds its
  # owner may open (`Services.user_kinds/0`), so its owner may withdraw any.
  defp withdrawal_reason(%Actor{} = actor, %Node{} = node) do
    cond do
      owned_by_actor?(node, actor) -> {:ok, "withdrawn by its owner"}
      manages(actor, acting_in(actor)) == :ok -> {:ok, "withdrawn by an admin"}
      true -> {:error, :not_your_machine}
    end
  end

  @doc """
  Opens a path from a node to a declared service, if the actor manages the
  **service's** organization. See `Sixnet.Overlay.ReachGrants.grant/2`.

  That tenant is the one the path is written into, so it is the one the
  decision is checked against — read off the service rather than off the
  scope. The service is loaded here for exactly that reason, and a
  `:service_id` naming nothing is `{:error, :unknown_service}` before any rule
  runs: there is no organization to check the actor against. An actor bound
  somewhere else is `{:error, :tenant_mismatch}`, like every other door here.

  `Sixnet.Overlay.ReachGrants.grant/2` still refuses a service declared
  anywhere but the scope's own organization. That check is now the writer
  restating what this door has already established, which is where a tenant
  check belongs — not the only place it happens.
  """
  @spec grant_reach(Actor.t(), map()) :: {:ok, ReachGrant.t()} | {:error, term()}
  def grant_reach(actor, attrs) do
    with {:ok, service} <- Services.fetch(attrs.service_id),
         :ok <- manages(actor, service) do
      ReachGrants.grant(actor, attrs)
    end
  end

  @doc "An organization's 6net machines as a desk lists them: `Sixnet.Overlay.Inspection.machines/1`."
  defdelegate machines(organization), to: Inspection

  @doc "An organization's network map as the network page draws it: `Sixnet.Overlay.Inspection.network/1`."
  defdelegate network(organization), to: Inspection

  # The rest of the one reader, for the `net_*` tools. Each takes an
  # organization and authorizes nothing: the org tools call
  # `Sixnet.Access.check/3` first and the platform-admin tools hold staff
  # scope, as `Sixnet.Overlay.Inspection` says.

  @doc "`machines/1` with presence cut to what a member may see: `Sixnet.Overlay.Inspection.machines_for_display/1`."
  defdelegate machines_for_display(organization), to: Inspection

  @doc "Who has this node, as the claim it is read through says: `Sixnet.Overlay.Inspection.owner/1`."
  defdelegate node_owner(node), to: Inspection, as: :owner

  @doc "What nodes last said of themselves, for the tenant that has them: `Sixnet.Overlay.Presence.reports/1`."
  defdelegate presence_reports(node_ids), to: Presence, as: :reports

  @doc "An organization's declared services and its egress: `Sixnet.Overlay.Inspection.services/1`."
  defdelegate services(organization), to: Inspection

  @doc "The services on one node. See `Sixnet.Overlay.Inspection.services_on/2`."
  defdelegate services_on(organization, node_id), to: Inspection

  @doc "What one node reaches and what reaches it: `Sixnet.Overlay.Inspection.reach/2`."
  defdelegate reach(organization, node_id), to: Inspection

  @doc "Every path in the organization, ended ones included. See `Sixnet.Overlay.Inspection.paths/1`."
  defdelegate paths(organization), to: Inspection

  @doc "The paths with one node at either end. See `Sixnet.Overlay.Inspection.paths_of/2`."
  defdelegate paths_of(organization, node_id), to: Inspection

  @doc "Whether `src` may reach `dst` on `port`, by the rendered filters: `Sixnet.Overlay.Inspection.check/4`."
  defdelegate check(organization, src, dst, port, proto \\ 6), to: Inspection

  @doc "The node grant a label, address or id names: `Sixnet.Overlay.Inspection.resolve_grant/2`."
  defdelegate resolve_grant(organization, ref), to: Inspection

  @doc "One node's World and config at a revision: `Sixnet.Overlay.Inspection.world/3`."
  defdelegate world(organization, node_id, revision), to: Inspection

  @doc "An organization's network events, newest first: `Sixnet.Overlay.Inspection.timeline/2`."
  defdelegate timeline(organization, opts \\ []), to: Inspection

  @doc "The rendered changes after a cursor: `Sixnet.Overlay.Inspection.changes/3`."
  defdelegate changes(organization, since, limit), to: Inspection

  @doc "An organization's liveness signals: `Sixnet.Overlay.Health.report/1`."
  defdelegate health(organization), to: Health, as: :report

  @doc """
  One machine's or one link's traffic in an organization, for a caller that
  has already authorized: `Sixnet.Overlay.Traffic.summary/3`. A scope's own
  read goes through `traffic_summary/2`.
  """
  defdelegate organization_traffic(organization, args), to: Traffic, as: :summary

  @doc """
  The refused 6net edges the caller should hear about in the scope's
  organization. A member of it (`:overlay_read`) with a person behind the
  scope; see `Sixnet.Overlay.Refusals.edges/1` for which edges.
  """
  @spec refused_edges(Actor.t()) :: {:ok, [Refusals.edge()]} | {:error, term()}
  def refused_edges(%Actor{} = actor) do
    with {:ok, viewer} <- viewer(actor), do: {:ok, Refusals.edges(viewer)}
  end

  @doc "Stops listing one refused edge to the caller. Idempotent."
  @spec mute_refusal(Actor.t(), String.t()) :: :ok | {:error, term()}
  def mute_refusal(%Actor{} = actor, refusal_id) do
    with {:ok, viewer} <- viewer(actor), do: Refusals.mute(viewer, refusal_id)
  end

  @doc "Lists one refused edge to the caller again. Idempotent."
  @spec unmute_refusal(Actor.t(), String.t()) :: :ok | {:error, term()}
  def unmute_refusal(%Actor{} = actor, refusal_id) do
    with {:ok, viewer} <- viewer(actor), do: Refusals.unmute(viewer, refusal_id)
  end

  @typedoc """
  What a person picked on a refusal's Allow page: from `:this_machine` until
  `expires_at`, or from `:all_my_machines` with no clock, over `kind`.
  """
  @type allow_choice :: %{
          reach: :this_machine | :all_my_machines,
          kind: atom(),
          expires_at: DateTime.t() | nil
        }

  @doc """
  Allows the edge one refused connection names, as its Allow page asks.

  The edge is read through `Sixnet.Overlay.Refusals.visible_edge/2`, so a
  caller who may not see it is `{:error, :not_found}` whatever became of its
  machines, and only one who may see it hears `{:error, :machine_gone}`. Of
  those, the destination machine's owner or a manager of the organization may
  allow (`Sixnet.Overlay.Refusals.may_allow?/2`); anyone else is
  `{:error, :not_allowed}`. Then, before anything is written: the
  destination must be this organization's own machine or a person's
  (`Sixnet.Overlay.Refusals.allowable?/1`) — never the platform's gateway,
  which holds a grant in every customer organization — else
  `:not_allowable`, as is an edge whose source machine is there by a link
  (`Sixnet.Overlay.Refusals.allowable_from?/1`);
  `:this_machine` needs an `expires_at` (`:expiry_required`, invariant 3) in
  the future and at most a year out (else `:invalid_choice`), and
  is `:invalid_choice` on an edge between one person's machines — owner reach
  opens every `api` and `ssh` there with no clock, so an expiry would mean
  nothing and the page offers only `:all_my_machines`; `:all_my_machines`
  needs one person to own both ends (`:not_same_owner`); any other `reach` is
  `:invalid_choice`; and the kind must be one
  `Sixnet.Overlay.Refusals.allowable_kinds/1` offers on the destination
  (`:kind_not_allowed`).

  Then in one transaction, in the lock order of this moduledoc:

    1. the service on the refused port — the live one if there is one, else
       `choice.kind` declared there. A live one that is approved is used as
       it is, whatever its kind; one still waiting that is of another kind is
       `{:error, :kind_mismatch}`, so an Allow never approves a listener
       nobody asked it for. When the source is the organization's gateway
       and the service is of a kind the gateway is given no path to
       (`Sixnet.Overlay.Kinds.for_gateway?/1`: `ssh`, `desk`, and a service
       of a kind this release has no row for unless it carries a `reach` the
       gateway is in), it is `{:error, :not_for_gateway}` and nothing is
       kept: the gateway reaches a person's `api`, never their `ssh`. From
       any other source, a live service nobody reaches
       (`Sixnet.Overlay.Refusals.reached_by_nobody?/1`) is
       `{:error, :not_allowable}`;
    2. approved, when the caller manages the organization — otherwise it
       waits for an admin, as every service a member declares does;
    3. the path: `:this_machine` is an `explicit` grant from the source
       machine until `choice.expires_at`, through
       `ReachGrants.grant_explicit/4`; `:all_my_machines` is owner reach
       (`same_owner`, no clock), derived now through `OwnerReach.for_service/3`
       if the service is approved and at its approval otherwise.

  `opened` says whether the edge renders now or once the service is approved.
  """
  @spec allow_refusal(Actor.t(), String.t(), allow_choice()) ::
          {:ok, %{service: NodeService.t(), approved?: boolean(), opened: :now | :on_approval}}
          | {:error,
             :person_required
             | :not_found
             | :machine_gone
             | :not_allowed
             | :not_allowable
             | :not_for_gateway
             | :not_same_owner
             | :kind_not_allowed
             | :expiry_required
             | :invalid_choice
             | :kind_mismatch
             | term()}
  def allow_refusal(%Actor{} = actor, refusal_id, %{reach: reach, kind: kind} = choice) do
    with {:ok, viewer} <- viewer(actor),
         {:ok, edge, %{refusal: refusal, source: source, destination: destination}} <-
           Refusals.visible_edge(viewer, refusal_id),
         :ok <- may_allow(viewer, destination.node),
         :ok <- allowable(source, destination),
         :ok <- not_a_desk_door(destination, refusal.port, edge),
         :ok <- reach_shape(reach, choice, source.node, destination.node),
         :ok <- allowable_kind(destination, kind) do
      attrs = %{organization_id: destination.organization_id, kind: kind, port: refusal.port}

      fn ->
        # Asked again under the lock every `declared` takes: a door withdrawn
        # since the first ask is still a Desk's port.
        with :ok <- Grants.lock_org(NodeServiceEvent, destination.organization_id),
             :ok <- not_a_desk_door(destination, refusal.port, edge),
             {:ok, service} <- Services.declare_or_reenter(actor, destination.node, attrs),
             :ok <- not_for_gateway(source, service),
             :ok <- reached_by_somebody(service),
             {:ok, service} <- approve_to_allow(viewer, actor, service, kind),
             {:ok, opened} <- open_allowed(actor, reach, choice, source.node, service) do
          {:ok, %{service: service, approved?: service.status == :approved, opened: opened}}
        end
      end
      |> AfterCommit.transact()
      |> on_machine(edge)
    end
  end

  # A withdrawn Desk door comes back when its Desk restarts and declares it,
  # never by an Allow, of its own kind or another (T-241).
  defp not_a_desk_door(destination, port, edge) do
    withdrawn = Refusals.withdrawn_service(destination, port)

    if Refusals.desk_door?(withdrawn),
      do: on_machine({:error, {:port_taken, %{kind: withdrawn.kind}}}, edge),
      else: :ok
  end

  # A port a withdrawn service keeps is refused naming the machine, as a
  # person reads it.
  defp on_machine({:error, {:port_taken, held}}, edge),
    do: {:error, {:port_taken, Map.put(held, :machine, edge.destination)}}

  defp on_machine(result, _edge), do: result

  @doc """
  The Allow page's reading of one refusal, for a member with a person behind
  the scope. See `Sixnet.Overlay.Refusals.page/2`.
  """
  @spec refusal_page(Actor.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def refusal_page(%Actor{} = actor, refusal_id) do
    with {:ok, viewer} <- viewer(actor), do: Refusals.page(viewer, refusal_id)
  end

  defp may_allow(viewer, %Node{user_id: owner_id}) do
    if Refusals.may_allow?(viewer, %{destination_owner_id: owner_id}),
      do: :ok,
      else: {:error, :not_allowed}
  end

  defp reach_shape(:this_machine, choice, source, destination) do
    cond do
      Refusals.same_owner?(source, destination) -> {:error, :invalid_choice}
      not is_struct(choice[:expires_at], DateTime) -> {:error, :expiry_required}
      within_a_year?(choice.expires_at) -> :ok
      true -> {:error, :invalid_choice}
    end
  end

  defp reach_shape(:all_my_machines, _choice, source, destination) do
    if Refusals.same_owner?(source, destination), do: :ok, else: {:error, :not_same_owner}
  end

  defp reach_shape(_reach, _choice, _source, _destination), do: {:error, :invalid_choice}

  # An explicit Allow lasts at most a year: the page offers a day, a week, a
  # month or a year.
  defp within_a_year?(%DateTime{} = at) do
    now = DateTime.utc_now()
    DateTime.after?(at, now) and not DateTime.after?(at, DateTime.shift(now, year: 1))
  end

  defp allowable(%NodeGrant{} = source, %NodeGrant{} = destination) do
    if Refusals.allowable_from?(source) and Refusals.allowable?(destination),
      do: :ok,
      else: {:error, :not_allowable}
  end

  # The gateway reaches a person's `api`, never what is theirs alone (`ssh`,
  # `desk`), nor a service of a kind this release has no row for unless it
  # carries a `reach` the gateway is in
  # (`Sixnet.Overlay.Kinds.for_gateway?/1`). Asked of the service the Allow lands
  # on, not of the kind picked: an approved `ssh` already on the port is used
  # as it is, whatever kind the person chose.
  defp not_for_gateway(%NodeGrant{node_id: source_id, organization_id: org_id}, service) do
    with false <- Kinds.for_gateway?(service),
         %NodeService{node_id: ^source_id} <- Grants.gateway_service(org_id) do
      {:error, :not_for_gateway}
    else
      _not_the_gateway -> :ok
    end
  end

  # A service of a kind this release has no row for, carrying no `reach`
  # somebody is in, is reached by nobody, so no Allow opens its port, from
  # whatever machine and with whatever reach.
  # The same refusal as a destination no Allow lands on, and nothing is kept.
  defp reached_by_somebody(%NodeService{} = service) do
    if Refusals.reached_by_nobody?(service), do: {:error, :not_allowable}, else: :ok
  end

  defp allowable_kind(%NodeGrant{} = destination, kind) do
    if kind in Refusals.allowable_kinds(destination), do: :ok, else: {:error, :kind_not_allowed}
  end

  # An approved service is the listener the port already has, used as it is.
  # One still waiting is approved only if it is the kind the person chose:
  # `declare_or_reenter/3` returns a live service of whatever kind it holds,
  # and approving a pending `db` because somebody allowed an `api` would admit
  # a listener nobody asked for. Its own atom rather than
  # `declare_own_service/3`'s `{:port_taken, …}`: the port is not refused
  # here — an approved service of any kind is used — only approving the
  # pending one is.
  defp approve_to_allow(_viewer, _actor, %NodeService{status: :approved} = service, _kind),
    do: {:ok, service}

  defp approve_to_allow(_viewer, _actor, %NodeService{kind: held}, kind) when held != kind,
    do: {:error, :kind_mismatch}

  defp approve_to_allow(%{admin?: true}, actor, %NodeService{} = service, _kind),
    do: Services.approve(actor, service, "approved to allow a refused connection")

  defp approve_to_allow(_viewer, _actor, %NodeService{} = service, _kind), do: {:ok, service}

  defp open_allowed(actor, :this_machine, %{expires_at: at}, %Node{id: source_id}, service) do
    with {:ok, _path} <- ReachGrants.grant_explicit(actor, source_id, service, at) do
      {:ok, opened(service)}
    end
  end

  defp open_allowed(
         actor,
         :all_my_machines,
         _choice,
         _source,
         %NodeService{status: :approved} = service
       ) do
    causation_id = Services.approval_event_id(service)

    with {:ok, _paths} <- OwnerReach.for_service(actor, service, causation_id: causation_id) do
      {:ok, :now}
    end
  end

  defp open_allowed(_actor, :all_my_machines, _choice, _source, %NodeService{}),
    do: {:ok, :on_approval}

  defp opened(%NodeService{status: :approved}), do: :now
  defp opened(%NodeService{}), do: :on_approval

  # Who is asking about refusals: a person, a member, and whether they manage
  # the organization. Read once here so `Refusals` never asks.
  defp viewer(%Actor{} = actor) do
    with {:ok, user} <- person(actor),
         :ok <- reads(actor, acting_in(actor)) do
      {:ok,
       %{
         user: user,
         organization: acting_in(actor),
         admin?: manages(actor, acting_in(actor)) == :ok
       }}
    end
  end

  @doc """
  Opens a path from a node to a service until `expires_at`, if the actor
  manages the organization both are in. `{:ok, :opened | :exists, path}`:
  `:exists` is a live path that already lasts at least as long, left as it is.
  A shorter one is extended and an ended one opened again, so granting after a
  revoke works, which `grant_reach/2` refuses.

  Both ends are asked for under the locks that end them: a node with no active
  address in the organization is `{:error, :node_not_active}`, and a service
  that is withdrawn or another organization's is `{:error, :service_removed}`
  or `{:error, :unknown_service}`.

  A node that is in the organization by a link is `{:error, :node_not_active}`
  too, as the node the path is for or as the node the service is on
  (`Sixnet.Overlay.ReachGrants`): such a device takes no service there and is
  given no path there.
  """
  @spec open_reach(Actor.t(), Network.t(), Node.t(), Ecto.UUID.t(), DateTime.t()) ::
          {:ok, {:opened | :exists, ReachGrant.t()}} | {:error, term()}
  def open_reach(
        actor,
        %Network{} = organization,
        %Node{} = node,
        service_id,
        %DateTime{} = expires_at
      ) do
    open_path(actor, organization, node, service_id, fn service ->
      ReachGrants.grant_explicit(actor, node.id, service, expires_at)
    end)
  end

  @doc """
  Opens a path with no expiry from a node to a service, because a person
  operates the machine the service is on. `relation_id` is the decision that
  says so. The client keeps it, and revokes the path when it ends.

  Everything else is `open_reach/5`'s, and so is the answer: any live path with
  no expiry is `:exists` and is left with the basis it has, which may name
  another relation. One that would have expired becomes this one. See
  `Sixnet.Overlay.ReachGrants.grant_machine_operator/4`.
  """
  @spec open_operator_reach(Actor.t(), Network.t(), Node.t(), Ecto.UUID.t(), Ecto.UUID.t()) ::
          {:ok, {:opened | :exists, ReachGrant.t()}} | {:error, term()}
  def open_operator_reach(
        actor,
        %Network{} = organization,
        %Node{} = node,
        service_id,
        relation_id
      ) do
    open_path(actor, organization, node, service_id, fn service ->
      ReachGrants.grant_machine_operator(actor, node.id, service, relation_id: relation_id)
    end)
  end

  defp open_path(actor, %Network{id: org_id} = organization, node, service_id, grant) do
    with :ok <- manages(actor, organization) do
      AfterCommit.transact(fn ->
        with :ok <- Grants.lock_org(NodeGrantEvent, org_id),
             :ok <- Grants.lock_org(NodeServiceEvent, org_id),
             :ok <- holds_address(node, org_id),
             {:ok, service} <- standing_service(service_id, org_id),
             {:ok, path} <- grant.(service) do
          case path do
            :exists ->
              {:ok,
               {:exists,
                Repo.get_by!(ReachGrant, grantee_node_id: node.id, service_id: service.id)}}

            %ReachGrant{} = opened ->
              {:ok, {:opened, opened}}
          end
        end
      end)
    end
  end

  defp standing_service(service_id, org_id) do
    case Services.fetch(service_id) do
      {:ok, %NodeService{organization_id: ^org_id, status: :removed}} ->
        {:error, :service_removed}

      {:ok, %NodeService{organization_id: ^org_id} = service} ->
        {:ok, service}

      _another_or_none ->
        {:error, :unknown_service}
    end
  end

  @doc """
  Withdraws a path, if the actor manages the organization it runs in. See
  `Sixnet.Overlay.ReachGrants.revoke/3`.
  """
  @spec revoke_reach(Actor.t(), ReachGrant.t(), String.t()) ::
          {:ok, ReachGrant.t()} | {:error, term()}
  def revoke_reach(actor, %ReachGrant{} = reach_grant, reason) do
    with :ok <- manages(actor, reach_grant), do: ReachGrants.revoke(actor, reach_grant, reason)
  end

  @doc """
  Ends a path that reached its expiry, if the actor manages the organization it
  runs in. See `Sixnet.Overlay.ReachGrants.expire/3`.

  A lapse is still somebody's decision when it comes through this door — S5's
  sweeper is a consequence and appends through `Sixnet.Overlay.ReachGrants`
  directly, like every other cascade in this context.
  """
  @spec expire_reach(Actor.t(), ReachGrant.t(), String.t()) ::
          {:ok, ReachGrant.t()} | {:error, term()}
  def expire_reach(actor, %ReachGrant{} = reach_grant, reason) do
    with :ok <- manages(actor, reach_grant), do: ReachGrants.expire(actor, reach_grant, reason)
  end

  @doc """
  Every live path in one organization as of now, if the actor is a member of
  it. See `Sixnet.Overlay.ReachGrants.active_for_org/2`, which takes the
  clock as a second argument where a caller needs to name it.
  """
  @spec active_reach_grants(Actor.t(), Network.t()) ::
          {:ok, [ReachGrant.t()]} | {:error, term()}
  def active_reach_grants(actor, %Network{id: org_id} = organization) do
    with :ok <- reads(actor, organization), do: {:ok, ReachGrants.active_for_org(org_id)}
  end

  @doc """
  Records a heartbeat from a node. See `Sixnet.Overlay.Presence.record/2`.
  """
  defdelegate record_presence(node, attrs), to: Presence, as: :record

  @doc """
  Records the refused connections a node reports. Authenticated as the node,
  like `record_presence/2`; see `Sixnet.Overlay.Refusals.record/2` for what
  a node may say.
  """
  defdelegate record_refusals(node, batch), to: Refusals, as: :record

  @doc """
  Files the per-peer bytes a node reports. Authenticated as the node, like
  `record_presence/2`; see `Sixnet.Overlay.Traffic.record/2` for which rows
  a node may file and what the answer means.
  """
  defdelegate record_traffic(node, batch), to: Traffic, as: :record

  @doc """
  Registers the caller — a Network page's channel — as watching the scope's
  organization's traffic, subscribes it to the link rates,
  `{:traffic_rates, %{at:, edges:}}`, and answers the organization's traffic
  process and the fifteen-minute ring. The page's own door: a person who may
  read the organization's network (`viewer/1`). While anyone watches, the
  organization's nodes are told to send every 2 s and its link rates go out
  once a second.

  The caller monitors the process and, on its DOWN, calls this again: the
  process is not restarted when it crashes (`Sixnet.Overlay.Traffic.watch/2`).
  Watching again leaves the caller subscribed once.
  """
  @spec watch_traffic(Actor.t()) :: {:ok, pid(), map()} | {:error, term()}
  def watch_traffic(%Actor{} = actor) do
    with {:ok, _viewer} <- viewer(actor),
         {:ok, live, ring} <- Traffic.watch(actor.network_id, self()),
         :ok <- Traffic.subscribe(actor.network_id) do
      {:ok, live, ring}
    end
  end

  @doc """
  One machine's or one link's traffic in the scope's organization, for a
  reader who may read its network (`:overlay_read`). See
  `Sixnet.Overlay.Traffic.summary/3` for `args` and the answer.
  """
  @spec traffic_summary(Actor.t(), map()) :: {:ok, map()} | {:error, term()}
  def traffic_summary(%Actor{} = actor, args) do
    with :ok <- reads(actor, acting_in(actor)),
         do: Traffic.summary(acting_in(actor), args)
  end

  @doc """
  The active case node for a runtime that has reported presence, or
  `{:error, :not_yet}`. See `Sixnet.Overlay.Presence.node_with_presence/1`.

  The live-fire drills poll this after launching the connector, to wait for
  the mothership's own evidence the sandbox joined the overlay.
  """
  defdelegate node_with_presence(run), to: Presence

  @doc """
  The sprite name of a case node's runtime, or `nil` for a node with no
  `case_runtime_id` or whose run has no `sprite_name`. See
  `Sixnet.Overlay.Nodes.sprite_name_for_node/1`.

  The gateway lease path calls this to decide whether to wake a paused sprite
  before dialling it — a case node's sandbox pauses on idle and does not wake on
  overlay traffic (spike finding, §16).
  """
  defdelegate sprite_name_for_node(node), to: Nodes

  @doc """
  Ends a case runtime's overlay life — node, runtime tokens and reach grants,
  together, inside master §4's two-second SLA. See
  `Sixnet.Overlay.Revocation.revoke_runtime/1`.

  Ungated in the `Sixnet.Access` sense: the caller is the platform ending a
  runtime it commissioned, not a person holding a tenant role, and it runs
  under the platform's own `:overlay_egress` system principal.
  """
  defdelegate revoke_runtime(run), to: Revocation

  defdelegate request_runtime_revocation(run),
    to: Sixnet.Overlay.RuntimeRevocation,
    as: :request

  @doc """
  Declares the listeners a node advertised in its heartbeat, idempotently.

  See `Sixnet.Overlay.Services.declare_advertised/2`. Ungated in the
  `Sixnet.Access` sense, and for the same reason as `record_presence/2`: the
  caller is the node the overlay ingress resolved from its credential, not a
  person holding a role. What authorizes each declaration is the node's owner —
  design §10, checked in the writer — and a `%Actor{}` here would answer
  nothing. This is the presence surface's second act: it records what the node
  said about itself, then turns the listeners it named into
  `node_service_events.declared`.
  """
  @spec declare_advertised_services(Node.t(), [map()]) ::
          {:ok, [NodeService.t()]} | {:error, term()}
  defdelegate declare_advertised_services(node, advertised), to: Services, as: :declare_advertised

  @doc """
  Decides one CONNECT for the `egress` relay, records it, and answers.

  See `Sixnet.Overlay.Egress.admit/2`. Ungated in the `Sixnet.Access`
  sense, and deliberately so — like `admit_peer/1` and `record_presence/2`, the
  caller is the relay node the overlay ingress resolved from the signed peer
  address, not a person holding a role. What authorizes the CONNECT is the live
  resolution chain the admission walks — source address → grant → runtime → the
  org's selection and allowlist — and a `%Actor{}` here would answer nothing.
  """
  @spec admit_egress(Node.t(), Egress.request()) :: {:ok, Egress.decision()}
  defdelegate admit_egress(relay, request), to: Egress, as: :admit

  @doc """
  Records the byte counts for a CONNECT the relay had earlier admitted.

  See `Sixnet.Overlay.Egress.close/2`. Ungated like `admit_egress/2`: the
  caller is the relay node the overlay ingress resolved from the signed peer
  address, and `close/2` refuses any `fact_id` that is not an admit row that
  relay itself wrote.
  """
  @spec close_egress(Node.t(), map()) ::
          {:ok, Sixnet.Overlay.EgressFact.t()} | {:error, :not_found | :already_closed}
  defdelegate close_egress(relay, report), to: Egress, as: :close

  @doc """
  Points an organization's egress at one approved relay, or at none, if the
  actor manages that organization. See
  `Sixnet.Overlay.EgressSelection.select_service/3`.
  """
  @spec select_egress_service(Actor.t(), Network.t(), Ecto.UUID.t() | nil) ::
          {:ok, OrgEgress.t()} | {:error, term()}
  def select_egress_service(actor, %Network{} = organization, service_id) do
    with :ok <- manages(actor, organization) do
      EgressSelection.select_service(actor, organization, service_id)
    end
  end

  @doc """
  Whether the relay the organization's egress already leaves through may be
  named again, if the actor may read that organization: `:ok`, or `{:error,
  :service_not_selectable}`. It writes nothing. See
  `Sixnet.Overlay.EgressSelection.reselectable/2`.
  """
  @spec egress_service_reselectable(Actor.t(), Network.t(), Ecto.UUID.t() | nil) ::
          :ok | {:error, term()}
  def egress_service_reselectable(actor, %Network{id: org_id} = organization, service_id) do
    with :ok <- reads(actor, organization), do: EgressSelection.reselectable(service_id, org_id)
  end

  @doc """
  Replaces the hosts an organization's egress traffic may reach, if the actor
  manages that organization. See
  `Sixnet.Overlay.EgressSelection.set_allowlist/3`.
  """
  @spec set_egress_allowlist(Actor.t(), Network.t(), [String.t()]) ::
          {:ok, OrgEgress.t()} | {:error, term()}
  def set_egress_allowlist(actor, %Network{} = organization, hosts) do
    with :ok <- manages(actor, organization) do
      EgressSelection.set_allowlist(actor, organization, hosts)
    end
  end

  @doc """
  One organization's egress policy, if the actor is a member of it — or the
  defaults an organization that has decided nothing gets: no selection and an
  empty allowlist. See `Sixnet.Overlay.EgressSelection.get/1` — **no row is
  deny-all**, not "not configured".
  """
  @spec egress_for(Actor.t(), Network.t()) :: {:ok, OrgEgress.t()} | {:error, term()}
  def egress_for(actor, %Network{id: org_id} = organization) do
    with :ok <- reads(actor, organization), do: {:ok, EgressSelection.get(org_id)}
  end

  @doc "One organization's JSON access control policy."
  @spec policy_for(Actor.t(), Network.t()) :: {:ok, NetworkPolicy.t()} | {:error, term()}
  def policy_for(actor, %Network{id: org_id} = organization) do
    with :ok <- reads(actor, organization), do: {:ok, Policies.get(org_id)}
  end

  @doc "Validates a HuJSON access control policy and runs its inline tests without saving."
  @spec validate_policy(Actor.t(), Network.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def validate_policy(actor, %Network{} = organization, raw_policy) do
    with :ok <- reads(actor, organization), do: Policies.validate(organization, raw_policy)
  end

  @doc "Replaces an organization's JSON access control policy."
  @spec set_policy(Actor.t(), Network.t(), String.t(), keyword()) ::
          {:ok, NetworkPolicy.t(), map()} | {:error, term()}
  def set_policy(actor, %Network{} = organization, raw_policy, opts \\ []) do
    with :ok <- manages(actor, organization) do
      Policies.set(actor, organization, raw_policy, opts)
    end
  end

  @doc "Clears an organization's JSON access control policy."
  @spec clear_policy(Actor.t(), Network.t(), keyword()) ::
          {:ok, NetworkPolicy.t()} | {:error, term()}
  def clear_policy(actor, %Network{} = organization, opts \\ []) do
    with :ok <- manages(actor, organization) do
      Policies.clear(actor, organization, opts)
    end
  end

  @doc "Sets org-scoped tags (`tag:*`) on a node's active grant in `organization`."
  @spec set_node_tags(Actor.t(), Network.t(), Ecto.UUID.t(), [String.t()]) ::
          {:ok, NodeGrant.t()} | {:error, term()}
  def set_node_tags(actor, %Network{id: org_id} = organization, node_id, tags) do
    with :ok <- manages(actor, organization) do
      Grants.set_tags(actor, node_id, org_id, tags)
    end
  end

  @doc "Lists open outgoing and incoming cross-organization links."
  @spec list_org_links(Actor.t(), Network.t()) :: {:ok, map()} | {:error, term()}
  def list_org_links(actor, %Network{id: org_id} = organization) do
    with :ok <- reads(actor, organization), do: {:ok, OrgLinks.list(org_id)}
  end

  @doc "Offers a bilateral cross-organization link to `consumer_slug`."
  @spec offer_org_link(Actor.t(), Network.t(), String.t()) ::
          {:ok, OrgLink.t(), String.t()} | {:error, term()}
  def offer_org_link(actor, %Network{} = provider_org, consumer_slug) do
    with :ok <- manages(actor, provider_org) do
      OrgLinks.offer(actor, provider_org, consumer_slug)
    end
  end

  @doc "Accepts a pending cross-organization link offer using its one-time token."
  @spec accept_org_link(Actor.t(), Network.t(), String.t()) ::
          {:ok, OrgLink.t()} | {:error, term()}
  def accept_org_link(actor, %Network{} = consumer_org, token) do
    with :ok <- manages(actor, consumer_org) do
      OrgLinks.accept(actor, consumer_org, token)
    end
  end

  @doc "Revokes an open cross-organization link from either side."
  @spec revoke_org_link(Actor.t(), Network.t(), Ecto.UUID.t()) ::
          {:ok, OrgLink.t()} | {:error, term()}
  def revoke_org_link(actor, %Network{} = organization, link_id) do
    with :ok <- manages(actor, organization) do
      OrgLinks.revoke(actor, organization, link_id)
    end
  end

  @doc """
  One organization's egress as the page draws it, if the actor may read that
  organization — its nodes, the platform gateway, every egress relay as an exit,
  and the allowlist beyond the lit one.

  One read for the whole picture, so nothing on it can disagree with the rest of
  it: see `Sixnet.Overlay.EgressPicture` for what each part is built from and
  what is deliberately left out.
  """
  @spec egress_picture(Actor.t(), Network.t()) ::
          {:ok, EgressPicture.t()} | {:error, term()}
  def egress_picture(actor, %Network{} = organization) do
    with :ok <- reads(actor, organization), do: {:ok, EgressPicture.build(organization)}
  end

  @doc """
  Every node service an organization holds, newest first — if the actor may
  read that organization. See `Sixnet.Overlay.Services.list/1`.
  """
  @spec services_for(Actor.t(), Network.t()) :: {:ok, [NodeService.t()]} | {:error, term()}
  def services_for(actor, %Network{id: org_id} = organization) do
    with :ok <- reads(actor, organization), do: {:ok, Services.list(org_id)}
  end

  @doc """
  What a person deciding on an organization's waiting runner doors needs to
  know, by service id — if the actor may read that organization. See
  `Sixnet.Overlay.Services.waiting_runner_doors/1`.
  """
  @spec waiting_runner_doors(Actor.t(), Network.t()) ::
          {:ok, %{Ecto.UUID.t() => Services.waiting_door()}} | {:error, term()}
  def waiting_runner_doors(actor, %Network{id: org_id} = organization) do
    with :ok <- reads(actor, organization), do: {:ok, Services.waiting_runner_doors(org_id)}
  end

  @doc """
  How many of an organization's services await approval — if the actor may
  read that organization. See `Sixnet.Overlay.Services.count_declared/1`.
  """
  @spec services_awaiting_approval(Actor.t(), Network.t()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def services_awaiting_approval(actor, %Network{id: org_id} = organization) do
    with :ok <- reads(actor, organization), do: {:ok, Services.count_declared(org_id)}
  end

  @doc """
  The door of the computer runner on `node_id`: its one approved `vmrunner`
  service (T-642 C-4). `{:error, :no_runner_door}` when none is approved there,
  or more than one, which names no one door.
  """
  @spec runner_door(Ecto.UUID.t()) :: {:ok, NodeService.t()} | {:error, :no_runner_door}
  def runner_door(node_id) do
    NodeService
    |> Ecto.Query.where(^FirstClient.where_runner())
    |> Repo.all_by(node_id: node_id, status: :approved)
    |> case do
      [door] -> {:ok, door}
      _none_or_many -> {:error, :no_runner_door}
    end
  end

  @doc """
  The service an id names, or `{:error, :unknown_service}`.
  See `Sixnet.Overlay.Services.fetch/1`.

  Scopeless on purpose, and the same read `grant_reach/2` already makes for
  itself: a service's tenant is read off the row, so the row has to be held
  before anything can ask whether this actor may decide about it.
  `approve_service/3` and `remove_service/3` are where that question is asked
  — this hands a console the row to pass them, and answers a service from
  another organization exactly as it answers one that does not exist.
  """
  @spec fetch_service(Ecto.UUID.t()) :: {:ok, NodeService.t()} | {:error, :unknown_service}
  defdelegate fetch_service(service_id), to: Services, as: :fetch

  @doc """
  The World the head serves for a head node id (master §2.3). See
  `Sixnet.Overlay.Renders.world_for_head/1`.

  Scopeless for the same reason as `head_register/1` below: the caller is the
  head, and a head node id is not a tenant claim anybody could make from
  outside — it is the head's own bookkeeping, minted by the head and recorded
  here by the registration callback.
  """
  defdelegate head_world(head_node_id), to: Renders, as: :world_for_head

  @doc """
  The head's synchronous registration callback (master §2.3). See
  `Sixnet.Overlay.EnrollmentFlow.register/1`.

  It takes no scope, and it is the one door here that does not: the caller is
  the head, authenticated by `HEAD_SHARED_SECRET` at the controller, and it has
  no membership anywhere. What authorizes it is the pre-auth key id it presents
  and the state machine behind this call — an unknown key is refused, and a key
  presented with a binding that does not match the one recorded declares the
  enrollment compromised.
  """
  defdelegate head_register(callback), to: EnrollmentFlow, as: :register

  @doc """
  The head's synchronous key-rotation callback (master §2.3). See
  `Sixnet.Overlay.EnrollmentFlow.rotate/1`.

  Scopeless for the same reason as `head_register/1`, and on the head's
  critical path: it does not commit a new key until this has returned.
  """
  defdelegate head_rotate(callback), to: EnrollmentFlow, as: :rotate

  @doc """
  The node's own side of the join: a nonce traded for its two secrets
  (master §2.2). See `Sixnet.Overlay.EnrollmentFlow.exchange/2`.

  Scopeless like the two head callbacks above, and authorized the same way —
  by what the caller can prove rather than by who it says it is. Here that is
  two things at once: the nonce, which only the sandbox's own environment
  carried, and `node`, which is not in the request at all but the node the
  overlay ingress resolved from the address the gateway attributed.
  """
  defdelegate node_exchange(node, request), to: EnrollmentFlow, as: :exchange

  @doc """
  Says what an enrolment is for, to a device that brings it: every network
  presenting it would put the device in. See
  `Sixnet.Overlay.EnrollmentFlow.describe/2`.

  Authorized as `attach_node/2` is. It changes nothing.
  """
  defdelegate describe_enrollment(node, request), to: EnrollmentFlow, as: :describe

  @doc """
  Gives a device already on the network to the tenant whose enrolment it
  brings. See `Sixnet.Overlay.EnrollmentFlow.attach/2`.

  Authorized as `node_exchange/2` is, and by the node's credential besides: the
  nonce is the tenant's agreement and the credential is the device's.
  """
  defdelegate attach_node(node, request), to: EnrollmentFlow, as: :attach

  @doc """
  Resolves the overlay address a request came from to the live node it names.

  The first thing the overlay listener does, and the thing every later question
  on that request is asked about. See `Sixnet.Overlay.Ingress.admit/1` for
  the refusals and `Sixnet.Overlay.Ingress.PeerVerifier` for the seam S4
  replaces.
  """
  defdelegate admit_peer(claim), to: Ingress, as: :admit

  @doc """
  As `admit_peer/1`, with `:verifier` naming the peer verifier to ask.
  """
  defdelegate admit_peer(claim, opts), to: Ingress, as: :admit

  @doc """
  The live node, grant and organization an overlay address names, with no
  header to believe. See `Sixnet.Overlay.Ingress.resolve/1`.
  """
  defdelegate resolve_address(address), to: Ingress, as: :resolve

  @doc """
  The node that `/node/rpc`'s `Authorization: Node <node_id> <credential>` names,
  if the credential is its own.

  The node names itself; the credential confirms it (master §2.8: a credential
  is a confirmation of an identity, never a lookup key). A revoked node, an
  unknown id, a non-uuid, a credential that is some other node's: all one word.

  A proven node whose organization is closed is `{:error,
  :organization_closed}`, as every other door answers. A node has no
  organization of its own, so which closure refuses it follows what the
  channel serves:

    * a machine's node serves that machine, which belongs to one
      organization, so that organization being closed refuses it, as the
      machine key and AgentSocket are refused;
    * any other node (a person's, a sandbox's, or one whose machine is gone)
      serves only its own presence and updates across every organization it
      holds a live grant of its own in, so it is refused only when every one
      of them is closed. Closing one of a person's organizations must not cut
      their laptop off from the others. A node with no live grant is not
      refused. A place it holds by a link (`NodeGrant.link_id`) is not its
      own: it neither admits the node nor has it refused.

  Nothing is revoked: clearing `closed_at` admits the same node and
  credential again.
  """
  @spec node_for_control(String.t(), String.t()) ::
          {:ok, Node.t()} | {:error, :unauthorized | :organization_closed}
  def node_for_control(node_id, credential) when is_binary(node_id) and is_binary(credential) do
    with {:ok, uuid} <- Ecto.UUID.cast(node_id),
         %Node{status: :active} = node <- Repo.get(Node, uuid),
         true <- Credentials.verify(credential, node.node_credential_hash) do
      if Nodes.control_closed?(node), do: {:error, :organization_closed}, else: {:ok, node}
    else
      _refused -> {:error, :unauthorized}
    end
  end

  def node_for_control(_node_id, _credential), do: {:error, :unauthorized}

  @doc """
  Whether a presented bearer is the credential the resolved node holds.

  See `Sixnet.Overlay.Ingress.admit_credential/2`. The node is the one the
  ADDRESS resolved to: master §2.8 needs both halves to agree, and only one of
  them can be presented.
  """
  defdelegate admit_node_credential(node, presented), to: Ingress, as: :admit_credential

  @doc """
  Whether a presented bearer is the credential the node was issued, a revoked
  node's included: its hash stays on the row. It admits nobody
  (`Sixnet.Overlay.Credentials.confirms?/2`).
  """
  @spec confirms_node_credential?(Node.t(), term()) :: boolean()
  def confirms_node_credential?(%Node{node_credential_hash: hash}, presented),
    do: Credentials.confirms?(presented, hash)

  @doc """
  The node's config document, unless `since` already names it. See
  `Sixnet.Overlay.Config.read/2`.
  """
  defdelegate node_config(node, since), to: Config, as: :read

  @doc """
  `node_config/2`, waiting up to `timeout_ms` for an answer that is not the one
  the node already has. See `Sixnet.Overlay.Config.await/4`.

  What the node-facing `GET /overlay/self/config` calls: the node holds the
  request open and this is the end of it that decides when to answer.
  `trust` is the poll's `trust` as it arrived: the roots the node says it
  verifies the gateway against, or `nil` when it said nothing. `trust_from`
  is its `trust_from`: the revision of the document it says those roots are
  from (`Sixnet.Overlay.TrustReport`).
  """
  defdelegate await_node_config(node, since, timeout_ms, trust \\ nil, trust_from \\ nil),
    to: Config,
    as: :await

  @doc """
  Mints an enrollment for a case runtime and issues its pre-auth key, in one
  call. See `Sixnet.Overlay.EnrollmentFlow.create_for_runtime/2`.

  This is the door the Builder uses. `mint_enrollment/2` and
  `issue_enrollment/4` below are the ledger's own verbs and are for a caller
  that owns the head call itself.
  """
  defdelegate create_enrollment_for_runtime(actor, agent_run),
    to: EnrollmentFlow,
    as: :create_for_runtime

  @doc """
  Mints an enrollment for a machine and issues its pre-auth key, in one call.

  The gateway's own door: it is a platform-owned machine node, and this is how
  it earns the trio the `connector gateway` accessory is booted with —
  `OVERLAY_PREAUTH_KEY`, `OVERLAY_ENROLLMENT_ID` and `OVERLAY_NONCE`. Both
  secrets are returned once and stored only as a hash; nothing logs either.
  See `Sixnet.Overlay.EnrollmentFlow.create_for_machine/2`.

  Gated, unlike `create_enrollment_for_runtime/2`. That one's caller is the
  Builder starting a sandbox for a case somebody already opened, so its
  tenancy check is the whole of its authorization. This one's caller is a
  person at a console deciding to put a machine on the network, which is the
  same shape of decision as `grant_address/3` — so it is `:overlay_manage`,
  checked against the **machine's** organization, read off the machine rather
  than off the scope. For the gateway that organization is the platform's, so
  only a platform admin can mint the gateway's enrollment; for a customer's
  own server it is theirs.
  """
  @spec create_enrollment_for_machine(Actor.t(), Subject.t(), keyword()) ::
          {:ok, EnrollmentFlow.minted()} | {:error, term()}
  def create_enrollment_for_machine(actor, %Subject{kind: "machine"} = machine, opts \\ []) do
    with :ok <- manages(actor, machine),
         do: EnrollmentFlow.create_for_machine(actor, machine, opts)
  end

  @doc """
  The same mint for a machine whose provisioning a person has **already**
  authorized. See `Sixnet.Overlay.EnrollmentFlow.create_for_machine/2`.

  The device flow's door, and ungated for the same reason
  `create_enrollment_for_runtime/2` is: the decision was made earlier, by
  somebody else, and this is the step that carries it out.
  `SixnetWeb.DeviceController.complete/2` took the approver through
  `:overlay_manage` on the chosen organization before the machine existed, and
  the poll that lands here is `SixnetWeb.MCPAuthController` redeeming that
  approval as `Principal.system(source: :overlay_head)` — an unattended
  principal that holds no tenant role and would fail `create_enrollment_for_machine/3`'s
  check by construction, having no person behind it to hold one.

  Tenancy is still checked, inside: `Sixnet.Overlay.NodeSubject` refuses a
  machine that is not the actor's organization's before anything is appended.
  """
  @spec create_enrollment_for_approved_machine(Actor.t(), Subject.t()) ::
          {:ok, EnrollmentFlow.minted()} | {:error, term()}
  defdelegate create_enrollment_for_approved_machine(actor, machine),
    to: EnrollmentFlow,
    as: :create_for_machine

  @doc """
  The mint for a person's own machine, from a login the person already made.

  The device flow's second door, ungated for the reason
  `create_enrollment_for_approved_machine/2` is: the person approved their
  own device in the browser. Three callers carry it out as
  `Principal.system(source: :overlay_head)`, every one behind the device
  flow: the token poll that redeems that approval; `POST /oauth/enrollment`,
  where a device-flow login already made asks again at the moment it joins;
  and the phone claim's poll (`SixnetWeb.PhoneClaimController`), whose
  claim only Desk's own device-flow login may mint and allow
  (`SixnetWeb.DeskChannel`, `desk_login_required`). A new caller holds the
  same gate, `Sixnet.MCP.DeviceAuth.issued_session?/2`: a third-party MCP
  client authorized through the browser code flow enrolls nothing. Tenancy is
  still checked inside: the person must hold a live membership in the actor's
  organization.
  """
  @spec create_enrollment_for_user(Actor.t(), Subject.t(), String.t()) ::
          {:ok, EnrollmentFlow.minted()} | {:error, term()}
  defdelegate create_enrollment_for_user(actor, user, machine_label),
    to: EnrollmentFlow,
    as: :create_for_user

  @doc """
  `create_enrollment_for_user/3` with `claim_expires_in: seconds`, for a claim
  that lapses: `Sixnet.Overlay.EnrollmentFlow.create_for_user/4`.
  """
  @spec create_enrollment_for_user(Actor.t(), Subject.t(), String.t(), keyword()) ::
          {:ok, EnrollmentFlow.minted()} | {:error, term()}
  defdelegate create_enrollment_for_user(actor, user, machine_label, opts),
    to: EnrollmentFlow,
    as: :create_for_user

  @doc "Sets when a tenant's claim on a person's device lapses: `Sixnet.Overlay.Nodes.set_claim_expiry/5`."
  @spec set_claim_expiry(Actor.t(), Node.t(), Ecto.UUID.t() | nil, DateTime.t() | nil, keyword()) ::
          {:ok, Sixnet.Overlay.NodeClaim.t()} | {:error, term()}
  defdelegate set_claim_expiry(actor, node, tenant_id, expires_at, opts), to: Nodes

  @type enrolment_subject :: %{
          machine_id: Ecto.UUID.t() | nil,
          name: String.t() | nil
        }

  @doc """
  Enrols a machine into the actor's organization and hands back its join
  material — the whole unattended ceremony, in one call.

  The device flow's confirm page and its token poll, without the person: a
  build host, a CI runner or a re-enrolled server is provisioned by automation,
  and nothing there can print a device code and wait for somebody to approve
  it. `Sixnet.MCP.Tools.NetMachineEnroll` and
  `Sixnet.Admin.Actions.Net.MachineEnroll` are the two surfaces; both only
  translate arguments and render, because the sequence below is the decision
  and a decision spelled twice is a decision that drifts.

  `subject` names exactly one machine: `%{machine_id: id, name: nil}` for one
  that already exists, `%{machine_id: nil, name: name}` to create one with that
  nickname (folded onto a slug). Both or neither is `:machine_or_name_required`.

  Options are `:replace` (default `false`) and `:reason` (audit text).

  In order, and the order is the point:

    1. `:overlay_manage` in the actor's own organization — the same role the
       confirm page takes the decision on. It is checked FIRST because step 3
       may create a machine, and a caller who may not enrol one may not leave a
       machine row behind either. Then that the organization is open, or
       `{:error, :organization_closed}`, for the same reason. The mint asks
       that again, under a lock a close takes too.
    2. A placed gateway, or `{:error, :no_gateway}`. The precondition of the
       mint rather than a garnish on the answer: a node with no gateway to
       exchange with cannot finish joining, so minting first would burn a
       single-use key for nothing.
    3. The machine — the caller's own, or a new one in their organization. One
       made for a loop's computer is not found, and its node stays as it was.
    4. Its live nodes. Without `replace: true`, a machine still holding one is
       `{:error, {:machine_has_live_node, %{node_ids: ids}}}`: two live nodes
       for one machine is a mistake, not a feature. With it, each must be one
       this organization may revoke, and `replaces` names them.
    5. The mint, through `create_enrollment_for_machine/3` — gated again, on
       the machine's own organization.

  Nothing is revoked here, so `replaced` is always `[]`. The nodes go when the
  new one has joined (`Sixnet.Overlay.ReplacementWorker`), with any other that
  the machine has by then: an enrollment nobody uses leaves the machine as it
  was. So this is no way to cut a machine off. That is `revoke_node/4`.

  A refusal leaves no enrollment open, and the call can be made again.
  """
  @spec enroll_machine(Actor.t(), enrolment_subject(), keyword()) ::
          {:ok,
           %{
             machine: Subject.t(),
             enrollment: map(),
             replaced: [],
             replaces: [Ecto.UUID.t()]
           }}
          | {:error, term()}
  def enroll_machine(%Actor{} = actor, subject, opts \\ []) do
    replace? = Keyword.get(opts, :replace, false)
    reason = Keyword.get(opts, :reason, "replaced by an unattended enrolment")
    organization = acting_in(actor)

    with :ok <- manages(actor, organization),
         :ok <- open(organization),
         {:ok, gateway} <- gateway_endpoint(organization.id),
         {:ok, machine} <- enrolment_machine(actor, subject),
         {:ok, replaces} <- replaceable(machine, organization, replace?),
         {:ok, minted} <-
           create_enrollment_for_machine(actor, machine, replace: replace?, reason: reason) do
      material = join_material(minted, gateway)
      {:ok, %{machine: machine, enrollment: material, replaced: [], replaces: replaces}}
    end
  end

  @doc """
  The join material for a shared Desk machine's own 6net node, on the
  authority of the share an organization accepted
  (`Sixnet.Desk.Shares.redeem/1`), not of any person's scope.

  `actor` is the organization's scope with the share's principal
  (`Sixnet.Identity.Principal.for_desk_share/2`), which holds no tenant
  role, so `enroll_machine/3`'s `:overlay_manage` is not asked: its caller
  has rechecked, under the share's lock, that the share is accepted or
  installed, its latest accepter still an owner or admin, its sharer still a
  member holding `machine#admin`, and the machine live. Tenancy is still
  checked inside, as for every mint: a machine deleted since (an unshare that
  committed meanwhile) is `:subject_not_in_organization`, and an enrollment
  minted before that unshare is ended by it.

  Unlike `enroll_machine/3` with `replace: true`, it revokes at the mint: an
  open organization or `{:error, :organization_closed}`, a gateway or
  `{:error, :no_gateway}`, then the mint, and only once it has succeeded are
  the nodes that were active before it revoked. A second run of the installer
  re-enrolls the same machine and replaces the node the first run joined; a
  mint that fails leaves that node, and the working install, on the network. A
  replacement that fails ends the new enrollment.
  """
  @spec enroll_for_share(Actor.t(), Subject.t()) ::
          {:ok, %{enrollment: map(), replaced: [Ecto.UUID.t()]}} | {:error, term()}
  def enroll_for_share(
        %Actor{kind: "desk_share", network_id: network_id} = actor,
        %Subject{kind: "machine"} = machine
      )
      when is_binary(network_id) do
    %Network{} = organization = acting_in(actor)

    # The nodes to replace are read before the mint and revoked only after it
    # succeeds, so a mint that fails leaves a working install on the network.
    earlier = Nodes.active_for_machine(machine.id)

    with :ok <- open(organization),
         {:ok, gateway} <- gateway_endpoint(organization.id),
         {:ok, minted} <- EnrollmentFlow.create_for_machine(actor, machine),
         {:ok, replaced} <-
           replace_or_abandon(actor, minted, "its replacement failed", fn ->
             replace_share_nodes(actor, earlier, organization)
           end) do
      {:ok, %{enrollment: join_material(minted, gateway), replaced: replaced}}
    end
  end

  @typedoc "What a loop computer's join trade does about its 6net half."
  @type computer_enrollment ::
          {:kept, Ecto.UUID.t()} | {:mint, EnrollmentFlow.begun(), [Node.t()]}

  @doc """
  Enrols a computer's machine, for a client whose computer asks to join: both
  halves below, around their own transaction.

  `:node_key` in `opts` is the key the guest says it holds. If that is the key
  of the machine's one live node, joined by this computer's own enrollment, the
  answer is `{:ok, {:kept, node_id}}` and nothing is written. Otherwise it is
  `{:ok, {:minted, join_material}}`, and the machine's live nodes are revoked,
  with `:reason`, before the head is asked for the key.

  That neither subject has been removed is read under a lock a removal waits
  for, and that the network is open under the organization's enrollment lock,
  which a close takes too (`begin_computer_enrollment/4`). So an enrollment is
  never begun for a computer whose removal has committed, or in a network whose
  close has: `{:error, :not_found}` and `{:error, :organization_closed}`.

  If the second half fails, as it does when the network closes before the key
  is issued, the new enrollment is ended and the call may be made again. Nodes
  it had already revoked stay revoked.
  """
  @spec enroll_computer(Actor.t(), Network.t(), Subject.t(), Subject.t(), keyword()) ::
          {:ok, {:kept, Ecto.UUID.t()} | {:minted, map()}} | {:error, term()}
  def enroll_computer(
        %Actor{} = actor,
        %Network{} = organization,
        %Subject{kind: "computer", id: computer_id},
        %Subject{kind: "machine", computer_id: computer_id} = machine,
        opts \\ []
      ) do
    false = Repo.in_transaction?()

    with :ok <- manages(actor, organization) do
      # Placed before the transaction, which may not take the locks placing one
      # does, and refused inside it: a guest that keeps its node needs none.
      gateway = ensure_gateway(organization)

      begun =
        AfterCommit.transact(fn ->
          with :ok <- Subjects.hold_live([computer_id, machine.id]),
               do: keep_or_begin(actor, machine, opts[:node_key], gateway)
        end)

      with {:ok, {:mint, %{enrollment: _} = minting, _nodes} = begun} <- begun,
           {:ok, material} <-
             replace_or_abandon(actor, minting, "the mint failed", fn ->
               finish_computer_enrollment(
                 actor,
                 organization,
                 begun,
                 Keyword.take(opts, [:reason])
               )
             end) do
        {:ok, {:minted, material}}
      end
    end
  end

  defp keep_or_begin(actor, machine, node_key, gateway) do
    with {:ok, {:mint, _begun, _nodes} = mint} <-
           begin_computer_enrollment(actor, machine, machine.computer_id, node_key),
         {:ok, _endpoint} <- gateway do
      {:ok, mint}
    end
  end

  @doc """
  The 6net half of a loop computer's join trade (T-642 D3, V1), begun inside
  the trade's transaction, under the computer's stream lock, on the trade's
  authority (`Sixnet.Identity.Principal.for_computer_join/2`): no
  person's access is asked.

  A guest that sends the node key of its machine's one active node, whose
  enrollment has `exchanged` and was minted by this computer's trade
  (`computer_id`), keeps that node and gets no 6net half: `{:ok, {:kept,
  node_id}}`.
  Any other guest (no key, another key, a node only `registered`, or one
  enrolled without the computer's mark) gets a fresh enrollment, begun `minting` with every other
  `minting` or `issued` one of the machine ended, and every active node of
  the machine is to be replaced: `{:ok, {:mint, begun, nodes}}`, for
  `finish_computer_enrollment/4` once the trade has committed.

  The machine's admission locks come before its nodes are read, so a node that
  registers meanwhile is either among those replaced or finds its enrollment
  ended.

  The organization's enrollment lock is one of them, and whether the network is
  open is asked under it, as a machine's enrollment asks: a node is not kept in
  a closed network either. No lock is taken on the network's row, so a close has
  its turn among the enrollments and does not wait for them to stop.
  `{:error, :organization_closed}`.
  """
  @spec begin_computer_enrollment(Actor.t(), Subject.t(), Ecto.UUID.t(), String.t() | nil) ::
          {:ok, computer_enrollment()} | {:error, term()}
  def begin_computer_enrollment(
        %Actor{} = actor,
        %Subject{kind: "machine"} = machine,
        computer_id,
        node_key
      ) do
    with :ok <- NodeSubject.lock(actor, %{machine_id: machine.id}),
         :ok <- open_now(actor.network_id) do
      nodes = Nodes.active_for_machine(machine.id)

      if kept?(machine, nodes, node_key) do
        {:ok, {:kept, hd(nodes).id}}
      else
        with {:ok, begun} <- EnrollmentFlow.begin_for_computer(actor, machine, computer_id),
             do: {:ok, {:mint, begun, nodes}}
      end
    end
  end

  defp kept?(%Subject{kind: "machine"} = machine, [%Node{id: node_id}], node_key)
       when is_binary(node_key),
       do: EnrollmentFlow.exchanged_key?(machine, node_id, node_key)

  defp kept?(%Subject{kind: "machine"}, _nodes, _node_key), do: false

  @doc """
  The rest of a computer's 6net half, outside every transaction: the nodes
  it replaces are revoked first, so the guest never holds a key beside a
  live node of its machine, then the head mints the key and the join
  material is answered (`join_material/2`). A gateway is asked for before
  anything is revoked: `{:error, :no_gateway}`, and the `minting`
  enrollment is left to `Sixnet.Overlay.EnrollmentSweeper`. `:reason` in
  `opts` is recorded on the nodes revoked.
  """
  @spec finish_computer_enrollment(Actor.t(), Network.t(), computer_enrollment(), keyword()) ::
          {:ok, map() | nil} | {:error, term()}
  def finish_computer_enrollment(actor, organization, enrollment, opts \\ [])

  def finish_computer_enrollment(%Actor{}, %Network{}, {:kept, _node_id}, _opts), do: {:ok, nil}

  def finish_computer_enrollment(
        %Actor{} = actor,
        %Network{} = organization,
        {:mint, begun, nodes},
        opts
      ) do
    reason = Keyword.get(opts, :reason, "replaced at the computer's join trade")

    with {:ok, gateway} <- gateway_endpoint(organization.id),
         {:ok, _revoked} <- replace_nodes(actor, nodes, organization, reason),
         {:ok, minted} <- EnrollmentFlow.finish_for_computer(actor, begun) do
      {:ok, join_material(minted, gateway)}
    end
  end

  @doc """
  Every active node of a loop computer's machine, revoked, for the computer's
  retirement (T-642 D3, retire step 2), with every `minting` or `issued`
  enrollment the machine holds ended and its key withdrawn, so neither a
  node nor a key outlives the decision.
  """
  @spec revoke_computer_nodes(Actor.t(), Network.t(), Subject.t(), String.t()) ::
          {:ok, [Ecto.UUID.t()]} | {:error, term()}
  def revoke_computer_nodes(
        %Actor{} = actor,
        %Network{} = organization,
        %Subject{kind: "machine"} = machine,
        reason
      ) do
    with :ok <- EnrollmentFlow.end_for_computer(actor, machine) do
      replace_nodes(actor, Nodes.active_for_machine(machine.id), organization, reason)
    end
  end

  @doc """
  Whether a node of the machine's joined, or was heard from, since `at`: link
  evidence for a loop computer's failed boot (T-642 D2's N2). See
  `Sixnet.Overlay.Presence.machine_seen_since?/2`.
  """
  @spec machine_seen_since?(Ecto.UUID.t(), DateTime.t()) :: boolean()
  defdelegate machine_seen_since?(machine_id, at), to: Presence

  @doc """
  When a machine's, runtime's or computer's live nodes joined and were last
  heard from. See `Sixnet.Overlay.Presence.of_subject/1`.
  """
  defdelegate subject_presence(subject), to: Presence, as: :of_subject

  defp replace_nodes(actor, nodes, organization, reason) do
    Enum.reduce_while(nodes, {:ok, []}, fn node, {:ok, revoked} ->
      with :ok <- Nodes.revocable_in(node, organization),
           {:ok, node} <- Nodes.release(actor, node, organization.tenant_id, reason) do
        {:cont, {:ok, revoked ++ [node.id]}}
      else
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp replace_share_nodes(actor, nodes, organization) do
    nodes
    |> Enum.reduce_while({:ok, []}, fn node, {:ok, revoked} ->
      with :ok <- Nodes.revocable_in(node, organization),
           {:ok, node} <-
             Nodes.release(
               actor,
               node,
               organization.tenant_id,
               "replaced by another install of a shared machine"
             ) do
        {:cont, {:ok, revoked ++ [node.id]}}
      else
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  # Read again, for a caller that holds the organization's enrollment lock.
  defp open_now(org_id) do
    with {:cancel, reason} <- Network.check_open(org_id), do: {:error, reason}
  end

  defp open(%Network{} = organization),
    do: if(Network.closed?(organization), do: {:error, :organization_closed}, else: :ok)

  # A blank string is not a name and not an id. The two arguments are optional
  # on the wire, and "" is what a surface's empty field spells, so it is folded
  # to `nil` here rather than being matched as if somebody had meant it.
  defp enrolment_machine(actor, subject) do
    resolve_machine(actor, presence(subject.machine_id), presence(subject.name))
  end

  # One made for a computer is not found here: its node is its computer's.
  defp resolve_machine(%Actor{network_id: network_id}, machine_id, nil)
       when is_binary(machine_id) do
    case Ecto.UUID.cast(machine_id) do
      {:ok, id} -> own_machine(Subjects.get(id), network_id)
      :error -> {:error, :machine_not_found}
    end
  end

  defp resolve_machine(%Actor{network_id: network_id}, nil, name) when is_binary(name) do
    Subjects.put(%{
      id: UUIDv7.generate(),
      kind: "machine",
      label: Sixnet.Slug.slugify(name),
      organization_id: network_id
    })
  end

  defp resolve_machine(_actor, _machine_id, _name), do: {:error, :machine_or_name_required}

  defp own_machine(
         %Subject{kind: "machine", organization_id: id, removed_at: nil, computer_id: nil} =
           machine,
         id
       ),
       do: {:ok, machine}

  defp own_machine(_other, _network_id), do: {:error, :machine_not_found}

  defp presence(value) when is_binary(value) do
    trimmed = String.trim(value)
    if trimmed == "", do: nil, else: trimmed
  end

  defp presence(nil), do: nil

  defp replaceable(%Subject{kind: "machine", id: machine_id}, organization, replace?) do
    case {Nodes.active_for_machine(machine_id), replace?} do
      {[], _replace?} -> {:ok, []}
      {nodes, true} -> revocable(nodes, organization)
      {nodes, false} -> {:error, {:machine_has_live_node, %{node_ids: Enum.map(nodes, & &1.id)}}}
    end
  end

  defp revocable(nodes, organization) do
    Enum.find_value(nodes, {:ok, Enum.map(nodes, & &1.id)}, fn node ->
      with :ok <- Nodes.revocable_in(node, organization), do: nil
    end)
  end

  # Replaces the nodes once their successor's enrollment is minted. If that is
  # refused or raises, nobody is given the new key: its enrollment is ended and
  # the failure is the caller's, as it was.
  defp replace_or_abandon(actor, %{enrollment: enrollment}, refusal, replace) do
    result =
      try do
        replace.()
      catch
        kind, reason ->
          abandon_after_crash(actor, enrollment, refusal)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end

    with {:error, reason} <- result do
      :ok = EnrollmentFlow.abandon(actor, enrollment, refusal)
      {:error, reason}
    end
  end

  # What broke the replacement, such as a lost database, can break this too. It
  # must not hide the first failure; the sweeper ends what is left.
  defp abandon_after_crash(actor, enrollment, refusal) do
    EnrollmentFlow.abandon(actor, enrollment, refusal)
  catch
    kind, reason ->
      Logger.error(
        "overlay enrollment left open by a failed replacement - " <>
          "enrollment_id: #{enrollment.id}, #{Exception.format_banner(kind, reason)}"
      )
  end

  @doc """
  The join material a node is handed once: everything it needs to join and
  cannot discover — the head to dial, the one-time key, and the gateway to
  exchange with.

  **The key names are a wire contract.** They are the JSON field names of
  `state.Enrollment` on the Go side, which is what the connector writes into its
  state directory and reads back; renaming one here is a connector that cannot
  parse what it was given. Address and port are split rather than an
  `addr:port` string because JSON has numbers.

  **The gateway trio is always present**, because every caller checked
  `gateway_endpoint/1` before it minted. That check is a precondition of the
  mint rather than a garnish on the answer: a node with no gateway to exchange
  with cannot finish joining, so minting first would burn a single-use key for
  nothing.

  **`gateway_ca` travels rather than being fetched.** It is the root the node
  PINS, and a node that fetched its own pin over a connection it has not yet
  pinned has pinned nothing — an unpinned non-loopback gateway is one the
  connector refuses to trust. Nothing is leaked by handing it over: it is a
  public certificate by construction (`Sixnet.Overlay.CA`).

  It lives here rather than in a controller because two surfaces hand it over —
  the device flow's token poll and `net_machine_enroll` — and a payload spelled
  twice is a payload that drifts.
  """
  @spec join_material(EnrollmentFlow.minted(), %{address: String.t(), port: pos_integer()}) ::
          %{
            enrollment_id: Ecto.UUID.t(),
            preauth_key: String.t(),
            nonce: String.t(),
            head_url: String.t(),
            expires_at: DateTime.t(),
            gateway_addr: String.t(),
            gateway_port: pos_integer(),
            gateway_ca: String.t()
          }
  def join_material(minted, %{address: address, port: port}) do
    %{
      enrollment_id: minted.enrollment.id,
      preauth_key: minted.preauth_key,
      nonce: minted.nonce,
      head_url: head_control_url(),
      expires_at: minted.enrollment.preauth_expires_at,
      gateway_addr: address,
      gateway_port: port,
      gateway_ca: gateway_ca_pem()
    }
  end

  @doc """
  The head control url a joining node is told to dial: the **public** one.

  A node dials the head over the internet, so `:public_url` is what it is
  handed. `:base_url` is the internal app↔head channel — a Docker service name
  in deploy — that an external device cannot resolve, and it is only the
  dev/unset fallback. A deploy env must set `OVERLAY_HEAD_PUBLIC_URL` to the
  public head control url before any external device joins.
  """
  @spec head_control_url() :: String.t()
  def head_control_url do
    public_head_url() ||
      :sixnet |> Application.fetch_env!(Sixnet.Overlay.Head) |> Keyword.fetch!(:base_url)
  end

  @doc """
  The head's public address, or nil where none is set. Never the internal one
  that `head_control_url/0` falls back to.
  """
  @spec public_head_url() :: String.t() | nil
  def public_head_url do
    public_url = Application.fetch_env!(:sixnet, Sixnet.Overlay.Head)[:public_url]
    if is_binary(public_url) and String.trim(public_url) != "", do: public_url
  end

  @doc """
  Mints an enrollment. See `Sixnet.Overlay.Enrollments.mint/2`.
  """
  defdelegate mint_enrollment(actor, attrs), to: Enrollments, as: :mint

  @doc """
  Records the pre-auth key the head minted. See
  `Sixnet.Overlay.Enrollments.issue/4`.
  """
  defdelegate issue_enrollment(actor, enrollment, preauth_key_id, expires_at),
    to: Enrollments,
    as: :issue

  @doc """
  Records the head's registration binding. See
  `Sixnet.Overlay.Enrollments.register/3`.
  """
  defdelegate register_enrollment(actor, enrollment, binding), to: Enrollments, as: :register

  @doc "Records an exchange. See `Sixnet.Overlay.Enrollments.exchange/2`."
  defdelegate exchange_enrollment(actor, enrollment), to: Enrollments, as: :exchange

  @doc "Ends an unused enrollment. See `Sixnet.Overlay.Enrollments.expire/3`."
  defdelegate expire_enrollment(actor, enrollment, reason), to: Enrollments, as: :expire

  @doc "Refuses an enrollment. See `Sixnet.Overlay.Enrollments.refuse/3`."
  defdelegate refuse_enrollment(actor, enrollment, reason), to: Enrollments, as: :refuse

  @doc """
  Declares an enrollment compromised, with no evidence of what was presented.
  See `Sixnet.Overlay.Enrollments.compromise/4`.
  """
  defdelegate compromise_enrollment(actor, enrollment, reason), to: Enrollments, as: :compromise

  @doc """
  Declares an enrollment compromised, recording the node key that was
  presented instead — the evidence the incident is read from afterwards. See
  `Sixnet.Overlay.Enrollments.compromise/4`.
  """
  defdelegate compromise_enrollment(actor, enrollment, reason, presented_node_key),
    to: Enrollments,
    as: :compromise

  @doc """
  The enrollment a pre-auth key id names in the scope's organization, or
  `nil`. See `Sixnet.Overlay.Enrollments.get_by_preauth_key_id/2`.
  """
  defdelegate get_enrollment_by_preauth_key_id(actor, preauth_key_id),
    to: Enrollments,
    as: :get_by_preauth_key_id

  @doc """
  Stores an exchange's material, encrypted, for an hour, and answers when it
  dies. See `Sixnet.Overlay.Enrollments.store_material/3`.
  """
  defdelegate store_enrollment_material(enrollment, material),
    to: Enrollments,
    as: :store_material

  @doc "As `store_enrollment_material/2`, against a given clock."
  defdelegate store_enrollment_material(enrollment, material, now),
    to: Enrollments,
    as: :store_material

  @doc """
  Reads an exchange's material back for a retry. See
  `Sixnet.Overlay.Enrollments.fetch_material/2`.
  """
  defdelegate fetch_enrollment_material(enrollment), to: Enrollments, as: :fetch_material

  @doc "As `fetch_enrollment_material/1`, against a given clock."
  defdelegate fetch_enrollment_material(enrollment, now), to: Enrollments, as: :fetch_material

  @doc """
  Deletes material past its hour. See
  `Sixnet.Overlay.Enrollments.sweep_material/1`.
  """
  defdelegate sweep_enrollment_material(now), to: Enrollments, as: :sweep_material

  @doc """
  Whether a bearer presented on the internal surface is the gateway's.

  `{:ok, :gateway}` or `{:error, :invalid_bearer}`. See
  `Sixnet.Overlay.InternalToken`, and note what this is NOT: an overlay peer
  is not a caller here. The internal surface lives on the docker-network side
  of the gateway, and `SixnetWeb.OverlayInternalRouter` refuses anything
  carrying an `X-Overlay-Peer*` header outright, before it looks at a bearer.
  """
  defdelegate admit_internal_bearer(token), to: InternalToken, as: :verify

  @doc """
  The internal CA's roots a node is to trust, as PEM. See
  `Sixnet.Overlay.CA.trust_pem/0`.

  Public certificates, not a secret: a joining node is handed them in its join
  material so the connector's first exchange can verify the gateway's TLS. One
  certificate, and two while one root is replacing another — a node that joins
  then has to trust whichever of them signs the gateway's certificate by the
  time it connects.
  """
  @spec gateway_ca_pem() :: String.t()
  defdelegate gateway_ca_pem, to: CA, as: :trust_pem

  @doc """
  A gateway TLS certificate for the platform's overlay hostname.

  The one door for `POST /internal/gateway/cert`. `addresses` are the
  gateway's own overlay addresses, and this is where they are checked: each has
  to be an address **this scheme could have issued** (`Sixnet.Overlay.Prefix`
  locates it), so a caller holding the internal bearer cannot have a
  certificate minted for an address outside the overlay. The hostname is not
  the caller's to choose at all — it is `platform_hostname`, the single name
  every node's config document tells it to dial, and a leaf for any other name
  would be a leaf no node would accept.

  `{:error, :invalid_address}` for an address that is not a well-formed overlay
  address, and `{:error, :no_addresses}` for none at all: a certificate with no
  address SANs is one the gateway asked for by mistake.

  Ungated in the `Sixnet.Access` sense and deliberately so, like
  `head_register/1`: the caller is a container holding a shared secret, not a
  person holding a role, and a tenant check against it would answer nothing.
  """
  @spec issue_gateway_cert([String.t()]) ::
          {:ok, CA.leaf()} | {:error, :invalid_address | :no_addresses | term()}
  def issue_gateway_cert([]), do: {:error, :no_addresses}

  def issue_gateway_cert(addresses) when is_list(addresses) do
    if Enum.all?(addresses, &overlay_address?/1) do
      CA.issue_gateway_cert(hostname: platform_hostname(), addresses: addresses)
    else
      {:error, :invalid_address}
    end
  end

  # An address this scheme could have ISSUED — well-formed, inside the
  # overlay's own ULA, locatable by `Prefix` — and deliberately not an address
  # this gateway is known to HOLD. The gateway asks at boot, when its own grant
  # may be moments old or momentarily unreadable, and refusing then would leave
  # it with no TLS identity at all; a certificate is not authorization, and what
  # a gateway may reach is the World's filters, not its SANs.
  #
  # That is safe on one condition, which is true today and is the thing to
  # check before it stops being: **nothing verifies a peer BY IP against this
  # root.** Nodes verify the gateway by the `dNSName` — `platform_hostname`,
  # which is not the caller's to choose — and the `iPAddress` SANs exist so an
  # operator dialling a literal address is not told the certificate is wrong.
  # The day something authenticates a peer by matching an overlay address in a
  # certificate to this root, this check becomes an authorization decision and
  # has to resolve to a live grant instead.
  defp overlay_address?(address) when is_binary(address) do
    with {:ok, tuple} <- address |> String.to_charlist() |> :inet.parse_ipv6strict_address(),
         {:ok, _prefix, _host_index} <-
           Prefix.locate(%Postgrex.INET{address: tuple, netmask: 128}) do
      true
    else
      _not_an_overlay_address -> false
    end
  end

  defp overlay_address?(_address), do: false

  defp platform_hostname do
    :sixnet
    |> Application.fetch_env!(__MODULE__)
    |> Keyword.fetch!(:platform_hostname)
  end

  defp overlay_base_domain do
    :sixnet
    |> Application.fetch_env!(__MODULE__)
    |> Keyword.fetch!(:overlay_base_domain)
  end

  # `Sixnet.Access.check/3` and nothing else. The object is whatever the
  # caller was already holding: `Access.tenant_of/1` reads `organization_id` off
  # any struct that has one, so a `%NodeService{}`, a `%NodeGrant{}` and a
  # `%ReachGrant{}` all answer "which tenant is this" without a second query —
  # and a struct from another organization is `:tenant_mismatch` before any
  # rule runs.
  defp manages(%Actor{} = actor, object), do: Access.check(actor, :overlay_manage, object)

  # The same door, a different tenant. `:overlay_platform` is checked against
  # the platform organization and nothing else, so the object is read from
  # `Sixnet.Overlay.Platform` rather than from anything the caller handed
  # us: a "which organization is the platform" a caller could name would be an
  # authority a caller could choose.
  defp platform_manages(%Actor{} = actor),
    do: Access.check(actor, :overlay_platform_manage, Platform.organization())

  defp reads(%Actor{} = actor, object), do: Access.check(actor, :overlay_read, object)
end
