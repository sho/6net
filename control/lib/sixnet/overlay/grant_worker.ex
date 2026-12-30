defmodule Sixnet.Overlay.GrantWorker do
  @moduledoc """
  Grants a freshly-registered node its place in the enrollment's organization,
  off the head's synchronous register path.

  `Sixnet.Overlay.EnrollmentFlow.register/1`'s first-registration arm enrolls
  the node, records the `registered` binding and enqueues one of these — inside
  the head's own open transaction, so the job is a transactional outbox: it
  commits with the registration or rolls back with it, and a grant owed by a
  registration that committed is never lost to a process that died. The head's
  answer no longer waits on the host-index allocation, the DNS-label mint and
  design §8's platform-edge derivation that a grant carries; those happen here,
  and the World-producing render they enqueue happens after them.

  ## Idempotent, and safe to race a revoke

  The work is `Sixnet.Overlay.Grants.ensure/4`, not `grant/3`: a retry on a
  node already granted is `{:ok, grant}` and appends nothing, and a node revoked
  out from under the job is `{:error, :obsolete}` — a job that is DONE, not one
  that failed, so it maps to `:ok` and consumes no retry. Only a genuine error
  (`:host_space_exhausted`, a changeset) returns
  `{:error, reason}` for Oban to retry; a run that exhausts `max_attempts`
  discards visibly through Oban's own telemetry rather than looping.

  A node — or its organization — whose row is gone by the time the job runs is
  `:obsolete` too: the registration it was owed for rolled back, or the row was
  deleted, and there is nothing left to grant.

  ## A person's node is granted only where the person still is

  The job is owed by a registration, and it may run after the person has left
  the organization it names. A machine's removal revokes its node, which is
  `:obsolete` above; a person removed from one organization keeps their node in
  the others, so the node says nothing. Their grant therefore goes through
  `Sixnet.Overlay.UserGrants.ensure_member_grant/4`, which reads the membership
  under the lock its removal takes. No live membership is `:obsolete` too, and so
  is a device that waits for approval there (`Sixnet.Overlay.DeviceApproval`). One
  its person keeps out has no place made either (`Sixnet.Overlay.PlaceAbsence`):
  the job is done, and that it would have had one is written down.

  ## Whose node it is, there

  A node may be several tenants', and the job is one tenant's. The owner is read
  for the job's organization (`Sixnet.Overlay.NodeClaims`), and a tenant that
  let go of the node before the job ran is `:obsolete`, however live the node is
  elsewhere.

  A tenant has one claim on a node, whichever of its networks it is by. A
  machine or a runtime is of one network, so a job for another network gives
  its node nothing: that is `:obsolete` too.

  ## No enrollment lock

  `ensure/4` takes `node_grant_events → reach_grant_events → node_events`, after
  the person's own lock where the node is a person's, and no enrollment lock.
  That lock is org-wide (`enrollment_events.org_seq`) and `register/1` holds it,
  so a worker holding it through grant work would block every OTHER
  enrollment's register callback — the exact contention this defer removes. The
  node-subject lock is what serializes the job against a revoke.

  ## Unique per node and organization, not per attempt

  Unique across `:available`, `:scheduled` and `:retryable` keyed on
  `:node_id` and `:organization_id`: a rebind that arrives before the first
  grant lands does not enqueue a second job for the same place. A person's
  node is granted in every organization the person belongs to that has a
  placed gateway, never the platform organization, home first by convention
  (jobs run concurrently), and that is one job per organization rather than
  one job that silently stood for all of them.

  ## At a reopen

  A closed network gives no new node a place, so a job that comes due there is
  cancelled. `Sixnet.Overlay.Roster.reopen_network/1` gives each machine and
  runtime registered there its place, if it has none: it asks `owed/1` which
  they are and queues a job for each with `enqueue_owed/1`, in its transaction.

  Those jobs are not joined to one that is waiting already. The waiting one may
  start before the reopen commits, read the network as closed and be cancelled.
  The reopen's own can be started by nobody before the commit, so it reads the
  network as open. Where both run, the second finds the place there and, while it
  is active, writes nothing.

  A job reads whether the network is open with no lock, so jobs that are running
  do not hold off a close. It waits, as any writer of the network does, for a
  grant that is being written when it asks for the network's ledger locks.
  """

  use Oban.Worker,
    queue: :overlay,
    max_attempts: 5,
    unique: [
      period: :infinity,
      fields: [:worker, :args],
      keys: [:node_id, :organization_id],
      states: [:available, :scheduled, :retryable]
    ]

  import Ecto.Query

  alias Sixnet.Overlay.Network
  alias Sixnet.Actor
  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Overlay.EnrollmentEvent
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaim
  alias Sixnet.Overlay.NodeClaims
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.UserGrants
  alias Sixnet.Repo
  alias Sixnet.Subjects
  alias Sixnet.Subjects.Subject

  @telemetry [:sixnet, :overlay, :grant]

  # Jobs in one statement: a statement takes 65,535 parameters.
  @insert_batch 500

  @doc """
  Enqueues the grant a first registration owes, inside the caller's transaction.

  A transactional outbox, exactly like `Sixnet.Overlay.RenderWorker.enqueue/1`:
  call it in the SAME transaction as the `registered` append it follows
  (`Sixnet.Overlay.EnrollmentFlow.register/1` opens it and `bind/2` runs
  within it), never after the commit. An insert failure is propagated so it
  rolls the registration back rather than leaving a node the head committed with
  no grant owed.

  `registered_event_id` is the enrollment's `registered` event, carried through
  the job's args and stamped as the `granted`'s causation in `Grants.ensure/4`.
  """
  @spec enqueue(Ecto.UUID.t(), Ecto.UUID.t(), Ecto.UUID.t()) ::
          {:ok, Oban.Job.t()} | {:error, Ecto.Changeset.t()}
  def enqueue(node_id, org_id, registered_event_id) do
    %{
      node_id: node_id,
      organization_id: org_id,
      registered_event_id: registered_event_id
    }
    |> new()
    |> Oban.insert()
  end

  @typedoc "A place a machine's or a runtime's registration is owed and has not got."
  @type owed :: %{
          network: Network.t(),
          node_id: Ecto.UUID.t(),
          name: String.t(),
          registered_event_id: Ecto.UUID.t()
        }

  @doc """
  The machines' and runtimes' nodes that are registered in an open network, or
  in this one, and have no place there. Reads only.

  The node is live, and its tenant has it by the enrolment that registered it
  there. A place that has ended is a place: whoever ended it decides whether it
  comes back. A person's node is not here. Its places follow the person's
  memberships (`Sixnet.Overlay.UserGrants.reconcile/1`).

  A node that registered a moment ago is here until its job has run.
  """
  @spec owed(Ecto.UUID.t() | :all) :: [owed()]
  def owed(network_id \\ :all) do
    which = if network_id == :all, do: true, else: dynamic([e], e.organization_id == ^network_id)

    from(enrollment in Enrollment,
      join: network in Network,
      on: network.id == enrollment.organization_id and is_nil(network.closed_at),
      join: claim in NodeClaim,
      on:
        claim.enrollment_id == enrollment.id and is_nil(claim.ended_at) and
          fragment("? IS NOT DISTINCT FROM ?", claim.tenant_id, network.tenant_id),
      join: node in Node,
      on: node.id == claim.node_id and node.status == :active,
      join: event in EnrollmentEvent,
      on:
        event.enrollment_id == enrollment.id and event.organization_id == network.id and
          event.kind == "registered",
      left_join: place in NodeGrant,
      on: place.node_id == node.id and place.organization_id == network.id,
      where: ^which,
      where: enrollment.state in [:registered, :exchanged] and is_nil(enrollment.user_id),
      where: is_nil(place.id),
      # A device that registers again has one event more. The first is the one
      # the place is owed for.
      distinct: enrollment.id,
      order_by: event.seq,
      select: %{
        network: network,
        node_id: node.id,
        name: claim.name,
        registered_event_id: event.id
      }
    )
    |> Repo.all()
  end

  @doc """
  Queues the grant of each of these, in the caller's transaction where it has
  one, whether or not one is waiting already ("At a reopen" in the moduledoc).
  """
  @spec enqueue_owed([owed()]) :: {:ok, [Oban.Job.t()]}
  def enqueue_owed(owed) do
    jobs =
      for batch <- Enum.chunk_every(owed, @insert_batch),
          job <- batch |> Enum.map(&owed_job/1) |> Oban.insert_all(),
          do: job

    {:ok, jobs}
  end

  defp owed_job(%{network: network, node_id: node_id, registered_event_id: event_id}) do
    new(
      %{node_id: node_id, organization_id: network.id, registered_event_id: event_id},
      unique: false
    )
  end

  @doc """
  Grants the node named in `args`, and reports what it came to.

  `:ok` whenever the node is granted or the grant is already there, and `:ok`
  for an `:obsolete` one — a node revoked or gone, a person removed from the
  organization, or a node that is another network's machine now, since the job
  was enqueued — which is a job that is done rather than one that failed. A
  closed organization gives no new node a place: `{:cancel, :organization_closed}`, and no
  telemetry. Any other error returns
  `{:error, reason}` so Oban retries. The `#{inspect(@telemetry)}` telemetry
  event names the outcome: `:granted`, `:obsolete`, `:absent` for a device its
  person keeps out, or the failing reason.
  """
  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"node_id" => node_id, "organization_id" => org_id} = args}) do
    with :ok <- Network.check_open(org_id), do: grant(node_id, org_id, args)
  end

  defp grant(node_id, org_id, args) do
    started = System.monotonic_time(:millisecond)
    result = ensure(node_id, org_id, args["registered_event_id"])

    :telemetry.execute(
      @telemetry,
      %{duration_ms: System.monotonic_time(:millisecond) - started},
      %{node_id: node_id, outcome: outcome(result)}
    )

    case result do
      {:ok, _grant} -> :ok
      {:error, :obsolete} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # A node or an organization gone by the time the job runs is `:obsolete`: the
  # registration this was owed for rolled back, or the row was deleted, and
  # there is nothing left to grant. `ensure/4` answers `:obsolete` for a revoked
  # node under the same name, so the worker treats "gone" and "revoked" alike.
  defp ensure(node_id, org_id, registered_event_id) do
    with %Node{} = node <- Repo.get(Node, node_id),
         %{id: _} = organization <- Repo.get(Network, org_id) do
      actor = Actor.system(:overlay_head, network_id: organization.id)

      node
      |> NodeClaims.seen_in(organization.id)
      |> place(actor, organization, causation_id: registered_event_id)
    else
      nil -> {:error, :obsolete}
    end
  end

  # The tenant let go of the node since: the node may well be another's still.
  defp place(%Node{status: :revoked}, _actor, _organization, _opts), do: {:error, :obsolete}

  # `ensure/4` asks again under its locks that the node is this owner's, and a
  # machine or a runtime never moves to another network, so what is read here
  # holds there.
  defp place(%Node{user_id: nil} = node, actor, %{id: org_id} = organization, opts) do
    owner_id = node.machine_id || node.case_runtime_id

    case Subjects.get(owner_id) do
      %Subject{organization_id: ^org_id} ->
        Grants.ensure(actor, node, organization, Keyword.put(opts, :owner_id, owner_id))

      _another_networks ->
        {:error, :obsolete}
    end
  end

  defp place(%Node{} = node, actor, organization, opts),
    do: UserGrants.ensure_member_grant(actor, node, organization, opts)

  defp outcome({:ok, :absent}), do: :absent
  defp outcome({:ok, _grant}), do: :granted
  defp outcome({:error, :obsolete}), do: :obsolete
  defp outcome({:error, reason}) when is_atom(reason), do: reason
  defp outcome({:error, _changeset}), do: :error
end
