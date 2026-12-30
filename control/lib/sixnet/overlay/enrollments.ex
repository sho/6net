defmodule Sixnet.Overlay.Enrollments do
  @moduledoc """
  The only writer of `enrollments`, and the only reader and writer of
  `enrollment_material`.

  Every entry point appends to `enrollment_events` and lets the ledger's
  projection write the row. Nothing here updates a projection column directly:
  a repair is `mix ledger.rebuild --ledger overlay_enrollments`, never an
  `UPDATE`.

  Every writer of `enrollments` takes the ledger's locks first — org, then
  subject — and reaches the row third, which is the order `Sixnet.Ledger`
  documents and every writer in this slice keeps. `issue/4` is a guarded
  update in disguise: the append is what moves the state, and the unique index
  on `preauth_key_id` is what makes "two enrollments, one key id" impossible
  rather than unlikely.

  `enrollment_material` is the one thing here that is not a projection. It
  holds secrets, it is outside every ledger, and deleting it is not a mutation
  of anything append-only — see `Sixnet.Overlay.EnrollmentMaterial`.
  """

  import Ecto.Query

  alias Sixnet.Actor
  alias Sixnet.Ledger
  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Overlay.EnrollmentEvent
  alias Sixnet.Overlay.EnrollmentMaterial
  alias Sixnet.Overlay.EnrollmentReducer
  alias Sixnet.Overlay.NodeSubject
  alias Sixnet.AfterCommit
  alias Sixnet.Repo

  # One hour, design §9. Long enough for a sandbox to retry a lost exchange
  # response, short enough that a leaked row is a spent one.
  @material_ttl_seconds 3600

  @doc """
  Mints an enrollment and returns the record the projection wrote.

  `attrs` names the subject (exactly one of `:machine_id`, `:user_id`,
  `:case_runtime_id`) and the `:nonce_hash` — the hash, never the nonce: the
  nonce itself goes to the sandbox and nowhere else. A person's enrollment may
  carry the `:machine_label` their client gave for the machine. A
  `:computer_id` is written only when the caller passes one, and only
  `Sixnet.Overlay.EnrollmentFlow.begin_for_computer/3` does: the other
  doors build their own subject maps. A person's may carry
  `:claim_expires_in`, the seconds its claim on the device is given
  (`Sixnet.Overlay.ClaimExpiry`); it is written only where one is passed.
  A machine's may carry `replace: true` and a `:reason`, which `replacement/1`
  reads once the enrollment is spent.

  The organization is the scope's. An enrollment is org-scoped even though the
  node it will bind to is not: the grant it leads to belongs to one tenant —
  which is exactly why the subject must belong to that tenant too.
  `{:error, :subject_not_in_organization}` when it does not, refused before
  anything is appended so a refusal costs no aggregate
  (`Sixnet.Overlay.NodeSubject`).
  """
  @spec mint(Actor.t(), map()) :: {:ok, Enrollment.t()} | {:error, term()}
  def mint(%Actor{network_id: org_id} = actor, attrs) do
    AfterCommit.transact(fn ->
      with :ok <- NodeSubject.lock(actor, attrs),
           :ok <- NodeSubject.in_organization(actor, attrs) do
        enrollment_id = UUIDv7.generate()

        payload =
          attrs
          |> Map.take([
            :nonce_hash,
            :machine_id,
            :user_id,
            :case_runtime_id,
            :machine_label,
            :computer_id,
            :claim_expires_in,
            :replace,
            :reason
          ])
          |> Map.new(fn {key, value} -> {to_string(key), value} end)
          |> Map.put("organization_id", org_id)

        append(actor, enrollment_id, org_id, [%{kind: "minting", payload: payload}])
      end
    end)
  end

  @doc """
  Records the pre-auth key the head minted for this enrollment.

  The head always mints (design §4), so Sixnet owns the idempotency: the
  record is written `minting`, the key is created, and this append moves it to
  `issued` with the key id under the enrollment's own lock.
  """
  @spec issue(Actor.t(), Enrollment.t(), String.t(), DateTime.t()) ::
          {:ok, Enrollment.t()} | {:error, term()}
  def issue(actor, %Enrollment{} = enrollment, preauth_key_id, expires_at) do
    AfterCommit.transact(fn ->
      with :ok <- NodeSubject.lock(actor, Map.from_struct(enrollment)),
           :ok <- NodeSubject.in_organization(actor, Map.from_struct(enrollment)) do
        append(actor, enrollment, [
          %{
            kind: "issued",
            payload: %{"preauth_key_id" => preauth_key_id, "expires_at" => expires_at}
          }
        ])
      end
    end)
  end

  @doc """
  Records the binding the head's synchronous registration callback supplied:
  the node, its public keys and the head's own node id.

  Accepted only while the enrollment is live — a terminal enrollment absorbs
  it, so a retrying head cannot rebind one that was already exchanged or
  declared compromised. The event is still recorded, because it is evidence.

  ## What a caller with a decision to make owes

  This function appends; it does not read first. S2's registration callback
  and S3's exchange do read first — they look the enrollment up by its
  pre-auth key id, compare the binding, and only then decide between
  `register/3` and `compromise/4`. That read-then-decide **must run under the
  enrollment's own lock**:

      AfterCommit.transact(fn ->
        with :ok <-
               Ledger.lock_now(EnrollmentEvent.ledger_spec(), id, Repo,
                 organization_id: org_id),
             %Enrollment{} = enrollment <- Repo.get(Enrollment, id) do
          # compare the binding, then register/3 or compromise/4
        end
      end)

  — all of it inside one `Sixnet.AfterCommit.transact/2`. Without
  the lock two concurrent head retries both read `issued`, both decide "first
  registration", and both append: the second is not a rebind anybody notices,
  because each transaction saw a state the other had not written yet. The
  advisory lock is re-entrant, so `append/5` taking it again inside is free —
  taking it early costs nothing and is what makes the decision serialized.
  """
  @spec register(Actor.t(), Enrollment.t(), map()) ::
          {:ok, Enrollment.t()} | {:error, term()}
  def register(actor, %Enrollment{} = enrollment, binding) do
    with {:ok, enrollment, _registered_id} <- register_returning(actor, enrollment, binding) do
      {:ok, enrollment}
    end
  end

  @doc """
  `register/3`, and the id of the `registered` event it appended.

  The grant a first registration owes is deferred to
  `Sixnet.Overlay.GrantWorker`, and a durable async consequence carries its
  causing event id: `NodeGrantEvent` stamps that `registered` id as the
  `granted`'s causation. `register/3` hands back the row alone —
  `append/4` otherwise discards the appended events — and this hands back the
  row and that id. Same append, same lock discipline (see `register/3`).
  """
  @spec register_returning(Actor.t(), Enrollment.t(), map()) ::
          {:ok, Enrollment.t(), Ecto.UUID.t()} | {:error, term()}
  def register_returning(actor, %Enrollment{} = enrollment, binding) do
    payload =
      binding
      |> Map.take([:node_id, :node_key, :machine_key, :head_node_id])
      |> Map.new(fn {key, value} -> {to_string(key), value} end)

    append_returning(actor, enrollment, [%{kind: "registered", payload: payload}])
  end

  @doc "Records that the sandbox exchanged its nonce for its material."
  @spec exchange(Actor.t(), Enrollment.t()) :: {:ok, Enrollment.t()} | {:error, term()}
  def exchange(actor, %Enrollment{} = enrollment) do
    append(actor, enrollment, [%{kind: "exchanged", payload: %{}}])
  end

  @doc "Ends an enrollment nobody used in time."
  @spec expire(Actor.t(), Enrollment.t(), String.t()) ::
          {:ok, Enrollment.t()} | {:error, term()}
  def expire(actor, %Enrollment{} = enrollment, reason) do
    append(actor, enrollment, [%{kind: "expired", payload: %{"reason" => reason}}])
  end

  @doc "Ends an enrollment the head or Sixnet would not honour."
  @spec refuse(Actor.t(), Enrollment.t(), String.t()) ::
          {:ok, Enrollment.t()} | {:error, term()}
  def refuse(actor, %Enrollment{} = enrollment, reason) do
    append(actor, enrollment, [%{kind: "refused", payload: %{"reason" => reason}}])
  end

  @doc """
  Ends an enrollment somebody else presented the key for.

  The binding already recorded is kept — the enrollment must still say which
  node it really bound to — and the key that was presented instead is written
  to the event, which is where the incident is read from afterwards.
  """
  @spec compromise(Actor.t(), Enrollment.t(), String.t(), String.t() | nil) ::
          {:ok, Enrollment.t()} | {:error, term()}
  def compromise(actor, %Enrollment{} = enrollment, reason, presented_node_key \\ nil) do
    append(actor, enrollment, [
      %{
        kind: "compromised",
        payload: %{"reason" => reason, "presented_node_key" => presented_node_key}
      }
    ])
  end

  @doc """
  The enrollment a pre-auth key id names **in this organization**, or `nil`.

  Org-checked always, for the reason `Sixnet.Accounts.Memberships` gives:
  an id arriving from a request body names a tenant as much as a row, and a
  lookup that drops the organization hands the caller somebody else's
  enrollment. The head's own registration callback (S2) carries no scope and
  resolves the key id itself — that path is the deliberate exception, and it
  refuses an unknown key as an audit-log security event rather than asking
  this function.
  """
  @spec get_by_preauth_key_id(Actor.t(), String.t()) :: Enrollment.t() | nil
  def get_by_preauth_key_id(%Actor{network_id: org_id}, preauth_key_id)
      when is_binary(preauth_key_id) do
    Repo.get_by(Enrollment, preauth_key_id: preauth_key_id, organization_id: org_id)
  end

  @doc """
  What a machine's enrollment says of the nodes it replaces: why, and who asked,
  as an actor to revoke them by. `nil` for one that replaces nothing.

  Read from its `minting` event, where alone it is kept.
  """
  @spec replacement(Enrollment.t()) :: %{actor: Actor.t(), reason: String.t()} | nil
  def replacement(%Enrollment{id: id, organization_id: org_id}) do
    minting =
      Repo.one(
        from(event in EnrollmentEvent,
          where: event.enrollment_id == ^id and event.kind == "minting"
        )
      )

    case minting do
      %EnrollmentEvent{payload: %{"replace" => true, "reason" => reason}} ->
        %{actor: asked_by(minting, org_id), reason: reason}

      _replaces_nothing ->
        nil
    end
  end

  defp asked_by(%EnrollmentEvent{actor_principal: principal} = event, org_id) do
    Actor.new(principal["kind"],
      id: principal["id"],
      display: principal["display"],
      detail: principal["detail"] || %{},
      network_id: org_id,
      correlation_id: event.correlation_id
    )
  end

  @doc """
  The organizations a node has a **durable enrollment binding** in — every
  `enrollments` row that bound to it, in **any** state.

  The reducer keeps `(node_id, organization_id)` on the row regardless of the
  enrollment's terminal state or pre-auth expiry: a `registered` sets the
  binding and a later `expired`, `refused` or `compromised` absorbs without
  clearing it (`Sixnet.Overlay.EnrollmentReducer`). So this answers "which
  tenants tried to put this machine on the network", which is a fact that
  outlives the attempt — the half `Sixnet.Overlay.revoke_node/4` adds to
  `Sixnet.Overlay.Nodes.granted_in/2` so a pending, zero-grant node (and a
  node whose enrollment was compromised in the pending window) is still
  revocable, and the seed a revoke locks so its GrantWorker cannot grant into a
  tenant the revoke did not lock.

  A node that never bound through an enrollment — the platform's own gateway,
  granted straight through `grant_address/3` — answers `[]`, and its grant row
  is the only door it needs.
  """
  @spec organization_ids_for_node(Ecto.UUID.t()) :: [Ecto.UUID.t()]
  def organization_ids_for_node(node_id) do
    Repo.all(
      from(enrollment in Enrollment,
        where: enrollment.node_id == ^node_id,
        distinct: true,
        select: enrollment.organization_id
      )
    )
  end

  @doc """
  Stores this enrollment's exchange material, encrypted, for an hour.

  Once: a second store is `{:error, changeset}` on the unique index, because a
  retried exchange must read back the material it was already handed rather
  than mint a second one nobody can revoke.

  Answers `{:ok, expires_at}` — when the secret dies, and nothing else. The
  row is never handed back: a caller holding an `EnrollmentMaterial` struct is
  a caller holding plaintext it did not ask for, one `inspect/1` of an
  enclosing tuple away from a log line. The material left this context in the
  argument; it does not come back in the answer.
  """
  @spec store_material(Enrollment.t(), map()) :: {:ok, DateTime.t()} | {:error, term()}
  @spec store_material(Enrollment.t(), map(), DateTime.t()) ::
          {:ok, DateTime.t()} | {:error, term()}
  def store_material(enrollment, material, now \\ DateTime.utc_now())

  def store_material(%Enrollment{id: enrollment_id}, material, now) when is_map(material) do
    expires_at = DateTime.add(now, @material_ttl_seconds, :second)

    %EnrollmentMaterial{}
    |> EnrollmentMaterial.changeset(%{
      enrollment_id: enrollment_id,
      ciphertext: material,
      expires_at: expires_at
    })
    |> Repo.insert()
    |> case do
      {:ok, %EnrollmentMaterial{}} -> {:ok, expires_at}
      {:error, changeset} -> {:error, changeset}
    end
  end

  @doc """
  Reads this enrollment's material back, for an exchange retry.

  `{:error, :expired}` past the hour and `{:error, :not_found}` once it is
  gone: the TTL is the secret's, not the sweeper's schedule's, so a row the
  sweep has not reached yet is still refused.
  """
  @spec fetch_material(Enrollment.t()) :: {:ok, map()} | {:error, term()}
  @spec fetch_material(Enrollment.t(), DateTime.t()) :: {:ok, map()} | {:error, term()}
  def fetch_material(enrollment, now \\ DateTime.utc_now())

  def fetch_material(%Enrollment{id: enrollment_id}, now) do
    case Repo.get_by(EnrollmentMaterial, enrollment_id: enrollment_id) do
      nil -> {:error, :not_found}
      %EnrollmentMaterial{} = material -> unexpired(material, now)
    end
  end

  defp unexpired(%EnrollmentMaterial{expires_at: expires_at, ciphertext: material}, now) do
    if DateTime.after?(expires_at, now), do: {:ok, material}, else: {:error, :expired}
  end

  @doc """
  Deletes expired material. The sweeper's whole job.

  Material is not a fact and has no ledger; deleting it is not a mutation of
  anything append-only.

  Nothing schedules this yet — **S3 arms it**, alongside the sweeper that ends
  stale `minting` and `issued` enrollments (S3 Task 3 and Task 5). Until then
  the TTL is enforced by `fetch_material/2` alone, which is why that check is
  the secret's clock and not the sweep's schedule.
  """
  @spec sweep_material() :: {non_neg_integer(), nil}
  @spec sweep_material(DateTime.t()) :: {non_neg_integer(), nil}
  def sweep_material(now \\ DateTime.utc_now()) do
    Repo.delete_all(from(material in EnrollmentMaterial, where: material.expires_at <= ^now))
  end

  defp append(actor, %Enrollment{id: enrollment_id, organization_id: org_id}, events),
    do: append(actor, enrollment_id, org_id, events)

  # `append/3` for the one caller that needs the appended event back as well as
  # the row: a first registration carries its `registered` event's id to the
  # deferred grant (`Sixnet.Overlay.GrantWorker`) as the `granted`'s
  # causation. A single event is appended, so its id is `List.last(appended)`.
  defp append_returning(actor, %Enrollment{id: enrollment_id, organization_id: org_id}, events) do
    AfterCommit.transact(fn ->
      case Ledger.append_now_projected(
             Repo,
             EnrollmentEvent.ledger_spec(),
             enrollment_id,
             actor,
             events,
             organization_id: org_id
           ) do
        {:ok, appended, enrollment} -> {:ok, {enrollment, List.last(appended).id}}
        {:error, reason} -> {:error, reason}
      end
    end)
    |> case do
      {:ok, {enrollment, event_id}} -> {:ok, enrollment, event_id}
      {:error, reason} -> {:error, reason}
    end
  end

  defp append(actor, enrollment_id, org_id, events) do
    AfterCommit.transact(fn ->
      case Ledger.append_now_projected(
             Repo,
             EnrollmentEvent.ledger_spec(),
             enrollment_id,
             actor,
             events,
             organization_id: org_id
           ) do
        {:ok, _appended, enrollment} -> {:ok, enrollment}
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  @doc false
  # The projection AND the rebuild. Folds the whole stream and writes the
  # `enrollments` row it describes, so the row is always a cache of its stream
  # and never an independent opinion. `enrollment_material` is never touched:
  # it is not a projection and a rebuild leaves it exactly as it found it.
  @spec project(Ecto.Repo.t(), Ecto.UUID.t()) :: {:ok, Enrollment.t()} | {:error, term()}
  def project(repo, enrollment_id) do
    # No `organization_id:` on the stream, and that is safe rather than
    # sloppy: `enrollment_id` is a globally unique UUIDv7, so the org would
    # narrow a set that is already at most one enrollment's events. It is a
    # tenant filter where there is no tenant ambiguity — the subject IS the
    # key. `Ledger.append/5` is the caller that needs the org, because the
    # `org_seq` it allocates is per-tenant.
    state =
      EnrollmentEvent.ledger_spec()
      |> Ledger.stream(enrollment_id, repo)
      |> EnrollmentReducer.reduce()

    attrs = %{
      organization_id: state.organization_id,
      machine_id: state.machine_id,
      user_id: state.user_id,
      case_runtime_id: state.case_runtime_id,
      machine_label: state.machine_label,
      computer_id: state.computer_id,
      claim_expires_in: state.claim_expires_in,
      nonce_hash: state.nonce_hash,
      state: state.state,
      reason: state.reason,
      preauth_key_id: state.preauth_key_id,
      preauth_expires_at: state.preauth_expires_at,
      node_id: state.node_id,
      node_key: state.node_key,
      machine_key: state.machine_key,
      head_node_id: state.head_node_id
    }

    # An empty stream folds to `organization_id: nil, nonce_hash: nil`, and
    # `Enrollment.changeset` requires both — so rebuilding a subject that has
    # no events is `{:error, changeset}` by design.
    enrollment = repo.get(Enrollment, enrollment_id) || %Enrollment{id: enrollment_id}

    enrollment
    |> Enrollment.changeset(attrs)
    |> repo.insert_or_update()
  end
end
