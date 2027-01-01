defmodule Sixnet.Overlay.Nodes do
  @moduledoc """
  The only writer of `nodes`, `node_keys`, `runtime_tokens`, `node_claims`
  and `derp_revocations`.

  Every entry point appends to `node_events` and lets the ledger's projection
  write the rows. Nothing here updates a projection column directly: a repair
  is `mix ledger.rebuild --ledger overlay_nodes`, never an `UPDATE`.

  ## Claims

  Enrolling a node claims it for the owner's tenant, and `claim/3` gives it to
  a second tenant (`Sixnet.Overlay.NodeClaims`). A tenant can end its own claim
  and nobody else's: `release/4` takes the node out of that tenant's networks,
  and only when no other tenant has it does it become `revoke/3`, which ends
  the node itself.

  ## What outlives a node

  A node's row, its `node_credential_hash` and every claim there has been on it
  stay for good once the node has ended, and so do its events, which the three
  are rebuilt from. `Sixnet.Api.Nodes.verify_released/3` is answered from them,
  and nobody but this service has a hash to compare a credential with. **Anything
  that removes old rows has to keep all of them**: without any one, a tenant's
  node can never again be told that the tenant has it no more.

  One thing in the code does not: `Sixnet.Release.rollback/2` past the migration
  that made `node_claims` drops every claim and deletes the events that tell of
  them. A foreign key would remove them too, with another row: deleting a
  subject deletes the nodes it enrolled, each with every tenant's claim on it,
  and its own claims on others, and deleting a network deletes its subjects.
  Neither is ever deleted. A subject is marked removed
  (`Sixnet.Subjects.remove/2`) and a network closed.

  ## A rebuild that cannot be written refuses, loudly

  `project/2` re-derives all three tables from the stream, and the stream can
  name a row the database will not accept: an enrollment or a case runtime that
  has since been deleted nilifies the token's column but not the event that
  named it. That is `{:error, changeset}` out of the projection — which rolls
  the append back, and makes `mix ledger.rebuild` say so — and it is the
  designed outcome, not a gap. A projection that quietly dropped the reference
  would leave the row disagreeing with its own stream, which is the one thing
  a disposable cache may never do. `Sixnet.Overlay.RuntimeToken`'s changeset
  carries the two `foreign_key_constraint`s that make the refusal a two-tuple.
  """

  import Ecto.Query
  require Logger

  # How long a claim waits for the render lock, in milliseconds. A third of
  # what a query gets, so a claim that cannot have it is refused and not
  # raised, and what waits behind the claim on the node's lock waits no longer.
  @render_wait 5_000

  alias Sixnet.Subjects.Subject
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Connections
  alias Sixnet.Actor
  alias Sixnet.Ledger
  alias Sixnet.Overlay.CA
  alias Sixnet.Overlay.ClaimExpiry
  alias Sixnet.Overlay.ClaimLapseWorker
  alias Sixnet.Overlay.DerpRevocations
  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Overlay.Enrollments
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaim
  alias Sixnet.Overlay.NodeClaims
  alias Sixnet.Overlay.NodeEvent
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeKey
  alias Sixnet.Overlay.NodeReducer
  alias Sixnet.Overlay.Render.Store
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Overlay.ResourceChanges
  alias Sixnet.Overlay.RuntimeToken
  alias Sixnet.Overlay.NodeSubject
  alias Sixnet.AfterCommit
  alias Sixnet.Repo

  @doc """
  Records a node's enrolment and returns the row the projection wrote.

  `attrs` names the owner (exactly one of `:machine_id`, `:user_id`,
  `:case_runtime_id`), the node's `:name`, its `:head_node_id` and, when the
  head's registration callback carried one, its first `:node_key`.

  A node carries no `organization_id` — its tenancy is its grants (design §3)
  — but the scope enrolling it has one, and the owner must belong to it:
  `{:error, :subject_not_in_organization}` otherwise, refused before anything
  is appended (`Sixnet.Overlay.NodeSubject`).

  The node is claimed for the owner's tenant in the same append. Pass the
  `:enrollment_id` that brought it, if one did, for the claim to name, and a
  `:claim_expires_at` for a claim that lapses then
  (`Sixnet.Overlay.ClaimExpiry`).

  It waits while the certificate authority's issuance is being moved to
  another root, and holds that move off until this commits
  (`Sixnet.Overlay.CA`, "The locks"): the move asks whether every node holds
  the root, and a node made while it asked would be one it never counted.
  """
  @spec enroll(Actor.t(), map()) :: {:ok, Node.t()} | {:error, term()}
  def enroll(%Actor{} = actor, attrs) do
    AfterCommit.transact(fn ->
      with :ok <- CA.lock_fleet(:shared),
           :ok <- NodeSubject.lock(actor, attrs),
           :ok <- NodeSubject.in_organization(actor, attrs) do
        node_id = UUIDv7.generate()

        payload =
          attrs
          |> Map.take([:name, :head_node_id, :machine_id, :user_id, :case_runtime_id, :node_key])
          |> Map.new(fn {key, value} -> {to_string(key), value} end)

        at = DateTime.utc_now()

        actor
        |> append(node_id, [
          %{kind: "enrolled", payload: payload, occurred_at: at},
          %{kind: "claimed", payload: claimed_payload(attrs), occurred_at: at}
        ])
        |> lapse_at_deadline(attrs[:claim_expires_at])
      end
    end)
  end

  @doc """
  Claims a node that is already on the network for a subject of another tenant.

  `attrs` names the subject as `enroll/2`'s do, the `:name` the node has there,
  the `:enrollment_id` that tenant issued and, for a claim that lapses, its
  `:claim_expires_at`. Whether the tenant agreed is the
  caller's to have checked (`Sixnet.Overlay.EnrollmentFlow.attach/3`), and the
  caller holds the subject's lock.

  `{:error, :node_not_active}` for a revoked node, `{:error,
  :node_not_shareable}` for one that is the platform's, a runtime's or a
  computer's, and `{:error, :already_claimed}` where the tenant has a live claim
  on it, all read under the node's lock.

  `{:error, :render_busy}` where the claim could not have the render lock in
  five seconds (`stored/1`). Nothing is written, and the same claim is good
  again.
  """
  @spec claim(Actor.t(), Node.t(), map()) :: {:ok, Node.t()} | {:error, term()}
  def claim(%Actor{} = actor, %Node{} = node, attrs) do
    with {:ok, {:claimed, node}} <- claim_or_renew(actor, node, attrs, nil), do: {:ok, node}
  end

  @typedoc """
  What an enrollment that replaces brings to a claim: who asked for the
  replacement and why (`Sixnet.Overlay.Enrollments.replacement/1`), and the
  organizations whose locks the caller holds.
  """
  @type renewal :: %{actor: Actor.t(), reason: String.t(), locked: MapSet.t(Ecto.UUID.t())}

  @doc """
  `claim/3` by an enrollment that replaces a machine's nodes, for a device that
  may be the machine's node already.

  Where the tenant's live claim on the node is the same machine's, it is
  renewed: it ends as `release/4` ends one, by whoever asked for the
  replacement and with their reason, and the new one is made in the same
  transaction. So the node is never without the tenant's claim and never has
  two. The node stays on the network, also where no other tenant has it, and no
  other tenant's claim is touched. A claim of another of the tenant's machines,
  or of a person's, is `{:error, :already_claimed}` still.

  Its place in the tenant's networks ends with the older claim, and the caller
  gives it back (`Sixnet.Overlay.Grants.ensure_in_transaction/4`).

  The caller holds the locks of every organization in `renewal.locked`. If the
  node is in one that is not there, that is `{:error,
  {:revocation_orgs_changed, node_id}}`, for `with_fresh_orgs/1`.

  With no renewal it is `claim/3`.
  """
  @spec claim_or_renew(Actor.t(), Node.t(), map(), renewal() | nil) ::
          {:ok, {:claimed | :renewed, Node.t()}} | {:error, term()}
  def claim_or_renew(%Actor{} = actor, %Node{id: node_id}, attrs, renewal) do
    payload = claimed_payload(attrs)
    tenant_id = payload["tenant_id"]

    AfterCommit.transact(fn ->
      with :ok <- NodeSubject.in_organization(actor, attrs),
           {:ok, _locked} <- lock_node(node_id),
           :ok <- active(node_id),
           :ok <- shareable(node_id),
           {:ok, held} <- renewable(NodeClaims.live_for(node_id, tenant_id), attrs, renewal),
           {:ok, stored} <- stored(node_id),
           {:ok, how} <- end_renewed(held, renewal),
           event = %{kind: "claimed", payload: Map.put(payload, "stored", stored)},
           {:ok, node} <-
             actor
             |> append(node_id, [event], tenant_id)
             |> lapse_at_deadline(attrs[:claim_expires_at]) do
        {:ok, {how, node}}
      end
    end)
  end

  # The claim to end for the new one: none, or the same machine's.
  defp renewable(nil, _attrs, _renewal), do: {:ok, nil}

  defp renewable(
         %NodeClaim{node_id: node_id, machine_id: machine_id} = held,
         %{machine_id: machine_id},
         %{locked: locked}
       )
       when is_binary(machine_id) do
    with :ok <- check_revocation_orgs(node_id, locked), do: {:ok, held}
  end

  defp renewable(%NodeClaim{}, _attrs, _renewal), do: {:error, :already_claimed}

  defp end_renewed(nil, _renewal), do: {:ok, :claimed}

  defp end_renewed(%NodeClaim{} = held, %{actor: actor, reason: reason}) do
    with {:ok, _node} <- end_claim(actor, held, reason), do: {:ok, :renewed}
  end

  # The numbers of the node's newest stored World and config, read under the
  # render lock, which this transaction then holds to its end. So no revision
  # is stored between this read and the claim: every stored revision is
  # either one of these or older, or is written after the claim is there to
  # be seen. It is where the enrolling tenant's stored numbers stop
  # (`Sixnet.Overlay.TenantView`, "What was stored before another claimed the
  # device"), and a line drawn by two clocks would move.
  #
  # The render lock is the last this transaction waits for, as the order has
  # it (`Sixnet.Overlay`). A claim with a near deadline is given its job after
  # it (`lapse_at_deadline/2`), and the lock that insert asks for is one it
  # tries and does not wait for.
  #
  # A claim is a request a device waits on, so it waits `@render_wait` for
  # the lock and no longer, and is then `{:error, :render_busy}`: nothing is
  # written, and the same claim can be made again.
  defp stored(node_id) do
    case Store.lock(Repo, @render_wait) do
      :ok ->
        %{world: world, config: config} = Store.newest(Repo, node_id)
        {:ok, %{"world" => world, "config" => config}}

      {:error, :busy} ->
        {:error, :render_busy}
    end
  end

  # A device somebody carries or keeps: a tenant's person's or its machine's.
  defp shareable(node_id) do
    claims = NodeClaims.live(node_id)

    if claims != [] and Enum.all?(claims, &shareable?/1),
      do: :ok,
      else: {:error, :node_not_shareable}
  end

  defp shareable?(%NodeClaim{case_runtime_id: run_id}) when is_binary(run_id), do: false

  defp shareable?(%NodeClaim{machine_id: machine_id}) when is_binary(machine_id) do
    platform = Network.platform_id()

    case Repo.get(Subject, machine_id) do
      %Subject{organization_id: ^platform} -> false
      %Subject{computer_id: computer_id} -> is_nil(computer_id)
    end
  end

  defp shareable?(%NodeClaim{}), do: true

  defp claimed_payload(attrs) do
    attrs
    |> Map.take([:name, :machine_id, :user_id, :case_runtime_id, :enrollment_id])
    |> Map.merge(%{claim_id: UUIDv7.generate(), tenant_id: owner_tenant(attrs)})
    |> Map.new(fn {key, value} -> {to_string(key), value} end)
    |> claim_expiry(attrs[:claim_expires_at])
  end

  # Left out where there is none, so a claim that never lapses is written as
  # it always was.
  defp claim_expiry(payload, nil), do: payload

  defp claim_expiry(payload, %DateTime{} = expires_at),
    do: Map.put(payload, "expires_at", DateTime.to_iso8601(expires_at))

  defp owner_tenant(attrs) do
    owner_id = attrs[:machine_id] || attrs[:user_id] || attrs[:case_runtime_id]

    owner_id &&
      Repo.one(
        from(subject in Subject, where: subject.id == ^owner_id, select: subject.tenant_id)
      )
  end

  @doc "Issues the node's bearer credential, recording only its hash."
  @spec issue_credential(term(), Node.t(), String.t()) :: {:ok, Node.t()} | {:error, term()}
  def issue_credential(actor, %Node{id: node_id}, credential_hash) do
    append(actor, node_id, [
      %{kind: "credential_issued", payload: %{"node_credential_hash" => credential_hash}}
    ])
  end

  @doc """
  Issues a runtime token against a node.

  `attrs` carries `:jti` and, where the token names them, `:enrollment_id` and
  `:case_runtime_id`. The `runtime_tokens` row is written by the projection,
  not here.
  """
  @spec issue_token(term(), Node.t(), map()) :: {:ok, Node.t()} | {:error, term()}
  def issue_token(actor, %Node{id: node_id}, attrs) do
    payload =
      attrs
      |> Map.take([:jti, :enrollment_id, :case_runtime_id])
      |> Map.new(fn {key, value} -> {to_string(key), value} end)

    append(actor, node_id, [%{kind: "token_issued", payload: payload}])
  end

  @doc """
  Records the head node id the head has allocated for a node it already
  enrolled, replacing the one it had.

  This is the head coming round again. It allocates its node id inside its own
  write transaction and calls back before committing, so a transaction it then
  abandons leaves Sixnet holding an id no node will ever use — and the
  retry brings a different one. A World is served BY head node id (master
  §2.3), so a node still carrying the abandoned one is a node the head cannot
  look up. `Sixnet.Overlay.EnrollmentFlow.register/1` is what decides that a
  callback is that retry rather than somebody else holding the pre-auth key,
  and it is the only caller.

  It appends `enrolled` — the vocabulary in master §2.6 is closed and this is
  what "the head enrolled this node, again" is called — carrying the node's own
  name and owner unchanged beside the new id, because
  `Sixnet.Overlay.NodeReducer` reads all of them off that event and a
  payload that omitted them would blank the columns. It carries **no**
  `node_key`: the machine is the same machine and its key interval is still
  open, and opening a second interval for a key that already has one is what
  the `node_keys` exclusion constraint exists to refuse.

  A node that is not `:active` is `{:error, :node_not_active}` and nothing is
  appended, for the reason `Sixnet.Overlay.Grants.grant/3` refuses one an
  address: revocation is terminal, and a second `enrolled` on a revoked node's
  stream is the one event that would argue otherwise. The fold absorbs it, so
  the row would not move — but a stream saying "enrolled" after "revoked" is a
  stream that has to be read carefully to be believed, and that is the property
  a disposable projection cannot afford to lose. Read from the row, not from
  the struct the caller is holding, which may have been read before the
  revocation landed.
  """
  @spec rebind_head(term(), Node.t(), String.t()) :: {:ok, Node.t()} | {:error, term()}
  def rebind_head(actor, %Node{} = node, head_node_id) when is_binary(head_node_id) do
    with :ok <- active(node.id) do
      append(actor, node.id, [
        %{
          kind: "enrolled",
          payload: %{
            "name" => node.name,
            "head_node_id" => head_node_id,
            "machine_id" => node.machine_id,
            "user_id" => node.user_id,
            "case_runtime_id" => node.case_runtime_id
          }
        }
      ])
    end
  end

  defp active(node_id) do
    status = Repo.one(from(node in Node, where: node.id == ^node_id, select: node.status))

    if status == :active, do: :ok, else: {:error, :node_not_active}
  end

  @doc "Renames a node."
  @spec rename(term(), Node.t(), String.t()) :: {:ok, Node.t()} | {:error, term()}
  def rename(actor, %Node{id: node_id}, name) do
    append(actor, node_id, [%{kind: "renamed", payload: %{"name" => name}}])
  end

  @doc """
  Records a key rotation: closes the previous interval, opens the next.

  The head does not commit a new key until this has been appended (design §4),
  so this call is on the synchronous path and must not be made asynchronous.
  """
  @spec rotate_key(term(), Node.t(), String.t(), String.t()) :: {:ok, Node.t()} | {:error, term()}
  def rotate_key(actor, %Node{id: node_id}, old_key, new_key) do
    append(actor, node_id, [
      %{kind: "key_rotated", payload: %{"old_key" => old_key, "new_key" => new_key}}
    ])
  end

  @doc """
  Sets when a tenant's claim on a person's device lapses, or with `nil` that
  it never does (`Sixnet.Overlay.ClaimExpiry`).

  Only the tenant's own live claim is found, so a tenant cannot move
  another's: `{:error, :node_not_claimed}` where it has none, and `{:error,
  :not_a_persons_device}` for a claim a machine or a runtime made.

  The expiry only moves later. A time earlier than the one the claim has, or
  any time for a claim that never lapses, is taken with `shorten: true` alone
  and otherwise changes nothing. The expiry it already has changes nothing
  either, so the call may be sent again. Either way the claim is answered as
  it now stands.

  With `if_none: true` the time is taken only by a claim that has no expiry,
  whatever `shorten` says, and one that has an expiry is left as it is. That
  is for a tenant giving a first expiry to a claim made before it gave any:
  sent late, it cannot replace a renewal made since.

  A later time renews a lapsed claim. A time that has passed makes the claim
  lapsed from this call on, and the next sweep records it.
  """
  @spec set_claim_expiry(Actor.t(), Node.t(), NodeClaims.tenant_id(), DateTime.t() | nil) ::
          {:ok, NodeClaim.t()} | {:error, :node_not_claimed | :not_a_persons_device | term()}
  @spec set_claim_expiry(
          Actor.t(),
          Node.t(),
          NodeClaims.tenant_id(),
          DateTime.t() | nil,
          keyword()
        ) ::
          {:ok, NodeClaim.t()} | {:error, :node_not_claimed | :not_a_persons_device | term()}
  def set_claim_expiry(%Actor{} = actor, %Node{id: node_id}, tenant_id, expires_at, opts \\ []) do
    AfterCommit.transact(fn ->
      with {:ok, _locked} <- lock_node(node_id),
           {:ok, claim} <- a_persons_claim(node_id, tenant_id) do
        if moves_claim_expiry?(claim, expires_at, opts),
          do: move_claim_expiry(actor, claim, expires_at),
          else: {:ok, claim}
      end
    end)
  end

  defp moves_claim_expiry?(%NodeClaim{expires_at: held}, wanted, opts) do
    if Keyword.get(opts, :if_none, false),
      do: is_nil(held) and not is_nil(wanted),
      else: ClaimExpiry.moves?(held, wanted, Keyword.get(opts, :shorten, false))
  end

  defp a_persons_claim(node_id, tenant_id) do
    case NodeClaims.live_for(node_id, tenant_id) do
      nil -> {:error, :node_not_claimed}
      %NodeClaim{user_id: user_id} = claim when is_binary(user_id) -> {:ok, claim}
      %NodeClaim{} -> {:error, :not_a_persons_device}
    end
  end

  defp move_claim_expiry(actor, %NodeClaim{node_id: node_id} = claim, expires_at) do
    event = %{
      kind: "claim_expiry_set",
      payload: %{
        "claim_id" => claim.id,
        "expires_at" => expires_at && DateTime.to_iso8601(expires_at)
      },
      # The renderer's clock, which the fold reads a passed expiry by.
      occurred_at: ClaimExpiry.clock()
    }

    # The node's own render is `append/4`'s. Its peers are rendered whenever
    # the expiry moves, and not only when this call found the claim on the
    # other side of a lapse: a peer that rendered between this call's reading
    # of the clock and its commit saw the expiry it had before, and may have
    # dropped the device. Nothing else would render that peer again, since the
    # sweep finds nothing due and no ledger says the peer is behind.
    with {:ok, _node} <- append(actor, node_id, [event], claim.tenant_id),
         :ok <- render_tenant_places(claim) do
      moved = Repo.get!(NodeClaim, claim.id)
      ClaimLapseWorker.schedule(moved)
      {:ok, moved}
    end
  end

  # A claim made with an expiry is given the job that records its lapse, if
  # the deadline is nearer than the sweep looks ahead
  # (`Sixnet.Overlay.ClaimLapseWorker`). A claim with none costs nothing here.
  defp lapse_at_deadline(appended, nil), do: appended

  defp lapse_at_deadline({:ok, %Node{id: node_id}} = appended, %DateTime{}) do
    now = ClaimExpiry.clock()
    for claim <- NodeClaims.live(node_id), do: ClaimLapseWorker.schedule(claim, now)
    appended
  end

  defp lapse_at_deadline(refused, %DateTime{}), do: refused

  # Every node of the tenant's networks this device has a place in: each of
  # them may hold a path to it or from it.
  defp render_tenant_places(%NodeClaim{node_id: node_id, tenant_id: tenant_id}) do
    for org_id <- tenant_org_ids(node_id, tenant_id) do
      {:ok, _jobs} = RenderWorker.enqueue_organization(org_id)
    end

    :ok
  end

  @doc """
  Records that a claim has lapsed, for `Sixnet.Overlay.ClaimExpirySweeper`.

  The claim is read again under the node's lock, and one that is no longer due
  at `now` is `{:error, :moved_on}`: it ended, was renewed, or has had its
  lapse recorded. Nothing ends. The device and every node of the tenant's
  networks it has a place in are rendered again.
  """
  @spec lapse_claim(Actor.t(), Ecto.UUID.t(), DateTime.t()) ::
          {:ok, NodeClaim.t()} | {:error, :moved_on | term()}
  def lapse_claim(%Actor{} = actor, claim_id, %DateTime{} = now) do
    AfterCommit.transact(fn ->
      with %NodeClaim{node_id: node_id} <- Repo.get(NodeClaim, claim_id) || {:error, :moved_on},
           {:ok, _locked} <- lock_node(node_id),
           {:ok, claim} <- still_due(Repo.get(NodeClaim, claim_id), now),
           event = %{kind: "claim_lapsed", payload: %{"claim_id" => claim.id}},
           {:ok, _node} <- append(actor, node_id, [event], claim.tenant_id),
           :ok <- render_tenant_places(claim) do
        {:ok, Repo.get!(NodeClaim, claim.id)}
      end
    end)
  end

  defp still_due(%NodeClaim{ended_at: nil, lapsed_at: nil} = claim, now) do
    if ClaimExpiry.lapsed?(claim, now), do: {:ok, claim}, else: {:error, :moved_on}
  end

  defp still_due(_gone_or_moved_on, _now), do: {:error, :moved_on}

  @doc """
  Revokes a node: the row, every key it holds, every token it holds — and its
  place in **every organization it had one in**.

  Revocation is terminal and it is terminal everywhere at once. A node that has
  been taken away has not been taken away from one tenant: it holds no address
  anywhere afterwards, publishes nothing anywhere, and is the grantee of no
  path anywhere. So this appends `revoked` to the node's own stream and then
  deactivates every grant it holds — and `Sixnet.Overlay.Grants.deactivate/3`
  is what takes each organization's half down, services first and the paths the
  node held as grantee second. Design §8 invariant 4 — a withdrawn decision
  takes its paths **in the same transaction** — and a revoked node is the most
  upstream decision there is.

  **Every** grant, not only the `:active` ones. A path may be opened against an
  inactive grant — `Sixnet.Overlay.ReachGrants.grant/2` asks whether the
  grant ROW exists, which is exactly what the composite foreign key enforces —
  so "no address anywhere" is only true if every grant hears this.

  The grants are walked in `organization_id` order, which is the cheapest way
  to keep two revocations of two nodes that share two tenants from taking the
  same two org locks in opposite orders.

  ## Every lock this needs, before the node's own — and the org set it seeds

  **Every organization's locks are taken up front**, in `organization_id` order
  and in `Sixnet.Overlay.Grants`' inter-ledger order, before the `revoked`
  append takes the node's subject lock. That is `Sixnet.Overlay`'s moduledoc
  rule — the node subject lock comes after every org lock — and this is the one
  call that would otherwise break it: taking `node_events:<id>` first and
  reaching the org ledgers afterwards puts a node lock underneath their org
  locks in a context where every other writer holds the org lock first.

  The org set it locks — `S` — is **the orgs of the node's existing grants
  (read best-effort, before the locks) plus the orgs of its durable enrollment
  binding** (`Sixnet.Overlay.Enrollments.organization_ids_for_node/1`, any
  state). The enrollment half matters because a first registration now defers
  its grant to `Sixnet.Overlay.GrantWorker`, so a `registered` node may hold
  **no grant row yet** while a grant into its enrollment's org is in flight:
  seeding `S` with the enrollment's org means the revoke locks the tenant the
  worker will grant into, and a zero-grant pending node is still revocable.

  ## Re-read under `node_events` before appending

  Both grant writers hold the node lock through their persisted liveness
  check. Revocation re-reads its org set under that same lock. If a grant
  expanded `S`, nothing is appended: the outer transaction releases its locks
  and retries with a fresh, sorted set, at most three attempts. Nested callers
  receive a tagged error and must roll back their whole owner transaction.
  Taking an additional org lock beneath `node_events` would invert the order.

  **Every** grant in `S`, not only the `:active` ones. A path may be opened
  against an inactive grant — `Sixnet.Overlay.ReachGrants.grant/2` asks
  whether the grant ROW exists, which the composite foreign key enforces — so
  "no address anywhere" holds only if every grant in `S` hears this.

  After the commit the node's control socket is told
  (`Sixnet.Overlay.Connections.node_revoked/1`) and closes 4401 at once,
  rather than at the node's next connect.
  """
  @spec revoke(term(), Node.t(), String.t()) :: {:ok, Node.t()} | {:error, term()}
  def revoke(actor, %Node{id: node_id}, reason) do
    if Repo.in_transaction?() do
      Logger.error(
        "Nested overlay revocation missing locked org set - node_id: #{node_id}, org_count: 0"
      )

      {:error, :revocation_locks_required}
    else
      with {:ok, [node]} <- attempt([node_id], &revoke(actor, &1, reason, &2)),
           do: {:ok, node}
    end
  end

  @doc """
  Ends one tenant's claim on a node: its addresses, services and paths in that
  tenant's networks, and nothing anywhere else.

  The last claim to end takes the node with it, and is `revoke/3`: a device no
  tenant has is nobody's to carry. While another tenant still has it the node
  stays on the network, its key and its control channel untouched.

  Answers the node as the tenant now has it, so `:revoked` either way. A claim
  that has already ended answers the same and changes nothing. `{:error,
  :node_not_claimed}` for a node the tenant never had, which is also what the
  platform's own gateway is to it.

  Locks and retries as `revoke/3` does, over every organization the node is in
  and not only this tenant's: whether this is the last claim is known only
  under the node's lock, and no organization's lock may be taken there.
  """
  @spec release(term(), Node.t(), NodeClaims.tenant_id(), String.t()) ::
          {:ok, Node.t()} | {:error, term()}
  def release(actor, %Node{} = node, tenant_id, reason) do
    with {:ok, [node]} <- release_together(actor, [node], tenant_id, reason), do: {:ok, node}
  end

  @doc """
  `release/4` of the claim this enrollment made, and of no other.

  A tenant that let a shared device go may have it again by a newer enrollment.
  Taking back the old one then finds its claim over already and leaves the new
  one alone. A claim that names no enrollment is taken to be this one's.
  """
  @spec release_enrolled(term(), Ecto.UUID.t(), Ecto.UUID.t(), NodeClaims.tenant_id(), String.t()) ::
          {:ok, Node.t()} | {:error, term()}
  def release_enrolled(actor, node_id, enrollment_id, tenant_id, reason) do
    false = Repo.in_transaction?()

    # Read under the node's lock, which `attempt/2` takes.
    release = fn node, seeded ->
      case NodeClaims.live_for(node_id, tenant_id) do
        %NodeClaim{enrollment_id: newer} when newer not in [nil, enrollment_id] ->
          {:ok, NodeClaims.seen_by(node, tenant_id)}

        _its_own_or_ended ->
          release(actor, node, tenant_id, reason, seeded)
      end
    end

    with {:ok, [node]} <- attempt([node_id], release), do: {:ok, node}
  end

  @doc """
  Ends one tenant's claims on several nodes in one transaction: all of them, or
  none. Each is `release/4`, under every lock any of them needs.
  """
  @spec release_together(term(), [Node.t()], NodeClaims.tenant_id(), String.t()) ::
          {:ok, [Node.t()]} | {:error, term()}
  def release_together(actor, nodes, tenant_id, reason) do
    false = Repo.in_transaction?()
    attempt(Enum.map(nodes, & &1.id), &release(actor, &1, tenant_id, reason, &2))
  end

  @doc """
  Ends the tenant's claim on every live node a machine had before the one this
  enrollment put on the network: all of them, or none. Answers their ids.

  Each is `release/4`. The enrollment's own node is locked with them, and which
  of them are older is read again under the locks. If the claim the enrollment
  made has ended, nothing is: the machine's other nodes are not taken for one it
  no longer has.

  `{:error, :node_not_in_organization}` where one of them is not the
  enrollment's organization's to revoke (`revocable_in/2`).
  """
  @spec release_older(term(), Enrollment.t(), String.t()) ::
          {:ok, [Ecto.UUID.t()]} | {:error, term()}
  def release_older(actor, %Enrollment{id: enrollment_id} = enrollment, reason) do
    false = Repo.in_transaction?()

    with_fresh_orgs(fn ->
      AfterCommit.transact(fn ->
        case older_than(enrollment_id) do
          {_claim, []} -> {:ok, []}
          {claim, older} -> release_older_locked(actor, enrollment, claim, older, reason)
        end
      end)
    end)
  end

  defp release_older_locked(actor, enrollment, claim, older, reason) do
    seeded = older |> Enum.flat_map(&revocation_org_ids/1) |> MapSet.new()

    with :ok <- Grants.lock_organizations(MapSet.to_list(seeded)),
         {:ok, _locked} <- each_node(Enum.sort([claim.node_id | older]), &lock_node/1),
         {_claim, still} = older_than(enrollment.id),
         nodes = for(id <- still, id in older, do: Repo.get!(Node, id)),
         :ok <- all_revocable_in(nodes, enrollment.organization_id) do
      each_node(nodes, fn node ->
        with {:ok, _released} <- release(actor, node, claim.tenant_id, reason, seeded),
             do: {:ok, node.id}
      end)
    end
  end

  defp older_than(enrollment_id) do
    case NodeClaims.live_by(enrollment_id) do
      nil -> {nil, []}
      %NodeClaim{} = claim -> {claim, NodeClaims.older(claim)}
    end
  end

  defp all_revocable_in(nodes, org_id) do
    Enum.find_value(nodes, :ok, fn node ->
      with :ok <- revocable_in(node, %{id: org_id}), do: nil
    end)
  end

  @doc """
  `release/4` inside an owner transaction, using only its already-locked
  organization set. Every release of a tenant's comes through here.

  The tenant is told of each node it lets go of, in this transaction: in each
  of its networks the node has a place in, and where it has none, in the one
  the claim was made in (`NodeClaims.home/1`).
  """
  @spec release(term(), Node.t(), NodeClaims.tenant_id(), String.t(), MapSet.t()) ::
          {:ok, Node.t()} | {:error, term()}
  def release(actor, %Node{id: node_id} = node, tenant_id, reason, %MapSet{} = seeded) do
    true = Repo.in_transaction?()

    with {:ok, _locked} <- lock_node(node_id),
         home = placeless_home(node_id, tenant_id),
         {:ok, _node} <- release_locked(actor, node, tenant_id, reason, seeded) do
      if home, do: ResourceChanges.announce(home, "nodes", node_id)
      {:ok, NodeClaims.seen_by(Repo.get!(Node, node_id), tenant_id)}
    end
  end

  # Where to tell the tenant of a node that it has and that has no place in its
  # networks. Nil where there is a place, whose end is told there, where the
  # tenant has let the node go already, and for the platform. Read under the
  # node's lock, which a place is given under, and before the claim ends.
  defp placeless_home(_node_id, nil), do: nil

  defp placeless_home(node_id, tenant_id) do
    with %NodeClaim{} = claim <- NodeClaims.live_for(node_id, tenant_id),
         [] <- Grants.active_organization_ids(node_id, tenant_id) do
      NodeClaims.home(claim)
    else
      _none_or_placed -> nil
    end
  end

  defp release_locked(actor, %Node{id: node_id} = node, tenant_id, reason, seeded) do
    live = NodeClaims.live(node_id)

    case Enum.split_with(live, &(&1.tenant_id == tenant_id)) do
      {[], _others} ->
        if NodeClaims.ever?(node_id, tenant_id),
          do: {:ok, node},
          else: {:error, :node_not_claimed}

      {[_last], []} ->
        revoke(actor, node, reason, seeded)

      {[claim], _others} ->
        with :ok <- check_orgs(node_id, tenant_org_ids(node_id, tenant_id), seeded),
             do: end_claim(actor, claim, reason)
    end
  end

  defp end_claim(actor, %NodeClaim{node_id: node_id, tenant_id: tenant_id} = claim, reason) do
    # Before the projection writes the node's rows, as in `revoke_locked/4`.
    Store.lock!(Repo)

    event = %{kind: "claim_ended", payload: %{"claim_id" => claim.id, "reason" => reason}}
    org_ids = tenant_org_ids(node_id, tenant_id)
    grants = node_id |> grants_of() |> Enum.filter(&(&1.organization_id in org_ids))

    # Each place's end names the claim that ends with it, so a claim made after
    # it has its places whatever the clock of the host that writes either.
    with {:ok, node} <- append(actor, node_id, [event], tenant_id),
         :ok <-
           deactivate_grants(actor, grants, "the node was revoked: #{reason}",
             claim_id: claim.id,
             ended_with: claim.id
           ) do
      {:ok, node}
    end
  end

  defp tenant_org_ids(node_id, tenant_id) do
    Repo.all(
      from(network in Network,
        where: network.id in ^revocation_org_ids(node_id),
        where:
          fragment("? IS NOT DISTINCT FROM ?", network.tenant_id, type(^tenant_id, :binary_id)),
        select: network.id
      )
    )
  end

  @doc "Revokes inside an owner transaction using only its already-locked organization set."
  def revoke(actor, %Node{id: node_id}, reason, %MapSet{} = seeded) do
    true = Repo.in_transaction?()

    with :ok <- Ledger.lock_now(NodeEvent.ledger_spec(), node_id, Repo) do
      case Repo.get!(Node, node_id) do
        %Node{status: :revoked} = node ->
          {:ok, node}

        node ->
          with :ok <- check_revocation_orgs(node_id, seeded),
               do: revoke_locked(actor, node, reason, seeded)
      end
    end
  end

  @doc """
  Runs `fun`, a transaction that locks a set of organizations and then works
  inside it, again when a node turned out to be in one it had not locked: a
  new transaction, with a set read anew, at most three times in all.

  Inside a caller's transaction it runs once. The locks are the caller's and
  cannot be let go here, so the caller gets `{:error,
  {:revocation_orgs_changed, node_id}}` and must roll back.
  """
  @spec with_fresh_orgs((-> result)) :: result when result: {:ok, term()} | {:error, term()}
  def with_fresh_orgs(fun) when is_function(fun, 0),
    do: with_fresh_orgs(fun, if(Repo.in_transaction?(), do: 1, else: 3))

  defp with_fresh_orgs(fun, attempts) do
    case fun.() do
      {:error, {:revocation_orgs_changed, _node_id}} when attempts > 1 ->
        with_fresh_orgs(fun, attempts - 1)

      result ->
        result
    end
  end

  # `fun` ends one node's place under a locked org set; here it is given one.
  defp attempt(node_ids, fun), do: with_fresh_orgs(fn -> end_each(node_ids, fun) end)

  # Every node's lock before the first is revoked: a revocation takes the
  # render lock, which comes after them.
  defp end_each(node_ids, fun) do
    AfterCommit.transact(fn ->
      seeded = node_ids |> Enum.flat_map(&revocation_org_ids/1) |> MapSet.new()

      with :ok <- Grants.lock_organizations(MapSet.to_list(seeded)),
           {:ok, _locked} <- each_node(Enum.sort(node_ids), &lock_node/1) do
        each_node(node_ids, &fun.(Repo.get!(Node, &1), seeded))
      end
    end)
  end

  defp lock_node(node_id) do
    with :ok <- Ledger.lock_now(NodeEvent.ledger_spec(), node_id, Repo), do: {:ok, node_id}
  end

  defp each_node(node_ids, fun) do
    Enum.reduce_while(node_ids, {:ok, []}, fn node_id, {:ok, done} ->
      case fun.(node_id) do
        {:ok, result} -> {:cont, {:ok, done ++ [result]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  @doc "Checks a caller's locked org set under the node lock, without acquiring more locks."
  def check_revocation_orgs(node_id, seeded),
    do: check_orgs(node_id, revocation_org_ids(node_id), seeded)

  @doc """
  `:ok` when every one of `org_ids`, which are the node's, is in the set the
  caller locked. What is done to the node there then takes no further lock.
  """
  @spec check_orgs(Ecto.UUID.t(), [Ecto.UUID.t()], MapSet.t()) ::
          :ok | {:error, {:revocation_orgs_changed, Ecto.UUID.t()}}
  def check_orgs(node_id, org_ids, seeded) do
    current = MapSet.new(org_ids)

    if MapSet.subset?(current, seeded) do
      :ok
    else
      Logger.error(
        "Overlay revocation org set changed - node_id: #{node_id}, org_count: #{MapSet.size(current)}"
      )

      {:error, {:revocation_orgs_changed, node_id}}
    end
  end

  defp revoke_locked(actor, node, reason, seeded) do
    # For the order of the locks (`Sixnet.Overlay`, which `LockOrderTest`
    # holds): `overlay:render` comes before `overlay:derp_revocations`, and the
    # projection takes that one for the keys it closes. The removal, which is
    # what the render lock is for, is written after the projection.
    Store.lock!(Repo)

    with {:ok, node} <-
           append(actor, node.id, [%{kind: "revoked", payload: %{"reason" => reason}}]),
         cascadable = Enum.filter(grants_of(node.id), &MapSet.member?(seeded, &1.organization_id)),
         :ok <-
           deactivate_grants(actor, cascadable, "the node was revoked: #{reason}",
             ended_with: node.id
           ),
         {:ok, _removal} <- Store.remove_node(Repo, node.id),
         {:ok, _job} <- Sixnet.Overlay.HeadRemovalWorker.enqueue(node.id) do
      :ok = AfterCommit.run(fn -> Connections.node_revoked(node.id) end)
      {:ok, node}
    end
  end

  @doc """
  Whether this node's control channel is refused because its organization is
  closed. See `Sixnet.Overlay.node_for_control/2` for which closure
  counts: a live machine's organization for a machine's node, and every
  organization it holds a live grant of its own in for any other. A place a
  link gave it (`NodeGrant.link_id`) counts for neither. A node several
  tenants have is refused only when it is closed to all of them.

  `told` asks it of one tenant's claim and networks alone, which says nothing
  about anybody else's.
  """
  @spec control_closed?(Node.t(), :every_tenant | NodeClaims.tenant_id()) :: boolean()
  def control_closed?(%Node{} = node, told \\ :every_tenant) do
    {machines, others} =
      node.id
      |> machines_closed(told)
      |> Enum.split_with(&is_boolean/1)

    case {machines, others} do
      {[], _others} -> every_place_closed?(node.id, told)
      {machines, []} -> Enum.all?(machines)
      {machines, _others} -> Enum.all?(machines) and every_place_closed?(node.id, told)
    end
  end

  # For each live claim, whether its live machine's organization is closed: nil
  # for a claim no live machine made.
  defp machines_closed(node_id, told) do
    Repo.all(
      from(claim in of_tenant(NodeClaim, told),
        left_join: machine in Subject,
        on: machine.id == claim.machine_id and is_nil(machine.removed_at),
        left_join: org in Network,
        on: org.id == machine.organization_id,
        where: claim.node_id == ^node_id and is_nil(claim.ended_at),
        select:
          fragment("CASE WHEN ? IS NULL THEN NULL ELSE ? IS NOT NULL END", org.id, org.closed_at)
      )
    )
  end

  # Its own places, and not a link's: a device is in the organization it is
  # exported to for as long as the link stands, and is served from its own.
  defp every_place_closed?(node_id, told) do
    closed =
      Repo.all(
        from(grant in NodeGrant,
          join: org in ^of_tenant(Network, told),
          on: org.id == grant.organization_id,
          where: grant.node_id == ^node_id and grant.status == :active,
          where: is_nil(grant.link_id),
          select: not is_nil(org.closed_at)
        )
      )

    closed != [] and Enum.all?(closed)
  end

  defp of_tenant(records, :every_tenant), do: from(record in records)

  defp of_tenant(records, tenant_id) do
    from(record in records,
      where: fragment("? IS NOT DISTINCT FROM ?", record.tenant_id, type(^tenant_id, :binary_id))
    )
  end

  @doc """
  The organizations a revoke of this node must lock — the seed `S`
  `Sixnet.Overlay.Nodes.revoke/3` uses and `Sixnet.Overlay.Revocation`
  mirrors so a runtime revocation serializes identically.

  The orgs of the node's existing grants, **plus** the orgs of its durable
  enrollment binding (`Sixnet.Overlay.Enrollments.organization_ids_for_node/1`,
  any state), de-duplicated. Read best-effort — outside any lock — because it is
  only the *seed*: `revoke/3` re-reads under `node_events`. If the set grew,
  it aborts without appending and retries the whole transaction, at most three
  attempts. A nested caller receives `{:revocation_orgs_changed, node_id}` and
  must roll back its owner transaction; its locks cannot be released here.
  No additional org lock is ever acquired beneath the node lock.
  """
  @spec revocation_org_ids(Ecto.UUID.t()) :: [Ecto.UUID.t()]
  def revocation_org_ids(node_id) do
    grant_org_ids =
      Repo.all(
        from(grant in NodeGrant,
          where: grant.node_id == ^node_id,
          distinct: true,
          select: grant.organization_id
        )
      )

    Enum.uniq(grant_org_ids ++ Enrollments.organization_ids_for_node(node_id))
  end

  @doc """
  Whether this node has a place in this organization — `:ok`, or
  `{:error, :node_not_in_organization}`.

  A node carries no `organization_id` (design §3), so this is the only way to
  ask which tenants may take a decision about it, and it is what
  `Sixnet.Overlay.revoke_node/4` asks before it authorizes one.

  The grant ROW, not an active one: a node whose grant here was deactivated
  last month is still a node this organization has been carrying, and the
  address it spent is still spent (slots are never recycled). Refusing the
  revocation of a node whose grant has already ended would leave the one
  organization that knows about it unable to say so.
  """
  @spec granted_in(Node.t(), Network.ref()) :: :ok | {:error, :node_not_in_organization}
  def granted_in(%Node{id: node_id}, %{id: org_id}) do
    in_org? =
      Repo.exists?(
        from(grant in NodeGrant,
          where: grant.node_id == ^node_id,
          where: grant.organization_id == ^org_id
        )
      )

    if in_org?, do: :ok, else: {:error, :node_not_in_organization}
  end

  @doc """
  Whether this organization may revoke this node — `:ok`, or
  `{:error, :node_not_in_organization}`.

  The **union** of two bindings, and it supplements `granted_in/2` rather than
  replacing it: a node is revocable in an organization if it holds a grant row
  there **or** it has a durable enrollment binding there
  (`Sixnet.Overlay.Enrollments.organization_ids_for_node/1`, any state).

  Both halves are load-bearing. A grant row with no enrollment in the org is a
  laptop granted a second address through `Sixnet.Overlay.grant_address/3` —
  the first half keeps it revocable there. An enrollment binding with no grant
  row is a node the head registered whose grant is still queued on
  `Sixnet.Overlay.GrantWorker`, or one whose enrollment was compromised in
  the pending window (terminal, but the binding is kept) — the second half is
  what makes such a node revocable at all, so the queued grant is neutralised
  (`ensure/4` rechecks status under `node_events` and declines `:obsolete`)
  rather than stranded.

  This is what `Sixnet.Overlay.revoke_node/4` asks before it authorizes a
  revocation.

  The organization's tenant must also have claimed the node, now or once. The
  platform's gateway holds an address in every organization and is nobody's
  there to revoke.
  """
  @spec revocable_in(Node.t(), Network.ref()) :: :ok | {:error, :node_not_in_organization}
  def revocable_in(%Node{id: node_id} = node, %{id: org_id} = organization) do
    placed? =
      granted_in(node, organization) == :ok or
        org_id in Enrollments.organization_ids_for_node(node_id)

    if placed? and NodeClaims.ever?(node_id, NodeClaims.tenant_of(org_id)),
      do: :ok,
      else: {:error, :node_not_in_organization}
  end

  @doc """
  The machine's nodes that are still on the network — `status: :active`.

  What `Sixnet.Overlay.enroll_machine/3` asks before it mints: two live
  nodes for one machine is a mistake, not a feature, and the second one is
  usually a re-enrolment of a host whose old identity nobody ended. Ordered by
  insertion so a refusal names them in the order they joined.

  A `:revoked` node is not one of these. Revocation is terminal and the row
  stays for the record, so a machine coming back after a decommission finds
  nothing in its way.
  """
  @spec active_for_machine(Ecto.UUID.t()) :: [Node.t()]
  def active_for_machine(machine_id), do: NodeClaims.active_nodes(:machine_id, machine_id)

  @doc """
  The person's nodes that are still on the network — `status: :active`.

  What `Sixnet.Overlay.UserGrants.reconcile/1` walks: every machine a
  person has enrolled from and not had revoked holds a grant in each of the
  person's live memberships. Ordered by insertion, as `active_for_machine/1`
  is.
  """
  @spec active_for_user(Ecto.UUID.t()) :: [Node.t()]
  def active_for_user(user_id), do: NodeClaims.active_nodes(:user_id, user_id)

  @doc """
  The sprite name of a case node's runtime, or `nil`.

  A case node is owned by an `AgentRun` (`case_runtime_id`), and a build's
  sprite name lives on that run. Gateway, machine and user nodes carry no
  `case_runtime_id` and no sprite, so they answer `nil` — as does a case node
  whose run has no `sprite_name` recorded. The gateway lease path reads this to
  decide whether to wake a paused sprite before dialling it (spike finding,
  §16): a case node's sandbox pauses on idle and does not wake on overlay
  traffic.
  """
  @spec sprite_name_for_node(Node.t()) :: String.t() | nil
  def sprite_name_for_node(%Node{case_runtime_id: nil}), do: nil

  def sprite_name_for_node(%Node{case_runtime_id: run_id}) do
    Repo.one(from(run in Subject, where: run.id == ^run_id, select: run.label))
  end

  defp grants_of(node_id) do
    Repo.all(
      from(grant in NodeGrant,
        where: grant.node_id == ^node_id,
        order_by: [asc: grant.organization_id]
      )
    )
  end

  defp deactivate_grants(actor, grants, reason, opts) do
    Enum.reduce_while(grants, :ok, fn grant, :ok ->
      case Grants.deactivate(actor, grant, reason, opts) do
        {:ok, _grant} -> {:cont, :ok}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end

  # The render is queued in the SAME transaction as the fact that owes it —
  # see `Sixnet.Overlay.RenderWorker.enqueue/1`. This node and no other:
  # its own stream is what carries the `head_node_id` its World is keyed by
  # and the revocation that ends it, and every cascade a revocation sets off
  # queues its own from the stream it lands on.
  #
  # `told` is the tenant to announce it to. What one tenant does about its own
  # claim is not news to another; everything else is, to all of them.
  defp append(actor, node_id, events, told \\ :every_tenant) do
    AfterCommit.transact(fn ->
      with {:ok, _appended, node} <-
             Ledger.append_now_projected(Repo, NodeEvent.ledger_spec(), node_id, actor, events),
           {:ok, _renders} <- RenderWorker.enqueue([node_id]) do
        ResourceChanges.node_changed(node_id, told)
        {:ok, node}
      end
    end)
  end

  @doc false
  # The projection AND the rebuild. Folds the whole stream and writes the five
  # tables it describes, so a projection row is always a cache of its stream
  # and never an independent opinion.
  @spec project(Ecto.Repo.t(), Ecto.UUID.t()) :: {:ok, Node.t()} | {:error, term()}
  def project(repo, node_id) do
    state =
      NodeEvent.ledger_spec()
      |> Ledger.stream(node_id, repo)
      |> NodeReducer.reduce()

    with {:ok, node} <- upsert_node(repo, node_id, state),
         :ok <- replace_keys(repo, node_id, state.keys),
         :ok <- replace_tokens(repo, node_id, state.runtime_tokens),
         :ok <- replace_claims(repo, node_id, state.claims),
         :ok <- DerpRevocations.project(repo, node_id, state.keys) do
      {:ok, node}
    end
  end

  defp upsert_node(repo, node_id, state) do
    attrs = %{
      name: state.name,
      head_node_id: state.head_node_id,
      node_credential_hash: state.node_credential_hash,
      status: state.status,
      version: state.version,
      last_update_failure: state.last_update_failure,
      machine_id: state.machine_id,
      user_id: state.user_id,
      case_runtime_id: state.case_runtime_id
    }

    # An empty stream folds to `name: nil, status: nil`, and `Node.changeset`
    # requires both — so rebuilding a subject that has no events is
    # `{:error, changeset}` by design. A node with nothing said about it is not
    # a node with default columns.
    node = repo.get(Node, node_id) || %Node{id: node_id}
    changeset = Node.changeset(node, attrs)

    if head_node_id_on_record?(repo, node_id, changeset) do
      {:error, Node.head_node_id_on_record(changeset)}
    else
      repo.insert_or_update(changeset)
    end
  end

  # A head node id is one node's: the unique index says so. One that another
  # node has is answered before this node's row is written, so a node that is
  # to move to it does not wait for the node that has it, whatever is being
  # written about that one. The answer is what was committed when it was read:
  # an id the other node is just moving away from is still that node's. Two
  # nodes that ask at one moment for an id nobody has meet at the index, where
  # the second waits for the first.
  #
  # Read only where the id changes. A row that keeps its id has it already.
  defp head_node_id_on_record?(repo, node_id, %Ecto.Changeset{
         valid?: true,
         changes: %{head_node_id: head_node_id}
       })
       when is_binary(head_node_id) do
    repo.exists?(
      from(node in Node, where: node.head_node_id == ^head_node_id and node.id != ^node_id)
    )
  end

  defp head_node_id_on_record?(_repo, _node_id, _changeset), do: false

  # Rewritten wholesale rather than diffed: the stream is the truth, the rows
  # are the cache, and deleting a cache is not a mutation of a fact. The
  # EXCLUDE constraint is not deferrable, so the delete must precede the insert.
  #
  # A node key is one node's, once: the unique index says so. A key that is on
  # record already is answered before anything here is written, so a node that
  # asks for a key another node has does not wait for that node, whatever is
  # being written about it. Only two nodes that ask at one moment for a key
  # nobody has had meet at the index, where the second waits for the first.
  #
  # That holds beside a transaction of any kind that writes a node's keys. It
  # took that node's stream lock first, so every key it writes again was
  # committed before it wrote, and is found here.
  defp replace_keys(repo, node_id, intervals) do
    case on_record(repo, node_id, intervals) do
      nil -> rewrite_keys(repo, node_id, intervals)
      interval -> {:error, NodeKey.on_record(Map.put(interval, :node_id, node_id))}
    end
  end

  # The interval whose key is on record already, another node's or an earlier
  # one of this node's own. Both are answered here, after the one read, so that
  # neither the answer nor the queries made for it say whose the key is.
  defp on_record(repo, node_id, intervals) do
    keys = Enum.map(intervals, & &1.node_key)

    others =
      repo.all(
        from(key in NodeKey,
          where: key.node_key in ^keys and key.node_id != ^node_id,
          select: key.node_key
        )
      )

    taken = others ++ (keys -- Enum.uniq(keys))

    Enum.find(intervals, &(&1.node_key in taken))
  end

  defp rewrite_keys(repo, node_id, intervals) do
    repo.delete_all(from(key in NodeKey, where: key.node_id == ^node_id))

    Enum.reduce_while(intervals, :ok, fn interval, :ok ->
      %NodeKey{}
      |> NodeKey.changeset(Map.put(interval, :node_id, node_id))
      |> repo.insert()
      |> case do
        {:ok, _key} -> {:cont, :ok}
        {:error, changeset} -> {:halt, {:error, changeset}}
      end
    end)
  end

  # Reconciled by id, as tokens are below and for the same reason. Ended ones
  # first: the index allows one live claim per tenant, and a claim that ended
  # frees the place the next one takes.
  defp replace_claims(repo, node_id, claims) do
    named = Enum.map(claims, & &1.id)

    repo.delete_all(
      from(claim in NodeClaim, where: claim.node_id == ^node_id and claim.id not in ^named)
    )

    claims
    |> Enum.sort_by(&is_nil(&1.ended_at))
    |> Enum.reduce_while(:ok, fn claim, :ok ->
      %NodeClaim{}
      |> NodeClaim.changeset(Map.put(claim, :node_id, node_id))
      |> repo.insert(
        on_conflict: {:replace_all_except, [:id, :inserted_at]},
        conflict_target: :id
      )
      |> case do
        {:ok, _claim} -> {:cont, :ok}
        {:error, changeset} -> {:halt, {:error, changeset}}
      end
    end)
  end

  # Reconciled against the stream rather than rewritten wholesale, and that is
  # the difference between the tokens and the key intervals: a key interval has
  # no identity of its own, and a token has one the stream chose. `jti` comes
  # off `token_issued`'s payload and is never generated here, so the same
  # token is the same row across every reprojection — an id S3's ingress and
  # any later audit trail may reference, rather than one that changes every
  # time an unrelated event lands on this node.
  #
  # So: upsert on `jti`, and delete only what the stream has stopped naming.
  defp replace_tokens(repo, node_id, tokens) do
    named = Enum.map(tokens, & &1.jti)

    repo.delete_all(
      from(token in RuntimeToken, where: token.node_id == ^node_id and token.jti not in ^named)
    )

    Enum.reduce_while(tokens, :ok, fn token, :ok ->
      %RuntimeToken{}
      |> RuntimeToken.changeset(Map.put(token, :node_id, node_id))
      |> repo.insert(
        on_conflict:
          {:replace, [:enrollment_id, :case_runtime_id, :issued_at, :revoked_at, :updated_at]},
        conflict_target: :jti
      )
      |> case do
        {:ok, _token} -> {:cont, :ok}
        {:error, changeset} -> {:halt, {:error, changeset}}
      end
    end)
  end
end
