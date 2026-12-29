defmodule Sixnet.Overlay.ReachGrants do
  @moduledoc """
  One persisted row per rendered source→service path.

  **Every edge the renderer draws comes from this table and nowhere else — no
  implicit edges, ever.** It is not the only table the renderer reads: it also
  reads `node_grants` for the two addresses an edge runs between, and
  `node_services` for the port, and it renders a service only while that
  service's status is `approved`. What no other table may do is *add a path*.

  Four invariants make that safe, and they are load-bearing:

    1. Default deny between all nodes.
    2. One persisted grant for every rendered source→service path.
    3. Every grant has a basis, a causation and an expiry.
    4. Upstream revocation withdraws the grant **synchronously, in the same
       transaction**: the revoking ledger's projection appends `revoked` here
       before it commits.

  And a fifth that is not this module's to keep but is why the other four are
  survivable: the destination performs live application authorization as a
  second boundary. A stale filter during a fan-out delay costs reachability,
  not access.

  ## The only writer

  Every entry point appends to `reach_grant_events` and lets the ledger's
  projection write the row. Nothing here updates a projection column directly:
  a repair is `mix ledger.rebuild --ledger overlay_reach_grants`, never an
  `UPDATE`.

  ## A Sites computer and a runner's door are the gateway's alone

  A path to a `site_runtime` or `vmrunner` service is the platform's own,
  `platform_default`, from the gateway of the service's organization. Every
  entry point here refuses any other with `{:error, :gateway_only}`.

  ## Whose organization

  The organization is the **service's**, read here rather than taken from the
  caller: a path's tenant is the tenant the listener was declared in, and a
  caller that could name a different one would put a row in a stream the
  renderer never folds.
  """

  import Ecto.Query

  alias Sixnet.Actor
  alias Sixnet.Ledger
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Kinds
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.ReachGrant
  alias Sixnet.Overlay.ReachGrantEvent
  alias Sixnet.Overlay.ReachGrantReducer
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Overlay.ResourceChanges
  alias Sixnet.AfterCommit
  alias Sixnet.Repo

  @doc """
  Opens a path from a node to a declared service.

  `attrs` names the `:grantee_node_id`, the `:service_id`, the `:basis` that
  decided it and — for every basis but `ReachGrant.unbounded_bases/0` — the
  `:expires_at` it dies at. `:basis_ref` points at the row the basis names.

  An unbounded basis is `{:error, :basis_not_grantable}`, before anything is
  read. A path with no expiry is the platform's to open, through
  `grant_default/4` and `grant_same_owner/4`, which derive the basis from the
  fact that earns it; a caller naming one here would open a path that never
  dies on nobody's say-so.

  The organization is the service's. A `:service_id` that names nothing is
  `{:error, :unknown_service}`, and one naming a `removed` service is
  `{:error, :service_removed}`: this call has to read the service to know whose
  path it is writing, so both are answered here rather than by a foreign key
  three statements later. A `declared` service is fine — approval is what the
  renderer waits for, not what opening a path waits for.

  The grantee must be a node that is still `:active`, or the path leads from
  somewhere nobody may be: `{:error, :node_not_active}`. That refusal is this
  module's own rather than the database's, and it has to be: a deactivated
  grant keeps its ROW forever (slots are never recycled), so the composite
  foreign key below happily accepts a path whose grantee was revoked last
  month.

  The grantee must hold a grant in that organization, or there is no address to
  render the path's `src` from: `{:error, :grantee_not_in_organization}`. That
  is the composite foreign key's refusal, read here first so the caller gets a
  message rather than a constraint name — the database is still the last word.

  Neither end may be in that organization by a link: `{:error,
  :node_not_active}` if the grantee's place there, or the place of the node
  the service is on, is a link's (`neither_end_by_a_link/3`).

  And the organization must be the **scope's own**:
  `{:error, :service_not_in_organization}` otherwise. The tenant a path is
  written into comes off the service rather than off the caller, so without
  this a scope in one organization could open a path in another by naming two
  ids. `Sixnet.Overlay.grant_reach/2` reads the service and authorizes
  against *its* organization, so a caller through the door never reaches this
  refusal; it stays because this module is also reachable from the cascades,
  and a writer that trusts its caller's tenancy is a writer that has none.
  """
  @spec grant(Actor.t(), map()) :: {:ok, ReachGrant.t()} | {:error, term()}
  def grant(%Actor{network_id: scope_org_id} = actor, attrs) do
    with :ok <- grantable_basis(attrs.basis),
         {:ok, %NodeService{organization_id: org_id, node_id: host_node_id}} <-
           fetch_service(attrs.service_id),
         :ok <- service_in_organization(org_id, scope_org_id),
         :ok <- active_grantee(attrs.grantee_node_id),
         :ok <- grantee_in_organization(attrs.grantee_node_id, org_id),
         :ok <- neither_end_by_a_link(attrs.grantee_node_id, host_node_id, org_id) do
      append_granted(actor, attrs, org_id, host_node_id)
    end
  end

  # The places are asked about again under the lock, which one that changes
  # hands holds. The first asking is for a caller that goes on after the
  # refusal: this one ends its transaction.
  defp append_granted(actor, attrs, org_id, host_node_id) do
    AfterCommit.transact(fn ->
      with :ok <- Grants.lock_org(ReachGrantEvent, org_id),
           :ok <- neither_end_by_a_link(attrs.grantee_node_id, host_node_id, org_id) do
        append_new(actor, attrs, org_id)
      end
    end)
  end

  defp append_new(actor, attrs, org_id) do
    reach_grant_id = UUIDv7.generate()

    payload = %{
      "grantee_node_id" => attrs.grantee_node_id,
      "service_id" => attrs.service_id,
      "organization_id" => org_id,
      "basis" => to_string(attrs.basis),
      "basis_ref" => Map.get(attrs, :basis_ref),
      "expires_at" => expires_at(Map.get(attrs, :expires_at))
    }

    append(actor, reach_grant_id, org_id, [%{kind: "granted", payload: payload}])
  end

  @doc """
  Opens one of the platform's own paths, or reports that it is already open.

  Basis `platform_default`, no `basis_ref` and no expiry: the path names no
  decision to point at and lives exactly as long as the node's grant does
  (design §8, and `Sixnet.Overlay.ReachGrant`'s moduledoc). That is one of
  the two bases invariant 3 exempts from an expiry, and the reason there is a
  second entry point rather than an option on `grant/2`.

  **Idempotent, and that is the other reason.** `reach_grants` holds
  `UNIQUE (grantee_node_id, service_id)` — one row per path, ever — so a second
  `grant/2` for the same pair would be a rejected insert, and a rejected insert
  poisons the enclosing transaction (`rescue` is forbidden, and would be the
  wrong answer anyway). This reads the pair first, **under the reach grant
  ledger's org lock**, so two derivations racing on the same edge serialise
  rather than collide: an open path is `{:ok, :exists}` and nothing is
  appended.

  A path that exists but is **dead** is reopened on its own stream rather than
  skipped. `Sixnet.Overlay.ReachGrantReducer` says why that is not a second
  row: the aggregate IS one source→service path, and a later `granted` is that
  same path opened by a new decision. It is how a service removed and later
  re-approved gets its gateway edge back.

  `:causation_id` names the event that decided this — the enrolment's `granted`
  or the approval's `approved`. Invariant 3 wants a causation, and nothing
  derives one.

  A grantee that is not `:active` is `{:error, :node_not_active}`, exactly as
  in `grant/2`: the platform's own edges are still edges, and a revoked node
  gets none of them either. Today no caller can reach that refusal —
  `Sixnet.Overlay.Grants.derive_platform_defaults/3` checks the granted node
  itself, and the other end is the gateway, whose service stops being
  `:approved` the moment its node is revoked, so `gateway_service/1` finds
  nothing. The check is here because "which end" is the deriver's business and
  "may this node be on the network" is this module's.
  """
  @spec grant_default(term(), Ecto.UUID.t(), NodeService.t(), keyword()) ::
          {:ok, ReachGrant.t()} | {:ok, :exists} | {:error, term()}
  def grant_default(actor, grantee_node_id, %NodeService{} = service, opts \\ []) do
    grant_idempotent(
      actor,
      grantee_node_id,
      service,
      %{"basis" => "platform_default", "basis_ref" => nil, "expires_at" => nil},
      opts
    )
  end

  @doc """
  Opens — or re-opens, or leaves alone — the expiring path a case runtime earns
  from its organization's egress selection.

  Basis `org_egress_selection`, `basis_ref` the selected service, and an
  `:expires_at` the caller must give: this is the derivation design §8 names,
  *"org selects a relay + a case runtime starts → an expiring `case → egress
  service` grant"*, and invariant 3 makes the expiry mandatory for every basis
  but the platform's own. `:causation_id` names the `org_egress_events`
  `service_selected` event that implied it — the causation the same invariant
  requires, and the thing an operator reads to see *why* the path exists.

  **Idempotent, on the same reasoning as `grant_default/4`** and through the
  same core: a re-derive on a runtime restart finds the live path and appends
  nothing (`{:ok, :exists}`), a path left dead by an earlier
  `withdraw_for_runtime_end` is re-opened on its own stream, and a first
  derivation opens a new one. The read happens under the reach-grant ledger's
  org lock so two derivations racing on one edge serialise rather than collide
  on `UNIQUE (grantee_node_id, service_id)`.
  """
  @spec grant_egress_selection(term(), Ecto.UUID.t(), NodeService.t(), keyword()) ::
          {:ok, ReachGrant.t()} | {:ok, :exists} | {:error, term()}
  def grant_egress_selection(actor, grantee_node_id, %NodeService{} = service, opts) do
    expires_at = Keyword.fetch!(opts, :expires_at)

    grant_idempotent(
      actor,
      grantee_node_id,
      service,
      %{
        "basis" => "org_egress_selection",
        "basis_ref" => service.id,
        "expires_at" => expires_at
      },
      Keyword.take(opts, [:causation_id])
    )
  end

  @doc """
  Opens — or re-opens, or leaves alone — a path from one of a person's machines
  to an `ssh` service on another of theirs.

  Basis `same_owner`, `basis_ref` the owner's user id, and no expiry: the path
  is bounded by both machines' grants and the service, each of which withdraws
  it in its own transaction (`Sixnet.Overlay.ReachGrant`'s moduledoc).
  `opts` must carry `:owner_id`, which this does not read off the rows: who
  owns what is the deriver's question (`Sixnet.Overlay.OwnerReach`), asked
  before it gets here, and a writer that re-derived it would be a second copy
  of the rule. `:causation_id` names the `approved` or `granted` that made the
  path derivable.

  **Idempotent, on the same reasoning as `grant_default/4`** and through the
  same core: an open unbounded path is `{:ok, :exists}` and appends nothing, an
  open expiring one (an `explicit` Allow) becomes this unbounded one, a dead
  one is reopened on its own stream, and a first derivation opens a new one.
  """
  @spec grant_same_owner(term(), Ecto.UUID.t(), NodeService.t(), keyword()) ::
          {:ok, ReachGrant.t()} | {:ok, :exists} | {:error, term()}
  def grant_same_owner(actor, grantee_node_id, %NodeService{} = service, opts) do
    owner_id = Keyword.fetch!(opts, :owner_id)

    grant_idempotent(
      actor,
      grantee_node_id,
      service,
      %{"basis" => "same_owner", "basis_ref" => owner_id, "expires_at" => nil},
      Keyword.take(opts, [:causation_id])
    )
  end

  @doc """
  Opens — or re-opens, or leaves alone — a path from one of a person's machines
  to the `ssh` or `desk` of an organisation machine they operate.

  Basis `machine_operator`, `basis_ref` the `machine#operator` relation, and no
  expiry: the path is bounded by that relation, which withdraws it in its own
  transaction (`Sixnet.Relations.withdraw/3`), and by the grants and the
  service as `same_owner` is. `opts` must carry `:relation_id`; who operates
  what is the deriver's question (`Sixnet.Overlay.OperatorReach`), asked
  before it gets here. `:causation_id` names the event that made the path
  derivable.

  **Idempotent, on the same reasoning as `grant_default/4`** and through the
  same core.
  """
  @spec grant_machine_operator(term(), Ecto.UUID.t(), NodeService.t(), keyword()) ::
          {:ok, ReachGrant.t()} | {:ok, :exists} | {:error, term()}
  def grant_machine_operator(actor, grantee_node_id, %NodeService{} = service, opts) do
    relation_id = Keyword.fetch!(opts, :relation_id)

    grant_idempotent(
      actor,
      grantee_node_id,
      service,
      %{"basis" => "machine_operator", "basis_ref" => relation_id, "expires_at" => nil},
      Keyword.take(opts, [:causation_id])
    )
  end

  @doc """
  Opens — or re-opens, or leaves alone — a path a person allowed from one
  machine to a service: basis `explicit`, no `basis_ref`, and the expiry the
  person picked, which invariant 3 requires. Idempotent through the same core
  as `grant_default/4`: a live path that already lasts at least as long is
  `{:ok, :exists}` and appends nothing; a shorter live one is extended, and a
  dead one reopened, on its own stream with this expiry.
  `Sixnet.Overlay.allow_refusal/3` is the door.

  It skips `grant/2`'s tenancy checks and relies on its caller for them: the
  grantee must hold a grant in the service's organization.
  """
  @spec grant_explicit(term(), Ecto.UUID.t(), NodeService.t(), DateTime.t()) ::
          {:ok, ReachGrant.t()} | {:ok, :exists} | {:error, term()}
  def grant_explicit(actor, grantee_node_id, %NodeService{} = service, %DateTime{} = expires_at) do
    grant_idempotent(
      actor,
      grantee_node_id,
      service,
      %{"basis" => "explicit", "basis_ref" => nil, "expires_at" => expires_at},
      []
    )
  end

  # The idempotent open shared by `grant_default/4`, `grant_egress_selection/4`,
  # `grant_same_owner/4`, `grant_machine_operator/4` and `grant_explicit/4`:
  # they differ only in the basis, `basis_ref` and expiry they write, so everything else — the org lock, the read of the
  # existing path, the reopen-unless-covered and the append — is here once.
  #
  # `basis_fields`' `"expires_at"` is a `DateTime` or nil here, and written to
  # the payload as the string the reducer parses back.
  #
  # A candidate id for the path that may not exist yet. What the lock has to
  # cover is the org — every writer of this ledger takes that first — and the
  # subject key beside it is this call's own, taken again by `append/5` if the
  # read says to use a different one. Advisory transaction locks are re-entrant
  # and the org lock is held throughout, so no second writer can interleave
  # between the read and the append.
  defp grant_idempotent(
         actor,
         grantee_node_id,
         %NodeService{id: service_id, organization_id: org_id} = service,
         basis_fields,
         opts
       ) do
    AfterCommit.transact(fn ->
      candidate_id = UUIDv7.generate()

      with :ok <-
             Ledger.lock_now(ReachGrantEvent.ledger_spec(), candidate_id, Repo,
               organization_id: org_id
             ),
           :ok <- neither_end_by_a_link(grantee_node_id, service.node_id, org_id),
           :ok <- permitted_source(service, grantee_node_id, basis_fields),
           :ok <- active_grantee(grantee_node_id) do
        until = basis_fields["expires_at"]

        event = %{
          kind: "granted",
          payload:
            Map.merge(
              %{
                "grantee_node_id" => grantee_node_id,
                "service_id" => service_id,
                "organization_id" => org_id
              },
              %{basis_fields | "expires_at" => expires_at(until)}
            )
        }

        case existing_path(grantee_node_id, service_id) do
          %ReachGrant{} = path ->
            if covers?(path, until),
              do: {:ok, :exists},
              else: append(actor, path.id, org_id, [event], opts)

          nil ->
            append(actor, candidate_id, org_id, [event], opts)
        end
      end
    end)
  end

  # Whether the path as it stands already answers a decision that would open
  # it until `until` (nil: no clock). Only a live path can — the renderer's
  # rule (`Render.live?/2`): active, and unbounded or before its expiry. A path
  # active on the row but past its expiry is dead to every filter already; the
  # sweeper has simply not appended its `expired`. A live path covers the new
  # decision when it lasts at least as long: unbounded, or bounded no earlier
  # than `until`. Otherwise the new decision's `granted` goes on the same
  # stream, so a bounded path never stands in for owner reach and then lapses,
  # and a later expiry extends an earlier one.
  defp covers?(%ReachGrant{status: :active, expires_at: nil}, _until), do: true

  defp covers?(%ReachGrant{status: :active, expires_at: %DateTime{} = at}, until) do
    DateTime.after?(at, DateTime.utc_now()) and is_struct(until, DateTime) and
      not DateTime.after?(until, at)
  end

  defp covers?(%ReachGrant{}, _until), do: false

  defp existing_path(grantee_node_id, service_id) do
    Repo.get_by(ReachGrant, grantee_node_id: grantee_node_id, service_id: service_id)
  end

  @doc """
  Withdraws a path because the decision behind it was withdrawn.

  Invariant 4: a caller revoking the upstream decision calls this **inside its
  own transaction**, so the path is gone before that transaction commits and
  no window exists in which the renderer could read a path whose reason has
  already gone.
  """
  @spec revoke(term(), ReachGrant.t(), String.t()) :: {:ok, ReachGrant.t()} | {:error, term()}
  def revoke(actor, %ReachGrant{id: id, organization_id: org_id}, reason) do
    append(actor, id, org_id, [%{kind: "revoked", payload: %{"reason" => reason}}])
  end

  @doc """
  Withdraws every live path TO one service, because the service went away.

  The service half of invariant 4, and it is called from inside
  `Sixnet.Overlay.Services.remove/3`'s transaction: a removed service leaves
  no path behind for the renderer to read, in the same commit that removed it.

  Only `:active` paths are touched. A path already `revoked` or `expired` is
  already the answer, and a second terminal event would say nothing the first
  did not.
  """
  @spec revoke_for_service(term(), Ecto.UUID.t(), String.t()) ::
          {:ok, [ReachGrant.t()]} | {:error, term()}
  def revoke_for_service(actor, service_id, reason) do
    from(reach in ReachGrant,
      where: reach.service_id == ^service_id,
      where: reach.status == :active
    )
    |> Repo.all()
    |> revoke_each(actor, reason)
  end

  @doc """
  Withdraws every live path FROM one node, because the node went away.

  The grantee half of invariant 4, called from inside
  `Sixnet.Overlay.Nodes.revoke/3`'s transaction. Every organization the node
  is a grantee in, because a revoked node is revoked everywhere: each path is
  appended to in its own stream, under its own tenant.
  """
  @spec revoke_for_grantee(term(), Ecto.UUID.t(), String.t()) ::
          {:ok, [ReachGrant.t()]} | {:error, term()}
  def revoke_for_grantee(actor, node_id, reason) do
    node_id
    |> grantee_paths()
    |> Repo.all()
    |> revoke_each(actor, reason)
  end

  @doc """
  Withdraws every live path FROM one node **in one organization**, because the
  node's place in that organization went away.

  The same half of invariant 4 as `revoke_for_grantee/3`, narrowed: a
  deactivated grant is upstream of the paths the node holds in that tenant and
  of nothing else. A laptop returned to one organization keeps the addresses
  and the paths it holds in the others (design §3 — one node, two grants, both
  live).

  Called from inside `Sixnet.Overlay.Grants.deactivate/3`'s transaction, so
  that both ends of "a path needs a grant at each end" are literal: the service
  end goes with the services the grant carried, and this is the grantee end.
  """
  @spec revoke_for_grantee_in_org(term(), Ecto.UUID.t(), Ecto.UUID.t(), String.t()) ::
          {:ok, [ReachGrant.t()]} | {:error, term()}
  def revoke_for_grantee_in_org(actor, node_id, org_id, reason) do
    node_id
    |> grantee_paths()
    |> where([reach], reach.organization_id == ^org_id)
    |> Repo.all()
    |> revoke_each(actor, reason)
  end

  @doc """
  Withdraws every live `platform_default` path FROM one node in one
  organization: what a node held there as the gateway, when a move of the
  gateway takes that from it (`Sixnet.Overlay.GatewayMove`).

  Asked between the removal of its listener and the placement of the next
  gateway, so there is no gateway's listener there for one of these paths to
  be the node's own way to: that way is opened by the placement, after this.
  Paths of any other basis are other decisions' and stand.
  """
  @spec revoke_defaults_for_grantee_in_org(term(), Ecto.UUID.t(), Ecto.UUID.t(), String.t()) ::
          {:ok, [ReachGrant.t()]} | {:error, term()}
  def revoke_defaults_for_grantee_in_org(actor, node_id, org_id, reason) do
    node_id
    |> grantee_paths()
    |> where([reach], reach.organization_id == ^org_id and reach.basis == :platform_default)
    |> order_by([reach], asc: reach.inserted_at, asc: reach.id)
    |> Repo.all()
    |> revoke_each(actor, reason)
  end

  @doc """
  Withdraws every live path one decision opened — the paths carrying `basis`
  and `basis_ref` — because that decision was withdrawn.

  The decision half of invariant 4, for a basis whose referent is upstream of
  its paths and nothing else is: `Sixnet.Relations.withdraw/3` calls it
  from inside its own transaction, so the operator's route is gone in the
  commit that ended the relation. A path since re-opened by another decision
  carries that decision's basis and is left alone.
  """
  @spec revoke_for_basis(term(), atom(), Ecto.UUID.t(), String.t()) ::
          {:ok, [ReachGrant.t()]} | {:error, term()}
  def revoke_for_basis(actor, basis, basis_ref, reason) do
    from(reach in ReachGrant,
      where: reach.basis == ^basis and reach.basis_ref == ^basis_ref,
      where: reach.status == :active,
      order_by: [asc: reach.inserted_at, asc: reach.id]
    )
    |> Repo.all()
    |> revoke_each(actor, reason)
  end

  # Only `:active` paths, for the reason `revoke_for_service/3` gives: a path
  # already `revoked` or `expired` is already the answer.
  defp grantee_paths(node_id) do
    from(reach in ReachGrant,
      where: reach.grantee_node_id == ^node_id,
      where: reach.status == :active
    )
  end

  defp revoke_each(reach_grants, actor, reason) do
    Enum.reduce_while(reach_grants, {:ok, []}, fn reach, {:ok, revoked} ->
      case revoke(actor, reach, reason) do
        {:ok, reach} -> {:cont, {:ok, [reach | revoked]}}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
    |> case do
      {:ok, revoked} -> {:ok, Enum.reverse(revoked)}
      {:error, error} -> {:error, error}
    end
  end

  @doc """
  Ends a path because it reached its expiry.

  Distinct from `revoke/3` and deliberately so: an operator asking why a path
  went away gets a lapse or a withdrawal, off the row.

  Nothing in S1 calls this: it is the seam the expiry sweeper appends through,
  and the sweeper is S5's. Until it lands, `active_for_org/2`'s clock is what
  keeps a lapsed path out of a filter.
  """
  @spec expire(term(), ReachGrant.t(), String.t()) :: {:ok, ReachGrant.t()} | {:error, term()}
  def expire(actor, %ReachGrant{id: id, organization_id: org_id}, reason) do
    append(actor, id, org_id, [%{kind: "expired", payload: %{"reason" => reason}}])
  end

  @doc """
  Every live path in one organization — what S2's renderer turns into filters.

  Live is both halves: the row's status is `:active`, **and** its expiry has
  not passed. Nothing in S1 sweeps a lapsed grant into `expired`, so the clock
  is the guard that keeps one out of a filter until something does. When a
  sweeper lands, this predicate stays: a row is only as fresh as the last job
  that ran.
  """
  @spec active_for_org(Ecto.UUID.t(), DateTime.t()) :: [ReachGrant.t()]
  def active_for_org(org_id, now \\ DateTime.utc_now()) do
    Repo.all(
      from(reach in ReachGrant,
        where: reach.organization_id == ^org_id,
        where: reach.status == :active,
        where: is_nil(reach.expires_at) or reach.expires_at > ^now,
        # The id breaks the tie: every path opened by one derivation shares an
        # `inserted_at` to the microsecond, and a renderer that reads them in a
        # different order on two runs produces two world revisions for one set
        # of facts. UUIDv7 sorts by mint time, so the tiebreaker is also the
        # order they were created in.
        order_by: [asc: reach.inserted_at, asc: reach.id]
      )
    )
  end

  @doc """
  Every live path ONE node is an end of — what `Sixnet.Overlay.RenderWorker`
  turns into that node's filters.

  Both ends, because a World carries both directions (master §6, and
  `Sixnet.Overlay.Render`'s moduledoc): the paths this node holds as
  grantee, and the paths pointing at a service this node hosts. A Tailscale
  client enforces its packet filter on inbound traffic, so a node that was told
  only about the paths it may open would enforce default-deny nowhere.

  Live is both halves and the same two `active_for_org/2` applies — status and
  the clock — for the same reason: nothing sweeps a lapsed grant into `expired`
  until S5, and a row is only as fresh as the last job that ran.

  Across every open organization, because a node's document is a node's: one
  laptop in two tenants renders one World carrying both tenants' filters. A
  closed organization's paths are left out.
  """
  @spec active_for_node(Ecto.UUID.t(), DateTime.t()) :: [ReachGrant.t()]
  def active_for_node(node_id, now \\ DateTime.utc_now()) do
    hosted = from(service in NodeService, where: service.node_id == ^node_id, select: service.id)

    Repo.all(
      from(reach in ReachGrant,
        # A closed organization's paths stay active rows but render nowhere
        # (`Sixnet.Overlay.RenderWorker`, "A closed organization").
        join: org in assoc(reach, :organization),
        on: is_nil(org.closed_at),
        where: reach.grantee_node_id == ^node_id or reach.service_id in subquery(hosted),
        where: reach.status == :active,
        where: is_nil(reach.expires_at) or reach.expires_at > ^now,
        # The same tiebreak as `active_for_org/2`, for the same reason: a
        # renderer that reads one set of facts in two orders writes two
        # revisions for one state.
        order_by: [asc: reach.inserted_at, asc: reach.id]
      )
    )
  end

  # Who may hold a path to this service is its kind's `reach`
  # (`Sixnet.Overlay.Kinds`). `:closed` is a kind this release has no row
  # for: nobody, and the refusal is the one a gateway's own service gives.
  defp permitted_source(%NodeService{} = service, grantee_node_id, basis_fields) do
    case Kinds.reach(service) do
      :gateway -> its_own_gateway(service, grantee_node_id, basis_fields)
      :closed -> {:error, :gateway_only}
      _open_or_owner -> :ok
    end
  end

  defp its_own_gateway(%NodeService{organization_id: org_id}, grantee_node_id, %{
         "basis" => "platform_default"
       }) do
    case Grants.gateway_service(org_id) do
      %NodeService{node_id: ^grantee_node_id} -> :ok
      _another_or_none -> {:error, :gateway_only}
    end
  end

  defp its_own_gateway(%NodeService{}, _grantee_node_id, _basis_fields),
    do: {:error, :gateway_only}

  defp fetch_service(service_id) do
    case Repo.get(NodeService, service_id) do
      nil ->
        {:error, :unknown_service}

      %NodeService{status: :removed} ->
        {:error, :service_removed}

      %NodeService{} = service ->
        if Kinds.for_others?(service), do: {:ok, service}, else: {:error, :gateway_only}
    end
  end

  defp grantable_basis(basis) do
    if to_string(basis) in Enum.map(ReachGrant.unbounded_bases(), &to_string/1),
      do: {:error, :basis_not_grantable},
      else: :ok
  end

  defp service_in_organization(org_id, org_id), do: :ok
  defp service_in_organization(_org_id, _scope_org_id), do: {:error, :service_not_in_organization}

  # Read from the row, never from a struct the caller is holding. Revocation is
  # terminal in every organization at once, so "is this node still there" has
  # exactly one answer and it is the row's — the same rule, and the same
  # refusal atom, as `Sixnet.Overlay.Services.declare/3`.
  defp active_grantee(node_id) do
    active? =
      Repo.exists?(from(node in Node, where: node.id == ^node_id, where: node.status == :active))

    if active?, do: :ok, else: {:error, :node_not_active}
  end

  # The composite foreign key's question, asked before the append rather than
  # after it. It asks whether the grant ROW exists — exactly what the key
  # enforces — and not whether it is still active: a deactivated grant's paths
  # are withdrawn by `Sixnet.Overlay.Grants.deactivate/3`, so a pre-check
  # that disagreed with the key would refuse rows the database accepts. The
  # node's own status is a separate question, asked by `active_grantee/1`
  # above: a grant row outlives the node's place in the network.
  defp grantee_in_organization(node_id, org_id) do
    exists? =
      Repo.exists?(
        from(grant in NodeGrant,
          where: grant.node_id == ^node_id,
          where: grant.organization_id == ^org_id
        )
      )

    if exists?, do: :ok, else: {:error, :grantee_not_in_organization}
  end

  # A device that is in an organization by a link takes no service there and
  # is given no path there (docs/policy.md, "Links between organisations"):
  # what reaches it is the consumer's policy cut down to the provider's
  # export, and the link goes one way. So no path is written where either end
  # holds its place by a link: to a service on such a device, or for such a
  # device to anything. `Sixnet.Overlay.Render` draws no edge for one that is
  # already there.
  #
  # The refusal is `:node_not_active`, which is what
  # `Sixnet.Overlay.Services` answers for a service on such a device: to this
  # organization's paths it is not a node that is here.
  #
  # Every writer of this ledger passes here, the platform's included, so the
  # derivers leave these places out before they get here
  # (`Sixnet.Overlay.Grants.derive_platform_defaults/3`,
  # `Sixnet.Overlay.OwnerReach`): a refusal from here would halt a derivation
  # that has other paths to open.
  #
  # Read under this ledger's organization lock before anything is written. A
  # place changes hands under it (`Sixnet.Overlay.Grants`, "A place is its
  # device's own or a link's"), with every path it held withdrawn, so a path is
  # written before that and withdrawn by it, or is asked about after.
  defp neither_end_by_a_link(grantee_node_id, host_node_id, org_id) do
    by_a_link? =
      Repo.exists?(
        from(place in NodeGrant,
          where: place.organization_id == ^org_id,
          where: place.node_id in ^[grantee_node_id, host_node_id],
          where: not is_nil(place.link_id)
        )
      )

    if by_a_link?, do: {:error, :node_not_active}, else: :ok
  end

  # `payload` is jsonb, so the expiry is stored as the string the reducer parses
  # back. Written here rather than left to the JSON encoder so the shape a
  # rebuild reads is the shape this module chose.
  #
  # UTC only, and matched rather than converted: the reducer parses the string
  # back with `DateTime.from_iso8601/1` and asserts a zero offset, and the
  # column is `:utc_datetime_usec`. A caller holding a wall clock from
  # somewhere else has a bug, and this is where it stops.
  defp expires_at(nil), do: nil
  defp expires_at(%DateTime{time_zone: "Etc/UTC"} = at), do: DateTime.to_iso8601(at)

  # The render is queued in the SAME transaction as the fact that owes it —
  # see `Sixnet.Overlay.RenderWorker.enqueue/1`. BOTH ends, because a World
  # carries both directions: the grantee learns which packets it may send, the
  # host learns which it must admit, and a path told to one end and not the
  # other is a connection that opens and is then dropped.
  defp append(actor, reach_grant_id, org_id, events, opts \\ []) do
    AfterCommit.transact(fn ->
      with {:ok, _appended, reach} <-
             Ledger.append_now_projected(
               Repo,
               ReachGrantEvent.ledger_spec(),
               reach_grant_id,
               actor,
               events,
               Keyword.merge(opts, organization_id: org_id)
             ),
           {:ok, _renders} <- RenderWorker.enqueue(ends_of(reach)) do
        ResourceChanges.announce(org_id, "reach_grants", reach_grant_id)
        ResourceChanges.refusals_changed(org_id)
        {:ok, reach}
      end
    end)
  end

  # The service is read rather than carried: only `grant/2` and
  # `grant_default/4` are holding one, and the three withdrawals have nothing
  # but the path. A `reach_grants` row cannot name a service that does not
  # exist, so a missing one is a broken database.
  defp ends_of(%ReachGrant{grantee_node_id: grantee_node_id, service_id: service_id}) do
    host =
      Repo.one!(
        from(service in NodeService,
          where: service.id == ^service_id,
          select: service.node_id
        )
      )

    [grantee_node_id, host]
  end

  @doc false
  # The projection AND the rebuild. Folds the whole stream and writes the
  # `reach_grants` row it describes, so the row is always a cache of its stream
  # and never an independent opinion.
  #
  # The organization narrows the stream: this ledger has an org column, and a
  # fold that does not say which tenant it is folding is one schema change away
  # from folding two.
  @spec project(Ecto.Repo.t(), Ecto.UUID.t(), Ecto.UUID.t()) ::
          {:ok, ReachGrant.t()} | {:error, term()}
  def project(repo, reach_grant_id, org_id) do
    state =
      ReachGrantEvent.ledger_spec()
      |> Ledger.stream(reach_grant_id, repo, organization_id: org_id)
      |> ReachGrantReducer.reduce()

    attrs = %{
      grantee_node_id: state.grantee_node_id,
      service_id: state.service_id,
      organization_id: state.organization_id,
      status: state.status,
      basis: state.basis,
      basis_ref: state.basis_ref,
      expires_at: state.expires_at
    }

    # An empty stream folds to `basis: nil, status: nil`, and
    # `ReachGrant.changeset` requires both — so rebuilding a subject that has
    # no events is `{:error, changeset}` by design.
    reach = repo.get(ReachGrant, reach_grant_id) || %ReachGrant{id: reach_grant_id}

    reach
    |> ReachGrant.changeset(attrs)
    |> repo.insert_or_update()
  end
end
