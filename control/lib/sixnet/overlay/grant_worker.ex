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
  under the lock its removal takes. No live membership is `:obsolete` too.

  ## Whose node it is, there

  A node may be several tenants', and the job is one tenant's. The owner is read
  for the job's organization (`Sixnet.Overlay.NodeClaims`), and a tenant that
  let go of the node before the job ran is `:obsolete`, however live the node is
  elsewhere.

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

  alias Sixnet.Overlay.Network
  alias Sixnet.Actor
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaims
  alias Sixnet.Overlay.UserGrants
  alias Sixnet.Repo

  @telemetry [:sixnet, :overlay, :grant]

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

  @doc """
  Grants the node named in `args`, and reports what it came to.

  `:ok` whenever the node is granted or the grant is already there, and `:ok`
  for an `:obsolete` one — a node revoked or gone, or a person removed from the
  organization, since the job was enqueued — which is a job that is done rather
  than one that failed. A closed organization
  gives no new node a place: `{:cancel, :organization_closed}`, and no
  telemetry. Any other error returns
  `{:error, reason}` so Oban retries. The `#{inspect(@telemetry)}` telemetry
  event names the outcome: `:granted`, `:obsolete`, or the failing reason.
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

  defp place(%Node{user_id: nil} = node, actor, organization, opts) do
    owner_id = node.machine_id || node.case_runtime_id
    Grants.ensure(actor, node, organization, Keyword.put(opts, :owner_id, owner_id))
  end

  defp place(%Node{} = node, actor, organization, opts),
    do: UserGrants.ensure_member_grant(actor, node, organization, opts)

  defp outcome({:ok, _grant}), do: :granted
  defp outcome({:error, :obsolete}), do: :obsolete
  defp outcome({:error, reason}) when is_atom(reason), do: reason
  defp outcome({:error, _changeset}), do: :error
end
