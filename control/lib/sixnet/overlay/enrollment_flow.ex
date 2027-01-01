defmodule Sixnet.Overlay.EnrollmentFlow do
  @moduledoc """
  The enrollment state machine, and the two synchronous callbacks the head
  makes from inside its own write transaction (master §2.3).

  `Sixnet.Overlay.Enrollment` is the record and `Sixnet.Overlay.Enrollments`
  is the ledger's writer; neither of them decides anything. This is where the
  deciding happens: which callbacks are the same registration arriving twice,
  which are a different machine holding a key it should not have, and what a
  node ends up owning either way.

  S2 lands `register/1` and `rotate/1` — the two the head calls. S3 adds the
  minting and exchange half (`create_for_runtime/2`, `exchange/2`) and S4 adds
  `create_for_machine/2`, which is how the gateway earns its own join
  environment. `create_for_user/3` is the person's door; the token poll of the
  device flow calls it.

  ## Minting owns an idempotency the head cannot

  The head mints a fresh pre-auth key on every call and offers no key by which
  to ask for the same one twice (`Sixnet.Overlay.Head.Client`), so nothing
  about that call can be retried safely from outside. `create_for_runtime/2`
  therefore writes down its intention first and reconciles afterwards:
  `minting` is appended, the head is called with **no transaction open behind
  it**, and `issued` is appended under the enrollment's own lock only while the
  enrollment is still `minting`.

  Each of the three seams has an owner:

    * a crash between the append and the call leaves a `minting` enrollment
      with no key id, which `Sixnet.Overlay.EnrollmentSweeper` ends;
    * a head that refuses a runtime's mint leaves the same row, for the same
      sweeper or the runtime's next mint. A machine's or a person's is ended
      before the caller hears (`abandon/3`). Either way the caller gets
      `{:error, :head_unavailable}`;
    * an enrollment that ENDED while the call was in flight — the sweeper
      reaching it first — fails the guard, and the key that was nevertheless
      minted is withdrawn on the way out rather than left to its own
      ten-minute expiry.

  The nonce is generated here, returned once, and stored only as a sha256. It
  and the plaintext pre-auth key are the two secrets this function produces:
  both go to the Builder, which injects them into the sandbox's join
  environment, and neither is ever written down. A caller that loses the
  answer has to mint again.

  ## One live enrollment per runtime

  A case runtime is commissioned once and joins once, so a second mint for the
  same `agent_runs` row is either a retry whose answer the Builder lost or a
  second sandbox nobody asked for. `create_for_runtime/2` therefore ends every
  `minting` or `issued` enrollment the runtime already has — reason
  "superseded by a new mint" — and withdraws the key each of them was holding,
  before it mints. A `registered` or `exchanged` one is not superseded: that is
  a node already on the network, and taking its enrollment away would leave it
  holding material nothing can revoke. That is `{:error, :runtime_already_enrolled}`.

  The partial unique index `enrollments_one_live_per_runtime` is what makes
  "one live enrollment" true rather than likely: the sweep above reads and then
  writes, and two concurrent mints both read an empty set. It covers case
  runtimes alone — a machine or a user re-enrols legitimately after a
  revocation, and the same index on either would refuse the ordinary case.

  ## Authorization, and why there is no LetMe rule here

  `create_for_runtime/2` is **tenancy-checked, not gated**. Its caller is the
  Builder starting a sandbox, not a person clicking something:
  `Sixnet.Overlay.NodeSubject.in_organization/2` refuses a runtime belonging to
  another tenant and that is the whole of the check. A LetMe rule would be
  asking which ROLE a machine holds, and there is no answer — the same reason
  `register/1` and `rotate/1` below carry none. The authorization that matters
  is upstream, where a person decided to open the case.

  ## The exchange, and the hour it is idempotent for

  `exchange/2` is the other side of the join: the node is on the network, it
  reaches Sixnet over the overlay, and it trades the nonce it was started
  with for the two secrets it will hold from then on. Master §2.2 pins the
  idempotency at `(enrollment_id, node_id, nonce)` for one hour, and each third
  of that key is a different question:

    * the **nonce** is the proof. It is compared against `nonce_hash` with
      `Plug.Crypto.secure_compare/2` before anything else is decided, so the
      answer to a wrong one is identical whatever state the enrollment it named
      is in — and identical to the answer for an enrollment that does not
      exist. Identical in what it says, which is what a caller reads; the two
      paths do different amounts of work and this makes no claim about how long
      they take;
    * the **node** is the attribution. It is not in the request — it is the
      overlay address the gateway attributed, resolved to a node by
      `Sixnet.Overlay.Ingress` — so a caller cannot claim it. A different
      node presenting a nonce that IS correct is somebody who read it out of a
      sandbox's environment, and the enrollment is declared `compromised`;
    * the **hour** is `enrollment_material`'s TTL, and there is no other clock.
      The material is the answer, stored encrypted, and a retry inside the hour
      re-reads it rather than minting a second credential nobody could revoke.
      After the purge there is nothing to be idempotent WITH, so a retry is
      `{:error, :material_purged}` and the runtime re-enrols (design §9 — a
      rebuild leaves the table empty and that is the stated answer).

  ## A closed network

  An enrollment for a closed network is refused: nothing is minted, and the
  head is asked for no key. The answer is `{:error, :organization_closed}`, or
  for a person `{:error, :subject_not_in_organization}`, because the close
  ended their membership.

  The head is asked between two transactions, so the network is read in both,
  the one that writes `minting` and the one that writes `issued`, each time
  under the organization's enrollment lock, which a close takes too
  (`begin/2`). A close that commits while the head is answering is met by the
  second, which issues nothing and withdraws the key:
  `{:error, :organization_closed}`, for a person too. So nothing is `issued`
  for a network after its close. The enrollment is ended, or a runtime's is
  left `minting` for its next mint or the sweeper to end.

  One issued before the close gives nobody a device while the network is
  closed: `register/1` binds nothing, `attach/2` claims nothing, and
  `exchange/2` hands a machine's or a runtime's node no credential. None of
  them spends it or ends it, so it is good again if the network reopens within
  its ten minutes. A person's node that has registered still exchanges: its
  credential is for every network the person belongs to.

  ## Why every callback is a retry

  The head allocates its node id inside a gorm transaction and calls back
  **before** committing, so a refusal rolls its write back (plan reading 5).
  The consequence is that Sixnet sees a callback for every attempt the head
  makes, including the ones the head then abandoned for reasons of its own. So
  "the same registration, again" is the ordinary case and not the edge one, and
  the whole of `register/1` is about telling it from the one case that matters.

  Design §4 draws that line in a particular place, and master §6 pins it:

    * the **node key** and the **machine key** are the machine's identity. A
      callback presenting different ones for a pre-auth key that is already
      bound is somebody else holding that key — the enrollment is declared
      `compromised`, with what was presented recorded as evidence, and nothing
      afterwards can talk it back into a good state;
    * the **head node id** is the head's own bookkeeping. A new one, with the
      same two keys, is **accepted and overwritten** while the enrollment is
      `registered` and not yet `exchanged` — a failed head transaction may
      come round again before any node has used the id it is replacing. After
      the exchange it is **refused**: the node has its material and is on the
      network under the id it was given, and moving it would strand it.

  Idempotent by content on all four together
  (`preauth_key_id`, `node_key`, `machine_key`, `head_node_id`): an exact
  repeat appends nothing and returns the answer already recorded.

  ## One transaction, and the enrollment's lock around the whole decision

  `register/1` reads the enrollment, compares the binding and then writes — a
  check-then-act, and the thing it is checking is what a concurrent retry is
  about to write. Both callbacks therefore run inside one
  `Sixnet.AfterCommit.transact/1` and take
  `Sixnet.Ledger.lock_now/4` on the aggregate **before** the read that
  decides. Without it two retries both read `issued`, both decide "first
  registration", and both bind — two nodes for one enrollment, and neither
  transaction saw what the other was doing.
  `Sixnet.Overlay.Enrollments.register/3` documents the same rule from the
  writer's side; this is its one caller in S2.

  The lock is taken first, ahead of every other lock in this context. That
  extends `Sixnet.Overlay`'s inter-ledger order rather than contradicting
  it: a registration cascades into `node_events`, `node_grant_events` and
  `reach_grant_events`, so the enrollment is upstream of all of them and is
  taken first, exactly as a grant is taken before the services it carries.

  ## What a registration actually creates

  A node and its binding — `Sixnet.Overlay.Nodes.enroll/2` then the
  `registered` append — with the grant that gives it a place in the tenant
  **deferred** to `Sixnet.Overlay.GrantWorker`, enqueued as a transactional
  outbox inside this same transaction (it rolls back with the registration).
  The grant is what allocates the host index, mints the DNS label and derives
  design §8's platform edges, and moving it off the head's synchronous callback
  is what keeps that callback comfortably inside the head's own bound. An
  enrolled-but-ungranted node has no address, no name and no World, so the head
  is answered `world: nil` until the grant lands and the render it enqueues
  writes one — which every reader already treats as a first-class state.

  The actor is a `:system` principal in the enrollment's organization. There is
  no human in this call: the head is authenticated by the shared secret at the
  controller (S2 Task A9), and the decision below is the only authorization
  there is.
  """

  import Ecto.Query

  alias Sixnet.Subjects.Subject
  alias Sixnet.Overlay.Network
  alias Sixnet.Actor
  alias Sixnet.Slug
  alias Sixnet.Ledger
  alias Sixnet.Overlay.ComputerNodes
  alias Sixnet.Overlay.Credentials
  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Overlay.EnrollmentEvent
  alias Sixnet.Overlay.Enrollments
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.GrantWorker
  alias Sixnet.Overlay.Head
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaims
  alias Sixnet.Overlay.NodeConfigRevision
  alias Sixnet.Overlay.NodeEvent
  alias Sixnet.Overlay.NodeKey
  alias Sixnet.Overlay.Nodes
  alias Sixnet.Overlay.Render.Store
  alias Sixnet.Overlay.ReplacementWorker
  alias Sixnet.Overlay.NodeSubject
  alias Sixnet.Overlay.UserGrants
  alias Sixnet.Overlay.UserGrantWorker
  alias Sixnet.Overlay.WorldRevision
  alias Sixnet.AfterCommit
  alias Sixnet.Repo

  require Logger

  # Master §2.3 pins ten minutes on the head's side; this is the same window
  # written down on ours, so `preauth_expires_at` and the key's own expiry are
  # one decision rather than two that can drift.
  @preauth_ttl_seconds 600

  @doc """
  How long a pre-auth key lives, in seconds. Join material is handed out with
  the key and is no use after it, so this is also how long material made
  before a change can still be redeemed.
  """
  @spec preauth_ttl_seconds() :: pos_integer()
  def preauth_ttl_seconds, do: @preauth_ttl_seconds

  # A withdrawal is cleanup on somebody's critical path — a caller waiting on a
  # mint, or a sweep with hundreds of rows behind this one — and the key it is
  # withdrawing dies at its own ten-minute expiry regardless. Five seconds, so a
  # head that has stopped answering costs the mint a moment rather than the
  # client's full thirty-second bound.
  @withdraw_timeout_ms 5_000

  # What an enrollment superseded by a fresher mint is ended with. One string,
  # because it is read back off `enrollments.reason` by an operator.
  @superseded "superseded by a new mint"

  @typedoc "What a caller gets once, and never again: the two secrets and the record."
  @type minted :: %{
          enrollment: Enrollment.t(),
          preauth_key: String.t(),
          nonce: String.t()
        }

  @typedoc "`POST /overlay/head/register`'s body, cast by the controller."
  @type registration :: %{
          required(:preauth_key_id) => String.t(),
          required(:node_key) => String.t(),
          required(:machine_key) => String.t(),
          required(:head_node_id) => String.t(),
          optional(:computer_listener) => boolean()
        }

  @typedoc """
  What an exchange hands back, once and then only out of the stored material.

  `runtime_token` is `nil` for a machine or a user enrollment: master §6 issues
  one only for an `agent_runs`-owned node. `config` is the node's newest config
  document, or `nil` where the renderer has not written one yet — a node serves
  nothing until it holds one (master §2.5), and it long-polls
  `GET /overlay/self/config` for it.
  """
  @type exchanged :: %{
          node_id: Ecto.UUID.t(),
          runtime_token: String.t() | nil,
          node_credential: String.t(),
          config: map() | nil
        }

  @typedoc "`POST /overlay/enroll/exchange`'s body, cast by the router."
  @type exchange_request :: %{enrollment_id: Ecto.UUID.t(), nonce: String.t()}

  @typedoc "`POST /overlay/head/rotate`'s body, cast by the controller."
  @type rotation :: %{
          head_node_id: String.t(),
          old_key: String.t(),
          new_key: String.t()
        }

  @doc """
  Mints an enrollment for a case runtime and issues its pre-auth key.

  `{:ok, %{enrollment: enrollment, preauth_key: key, nonce: nonce}}`. The key
  and the nonce are returned **once**: the Builder puts them in the sandbox's
  join environment, the sandbox joins with the key and comes back over the
  overlay with the nonce, and nothing anywhere stores either of them. What is
  stored is `preauth_key_id` — the head's handle, not the secret — and
  `nonce_hash`.

  `agent_run` is the runtime (master §6: `case_runtime_id` points at
  `agent_runs`), and it must belong to the actor's organization —
  `Sixnet.Overlay.NodeSubject` refuses before anything is appended or ended.

  Any enrollment this runtime already holds in `minting` or `issued` is ended
  first, and its pre-auth key withdrawn — see "One live enrollment per runtime"
  above.

  The refusals:

    * `{:error, :runtime_already_enrolled}` — this runtime is already
      `registered` or `exchanged`. Its node is on the network; nothing here
      will take that away from it.
    * `{:error, :head_unavailable}` — the head refused or could not be
      reached. The enrollment is left `minting` and
      `Sixnet.Overlay.EnrollmentSweeper` ends it; no key id was recorded, so
      there is nothing here that a retry could confuse itself with.
    * `{:error, :not_minting}` — the enrollment ended while the head was
      answering. The key the head did mint is withdrawn before this returns.
    * `{:error, :enrollment_gone}` — the enrollment's row was deleted while the
      head was answering (its organization or its runtime went). Same
      withdrawal, same shape.
    * `{:error, :subject_not_in_organization}` — the runtime belongs to
      somebody else.
    * `{:error, :organization_closed}` — the network is closed, or was closed
      while the head was answering ("A closed network").
  """
  @spec create_for_runtime(Actor.t(), Subject.t()) ::
          {:ok, minted()}
          | {:error,
             :head_unavailable
             | :not_minting
             | :enrollment_gone
             | :runtime_already_enrolled
             | term()}
  def create_for_runtime(%Actor{} = actor, %Subject{kind: "runtime", id: run_id}) do
    subject = %{case_runtime_id: run_id}

    # The tenancy check FIRST, ahead of the supersede. `Enrollments.mint/2`
    # makes it again and would be enough on its own for the append — but the
    # supersede below is itself a write, and an actor from another organization
    # must not be able to end that organization's enrollments on the way to
    # being refused. A closed network is asked about here for the same reason.
    with :ok <- NodeSubject.in_organization(actor, subject),
         :ok <- open(actor.network_id),
         :ok <- supersede_live(actor, run_id) do
      mint_and_issue(actor, subject)
    end
  end

  @doc """
  Mints an enrollment for a machine and issues its pre-auth key.

  The same three steps as `create_for_runtime/2` — append `minting`, call the
  head, append `issued` — with the same two secrets returned once and stored
  only as a hash, and the same seams owned the same way. What differs is the
  subject and one thing this deliberately does not do.

  **A live enrollment is not superseded here.** `create_for_runtime/2` ends
  every enrollment the runtime already holds because a case runtime is
  commissioned once and joins once, and the partial unique index
  `enrollments_one_live_per_runtime` makes that true rather than likely. It
  covers case runtimes **alone**, and its own comment says why: a machine
  re-enrols legitimately — a gateway whose state volume was lost comes back a
  stranger and joins again — so the same index on a machine would refuse the
  ordinary case, and a supersede would end a key an operator is holding in a
  terminal waiting to boot. Two live enrollments for one machine is two
  pre-auth keys, each single-use, each dead in ten minutes, and the first one
  presented is the one that binds.

  `machine` must belong to the actor's organization —
  `Sixnet.Overlay.NodeSubject` refuses before anything is appended. For the
  gateway that organization is the platform's, and
  `Sixnet.Overlay.create_enrollment_for_machine/3` is the door that also
  asks whether this actor may decide it.

  The refusals are `create_for_runtime/2`'s, minus `:runtime_already_enrolled`:
  `{:error, :head_unavailable}`, `{:error, :not_minting}`,
  `{:error, :enrollment_gone}`, `{:error, :subject_not_in_organization}` and
  `{:error, :organization_closed}`.

  `replace: true` in `opts`, with a `:reason`, is written down with the
  enrollment and changes nothing here. Once a node has joined by it, by
  `exchange/2` or `attach/2`, the machine's older nodes are revoked
  (`Sixnet.Overlay.ReplacementWorker`).

  A machine made for a loop's computer is `{:error, :computer_machine}`: its
  node is its guest's alone, by the join trade
  (`Sixnet.Sessions.Computers.Enrolment`).
  """
  @spec create_for_machine(Actor.t(), Subject.t()) ::
          {:ok, minted()}
          | {:error,
             :head_unavailable | :not_minting | :enrollment_gone | :computer_machine | term()}
  @spec create_for_machine(Actor.t(), Subject.t(), keyword()) ::
          {:ok, minted()}
          | {:error,
             :head_unavailable | :not_minting | :enrollment_gone | :computer_machine | term()}
  def create_for_machine(actor, machine, opts \\ [])

  def create_for_machine(%Actor{}, %Subject{kind: "machine", computer_id: computer_id}, _opts)
      when is_binary(computer_id),
      do: {:error, :computer_machine}

  def create_for_machine(%Actor{} = actor, %Subject{kind: "machine", id: machine_id}, opts) do
    subject =
      if Keyword.get(opts, :replace, false),
        do: %{machine_id: machine_id, replace: true, reason: Keyword.fetch!(opts, :reason)},
        else: %{machine_id: machine_id}

    with :ok <- NodeSubject.in_organization(actor, subject), do: mint_or_abandon(actor, subject)
  end

  @doc """
  Mints an enrollment for a person's own machine and issues its pre-auth key.

  The same three steps as `create_for_machine/2`, with the same two secrets
  returned once, and like it no supersede: a person re-enrols legitimately
  (a Mac wiped and set up again, a second login before the daemon joined),
  and two live enrollments are two single-use keys each dead in ten minutes.

  `machine_label` is the word the client gave for the machine — GenDesk's
  label for This Mac, or the command's hostname — and it is what the node is
  named from: `<machine>.<person>` (the amendment's "Names"). The actor's
  organization is the enrollment's HOME organization: the one whose gateway
  the node exchanges with. The grants the node earns are not limited to it —
  see `grant_organizations/1`.

  `user` must hold a live membership in the actor's organization —
  `Sixnet.Overlay.NodeSubject` refuses before anything is appended.

  `claim_expires_in: seconds` gives the claim this enrollment makes an expiry
  that long after it is made, whether the device joins with it or is attached
  by it (`Sixnet.Overlay.ClaimExpiry`). Without it the claim never lapses.
  """
  @spec create_for_user(Actor.t(), Subject.t(), String.t()) ::
          {:ok, minted()}
          | {:error, :head_unavailable | :not_minting | :enrollment_gone | term()}
  @spec create_for_user(Actor.t(), Subject.t(), String.t(), keyword()) ::
          {:ok, minted()}
          | {:error, :head_unavailable | :not_minting | :enrollment_gone | term()}
  def create_for_user(
        %Actor{} = actor,
        %Subject{kind: "user", id: user_id},
        machine_label,
        opts \\ []
      )
      when is_binary(machine_label) do
    subject =
      case Keyword.get(opts, :claim_expires_in) do
        nil ->
          %{user_id: user_id, machine_label: machine_label}

        seconds when is_integer(seconds) and seconds > 0 ->
          %{user_id: user_id, machine_label: machine_label, claim_expires_in: seconds}
      end

    with :ok <- NodeSubject.in_organization(actor, subject), do: mint_or_abandon(actor, subject)
  end

  # For a machine or a person. Their next mint supersedes nothing, so one that
  # fails ends its own enrollment: a caller that tries again would otherwise
  # leave another `minting` beside it each time. A runtime's next mint ends
  # whatever it finds (`supersede_live/2`).
  defp mint_or_abandon(%Actor{} = actor, subject) do
    with {:ok, %{enrollment: enrollment} = begun} <- begin(actor, subject),
         {:error, reason} <- finish(actor, begun) do
      :ok = abandon(actor, enrollment, "the mint failed")
      {:error, reason}
    end
  end

  @doc """
  Ends an enrollment whose secrets nobody was given, and withdraws its key if
  it has one. One that has moved on or is gone is left alone, and one that
  cannot be ended is left to `Sixnet.Overlay.EnrollmentSweeper`. Always `:ok`:
  the caller has a refusal to give already.
  """
  @spec abandon(Actor.t(), Enrollment.t(), String.t()) :: :ok
  def abandon(%Actor{} = actor, %Enrollment{id: id, organization_id: org_id}, reason) do
    false = Repo.in_transaction?()

    AfterCommit.transact(fn ->
      with :ok <-
             Ledger.lock_now(EnrollmentEvent.ledger_spec(), id, Repo, organization_id: org_id),
           %Enrollment{state: state} = open when state in [:minting, :issued] <-
             Repo.get(Enrollment, id) do
        Enrollments.expire(actor, open, reason)
      else
        {:error, reason} -> {:error, reason}
        _gone_or_moved_on -> {:error, :moved_on}
      end
    end)
    |> case do
      {:ok, %Enrollment{preauth_key_id: key_id}} ->
        withdraw(key_id)

      {:error, :moved_on} ->
        :ok

      {:error, refusal} ->
        Logger.warning(
          "overlay enrollment could not be abandoned - " <>
            "enrollment_id: #{id}, refusal: #{inspect(refusal)}"
        )

        :ok
    end
  end

  @doc """
  Takes back an enrollment, for the tenant that issued it: no device is on the
  network by it once this has answered, and none can join by it afterwards.

  Decided under the locks `register/1`, `exchange/2` and `attach/2` decide
  under, in their order. One still `minting` or `issued` is refused, and its
  pre-auth key is withdrawn after the commit. A registration that comes later
  finds it refused, whether or not the head could be told.

  One that has bound a node is that node's instead, and the tenant's claim on
  it ends (`Sixnet.Overlay.Nodes.release_enrolled/5`) in a transaction of its
  own: a binding is never undone, so nothing can come between the two. That is
  so in every state, `compromised` included, whose node is still on the network.

  Answers `status` as `:revoked` where there is a node, and otherwise the state
  the enrollment ended in. Asking again answers the same.
  """
  @spec cancel(Actor.t(), Enrollment.t(), Ecto.UUID.t(), String.t()) ::
          {:ok, %{id: Ecto.UUID.t(), status: atom(), node_id: Ecto.UUID.t() | nil}}
          | {:error, :not_found | term()}
  def cancel(
        %Actor{} = actor,
        %Enrollment{id: id, organization_id: org_id} = enrollment,
        tenant_id,
        reason
      ) do
    false = Repo.in_transaction?()

    AfterCommit.transact(fn ->
      with :ok <- NodeSubject.lock(%{actor | network_id: org_id}, subject(enrollment)),
           :ok <-
             Ledger.lock_now(EnrollmentEvent.ledger_spec(), id, Repo, organization_id: org_id) do
        refuse_open(actor, Repo.get(Enrollment, id), reason)
      end
    end)
    |> case do
      {:ok, {%Enrollment{node_id: nil, state: state}, unused_key_id}} ->
        :ok = withdraw(unused_key_id)
        {:ok, %{id: id, status: state, node_id: nil}}

      {:ok, {%Enrollment{node_id: node_id}, nil}} ->
        with {:ok, _node} <- Nodes.release_enrolled(actor, node_id, id, tenant_id, reason),
             do: {:ok, %{id: id, status: :revoked, node_id: node_id}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The enrollment as it now is, and the key to withdraw if this ended it.
  defp refuse_open(_actor, nil, _reason), do: {:error, :not_found}

  defp refuse_open(actor, %Enrollment{state: state} = open, reason)
       when state in [:minting, :issued] do
    with {:ok, refused} <- Enrollments.refuse(actor, open, reason),
         do: {:ok, {refused, refused.preauth_key_id}}
  end

  defp refuse_open(_actor, %Enrollment{} = bound_or_ended, _reason),
    do: {:ok, {bound_or_ended, nil}}

  # The three steps both doors share, and the one place either of them produces
  # a secret. The nonce is generated here, returned once, and written down only
  # as a sha256; the pre-auth key is the head's and is never written down at
  # all.
  defp mint_and_issue(%Actor{} = actor, subject) do
    with {:ok, begun} <- begin(actor, subject), do: finish(actor, begun)
  end

  # Whether the network is open is asked with the organization's enrollment
  # lock held, which the mint takes: a refusal undoes the mint. A close takes the
  # network's row, its members' locks and then this lock, writes `closed_at`
  # after that, and holds all of them until it commits
  # (`Roster.close_network/1`). So an enrollment that gets the lock after a close
  # reads it closed, and one that got it first has only written `minting`:
  # `issue/4` asks again under the same lock before the key is given to anybody.
  #
  # The row itself is not locked here, so a close does not wait for enrollments
  # to stop: it waits its turn for this lock. A computer's has asked already,
  # under the same lock (`Sixnet.Overlay.begin_computer_enrollment/4`).
  defp begin(%Actor{} = actor, subject) do
    nonce = 32 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)

    AfterCommit.transact(fn ->
      with {:ok, enrollment} <-
             Enrollments.mint(actor, Map.put(subject, :nonce_hash, hash(nonce))),
           :ok <- open(actor.network_id),
           do: {:ok, %{enrollment: enrollment, nonce: nonce}}
    end)
  end

  # Whether the network is open. The answer lasts for a caller that holds the
  # organization's enrollment lock; any other is asked again under it.
  defp open(org_id) do
    with {:cancel, reason} <- Network.check_open(org_id), do: {:error, reason}
  end

  # Whether a machine's or a runtime's enrollment is for a network that is
  # closed. A person's is decided by their membership, which the close ended.
  defp closed_to?(%Enrollment{user_id: user_id, organization_id: org_id}),
    do: is_nil(user_id) and open(org_id) != :ok

  defp finish(%Actor{} = actor, %{enrollment: enrollment, nonce: nonce}) do
    expires_at = DateTime.add(DateTime.utc_now(), @preauth_ttl_seconds, :second)

    with {:ok, minted} <- mint_preauth_key(enrollment, expires_at),
         {:ok, issued} <- issue(actor, enrollment, minted.id, earliest(expires_at, minted)) do
      {:ok, %{enrollment: issued, preauth_key: minted.key, nonce: nonce}}
    end
  end

  @typedoc "A computer's enrollment written `minting`, its key not yet asked of the head."
  @type begun :: %{enrollment: Enrollment.t(), nonce: String.t(), superseded: [String.t()]}

  @doc """
  The first half of a loop computer's enrollment (T-642 D3, the join trade):
  every `minting` or `issued` enrollment its machine holds is ended
  ("superseded by a new mint"), and a new one is appended `minting`.

  It runs inside the caller's transaction, under the computer's stream lock,
  so a trade cannot begin an enrollment for a computer whose retirement has
  committed, and a retirement that commits after it ends this enrollment too
  (`finish_for_computer/2` then withdraws the key it minted). A `registered`
  or `exchanged` enrollment is not ended here: that is a node, and the trade
  decides about it by its key.

  `superseded` holds the key ids of the enrollments it ended, read from the
  rows it committed, for `finish_for_computer/2` to withdraw once the
  caller's transaction has committed, never before.

  The new enrollment carries `computer_id`, and this is the one door that
  writes it (T-642 J5, the AM's condition 2): `Sixnet.Overlay.ComputerNodes`
  reads it to tell the trade's node from one a manager minted by hand for the
  same machine. The machine must be the one made for that computer
  (`machine.computer_id`, D2's R8); the trade loads it by the computer's
  `org_machine_id`, so the two links agree before anything is minted.
  `{:error, :not_the_computers_machine}` otherwise.
  """
  @spec begin_for_computer(Actor.t(), Subject.t(), Ecto.UUID.t()) ::
          {:ok, begun()} | {:error, term()}
  def begin_for_computer(
        %Actor{} = actor,
        %Subject{kind: "machine", id: machine_id} = machine,
        computer_id
      )
      when is_binary(computer_id) do
    true = Repo.in_transaction?()
    subject = %{machine_id: machine_id}

    if machine.computer_id == computer_id do
      begin_for_computer_machine(actor, subject, computer_id)
    else
      {:error, :not_the_computers_machine}
    end
  end

  defp begin_for_computer_machine(actor, %{machine_id: machine_id} = subject, computer_id) do
    # The machine's admission locks first, as `issue/4` takes them before an
    # enrollment's own: the supersede below takes enrollments' locks.
    with :ok <- NodeSubject.lock(actor, subject),
         :ok <- NodeSubject.in_organization(actor, subject),
         {:ok, superseded} <- expire_unused(actor, :machine_id, [machine_id], @superseded),
         {:ok, begun} <- begin(actor, Map.put(subject, :computer_id, computer_id)) do
      {:ok, Map.put(begun, :superseded, superseded)}
    end
  end

  @doc """
  The second half, outside every transaction: the superseded keys are
  withdrawn, the head mints this enrollment's key, `ephemeral: false`
  because a machine owns the node, and the enrollment is `issued`. Its
  refusals are `create_for_machine/2`'s.
  """
  @spec finish_for_computer(Actor.t(), begun()) :: {:ok, minted()} | {:error, term()}
  def finish_for_computer(%Actor{} = actor, %{superseded: superseded} = begun) do
    false = Repo.in_transaction?()
    Enum.each(superseded, &withdraw/1)
    finish(actor, begun)
  end

  @doc """
  Every `minting` or `issued` enrollment of a computer's machine ended, in a
  transaction of its own, and each key withdrawn after it commits: a
  retirement's (T-642 D3, retire step 2). An enrollment begun by a trade
  that committed first is ended here, and that trade's
  `finish_for_computer/2` then finds it no longer `minting`.
  """
  @spec end_for_computer(Actor.t(), Subject.t()) :: :ok | {:error, term()}
  def end_for_computer(%Actor{} = actor, %Subject{kind: "machine", id: machine_id}) do
    false = Repo.in_transaction?()
    subject = %{machine_id: machine_id}

    AfterCommit.transact(fn ->
      with :ok <- NodeSubject.lock(actor, subject),
           do: expire_unused(actor, :machine_id, [machine_id], @superseded)
    end)
    |> case do
      {:ok, keys} -> Enum.each(keys, &withdraw/1)
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Every `minting` or `issued` enrollment of these machines or runtimes ended, in
  the caller's transaction, and each key withdrawn after it commits. The caller
  holds the network's enrollment lock (`NodeSubject.lock_machine_organizations/2`).
  """
  @spec end_unused(Actor.t(), :machine_id | :case_runtime_id, [Ecto.UUID.t()], String.t()) ::
          :ok | {:error, term()}
  def end_unused(%Actor{} = actor, owner, ids, reason) do
    with {:ok, keys} <- expire_unused(actor, owner, ids, reason),
         do: AfterCommit.run(fn -> Enum.each(keys, &withdraw/1) end)
  end

  @doc """
  Whether `node_key` is the key the `exchanged` enrollment of this machine's
  node bound, and that enrollment is this computer's trade's: the guest holds
  that node's state, so its node stays.

  An enrollment minted before `computer_id` existed, or by hand, is not kept:
  the trade mints a marked one in its place, so a guest still inside the
  trade's window is never left on a node the head's listener refuses (T-642
  J5, condition 5).
  """
  @spec exchanged_key?(Subject.t(), Ecto.UUID.t(), String.t()) :: boolean()
  def exchanged_key?(
        %Subject{kind: "machine", id: machine_id, computer_id: computer_id},
        node_id,
        node_key
      )
      when is_binary(computer_id) and is_binary(node_id) and is_binary(node_key) do
    Repo.exists?(
      from(enrollment in Enrollment,
        where:
          enrollment.machine_id == ^machine_id and enrollment.node_id == ^node_id and
            enrollment.state == :exchanged and enrollment.node_key == ^node_key and
            enrollment.computer_id == ^computer_id
      )
    )
  end

  def exchanged_key?(%Subject{kind: "machine"}, _node_id, _node_key), do: false

  # Answers the keys to withdraw once the transaction has committed.
  #
  # Every caller holds the network's enrolment lock, which whatever moves an
  # enrolment takes first. So the enrolment's own lock and the second read find
  # what the query found. They are as everywhere else an enrolment is moved.
  defp expire_unused(%Actor{} = actor, owner, ids, reason) do
    from(enrollment in Enrollment,
      where: field(enrollment, ^owner) in ^ids and enrollment.state in [:minting, :issued],
      order_by: [asc: enrollment.id]
    )
    |> Repo.all()
    |> Enum.reduce_while({:ok, []}, fn %Enrollment{id: id, organization_id: org_id},
                                       {:ok, keys} ->
      with :ok <-
             Ledger.lock_now(EnrollmentEvent.ledger_spec(), id, Repo, organization_id: org_id),
           %Enrollment{state: state} = live when state in [:minting, :issued] <-
             Repo.get(Enrollment, id),
           {:ok, %Enrollment{preauth_key_id: key}} <- Enrollments.expire(actor, live, reason) do
        {:cont, {:ok, [key | keys]}}
      else
        {:error, reason} -> {:halt, {:error, reason}}
        _gone_or_moved_on -> {:cont, {:ok, keys}}
      end
    end)
  end

  # The head is the thing that will actually stop honouring the key, so where
  # it names an expiry of its own the earlier of the two is the one that is
  # true. A head that names none leaves ours standing.
  defp earliest(expires_at, %{expiration: nil}), do: expires_at

  defp earliest(expires_at, %{expiration: %DateTime{} = head_expiry}),
    do: Enum.min([expires_at, head_expiry], DateTime)

  # Every live enrollment this runtime already has, ended — or a refusal,
  # where one of them is a node that has already joined. Read without a lock
  # and each one re-read under its own; the index is what covers the race
  # between this and a concurrent mint.
  defp supersede_live(%Actor{} = actor, run_id) do
    Repo.all(
      from(enrollment in Enrollment,
        where:
          enrollment.case_runtime_id == ^run_id and
            enrollment.state in ^[:minting, :issued, :registered, :exchanged],
        order_by: [asc: enrollment.id]
      )
    )
    |> Enum.reduce_while(:ok, fn enrollment, :ok ->
      case supersede(actor, enrollment) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp supersede(_actor, %Enrollment{state: state}) when state in [:registered, :exchanged],
    do: {:error, :runtime_already_enrolled}

  defp supersede(%Actor{} = actor, %Enrollment{id: id, organization_id: org_id}) do
    AfterCommit.transact(fn ->
      with :ok <-
             Ledger.lock_now(EnrollmentEvent.ledger_spec(), id, Repo, organization_id: org_id),
           %Enrollment{state: state} = live when state in [:minting, :issued] <-
             Repo.get(Enrollment, id) do
        Enrollments.expire(actor, live, @superseded)
      else
        # Its organization or its runtime went while we were reading it. There
        # is nothing left to supersede, and nothing to refuse over.
        nil -> {:error, :enrollment_gone}
        %Enrollment{} -> {:error, :moved_on}
        {:error, reason} -> {:error, reason}
      end
    end)
    |> case do
      # After the commit, never before it: a crash between the two leaves a key
      # for an enrollment that is already over, which its own ten-minute expiry
      # ends. Withdrawing first and crashing would leave a LIVE enrollment whose
      # key nothing can present.
      #
      # The key comes off the row the append COMMITTED, not the one read before
      # the lock. A `minting` enrollment selected above can be `issued` by the
      # time the lock is taken — its own mint's head call returned in between —
      # and the struct from the unlocked read carries no key id at all, so
      # withdrawing from it would leave the fresh key live on the head with
      # nothing left that could present it.
      {:ok, %Enrollment{preauth_key_id: key_id}} -> withdraw(key_id)
      {:error, :enrollment_gone} -> :ok
      # It registered between the two reads, which is the one thing that means
      # a node is joining on the key we were about to take away.
      {:error, :moved_on} -> {:error, :runtime_already_enrolled}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  The nonce as it is stored: sha256, lower-case hex.

  `Sixnet.Overlay.Credentials.hash/1` under the name the enrollment reads it
  by — one spelling, so the hash written at the mint and the hash compared at
  the exchange cannot drift apart. Exported because a test has to be able to
  say what the column should hold.
  """
  @spec hash(String.t()) :: String.t()
  defdelegate hash(nonce), to: Credentials

  # Outside every transaction, deliberately: this is a network call, and the
  # head answers it with its own database write. A transaction held open across
  # it would be a lock on an enrollment nobody can predict the duration of.
  defp mint_preauth_key(%Enrollment{id: id, case_runtime_id: runtime_id}, expires_at) do
    # `ephemeral` is about the NODE, not about the key: the head deletes an
    # ephemeral node once it has been offline longer than its own inactivity
    # timeout. A case runtime's node is exactly that — the case ends, the
    # sandbox goes, and the head is meant to forget it. A machine's or a user's
    # is not: it keeps its identity across an outage of any length, and one
    # deleted while it was merely offline cannot rejoin with the node key it
    # persisted.
    ephemeral = not is_nil(runtime_id)

    case Head.Client.create_preauth_key(ephemeral: ephemeral, expires_at: expires_at) do
      {:ok, key} ->
        {:ok, key}

      # `refusal` is the head's own evidence, and it is safe to log because
      # `Sixnet.Overlay.Head.Client` has already decided what may travel: a
      # 4xx or 5xx body verbatim, and a 2xx it could not read reduced to the
      # names of the keys it carried. A minted key is never in it.
      {:error, refusal} ->
        Logger.warning(
          "overlay head would not mint a pre-auth key - " <>
            "enrollment_id: #{id}, refusal: #{inspect(refusal)}"
        )

        {:error, :head_unavailable}
    end
  end

  # The guard, and the whole reason `minting` is a state rather than a moment.
  # The enrollment is re-read under its own lock, because the sweeper may have
  # ended it while the head was answering — and an `issued` appended on top of
  # an `expired` would resurrect an enrollment whose key nobody is waiting for.
  # The network is asked again too, under the lock a close takes (`begin/2`): it
  # may have closed meanwhile.
  defp issue(
         %Actor{} = actor,
         %Enrollment{id: id, organization_id: org_id} = enrollment,
         key_id,
         expires_at
       ) do
    AfterCommit.transact(fn ->
      with :ok <- NodeSubject.lock(actor, subject(enrollment)),
           :ok <-
             Ledger.lock_now(EnrollmentEvent.ledger_spec(), id, Repo, organization_id: org_id),
           :ok <- open(org_id),
           %Enrollment{state: :minting} = minting <- Repo.get(Enrollment, id) do
        Enrollments.issue(actor, minting, key_id, expires_at)
      else
        # A deleted row is not a moved one. `Repo.get/2` rather than `get!/2`
        # because the enrollment's organization or its runtime can go while the
        # head is answering, and a raise there would lose the key we are
        # holding the id of.
        nil -> {:error, :enrollment_gone}
        %Enrollment{} -> {:error, :not_minting}
        {:error, reason} -> {:error, reason}
      end
    end)
    |> case do
      {:ok, issued} ->
        {:ok, issued}

      {:error, reason} ->
        :ok = withdraw(key_id)
        {:error, reason}
    end
  end

  # A key minted for an enrollment that cannot use it. `delete_preauth_key/1`
  # is idempotent — a 404 is `:ok` — so a failure here is genuinely the head
  # being unreachable, and the key dies at its own ten-minute expiry instead.
  # Always `:ok`: a withdrawal is cleanup, and no caller's answer changes on it.
  defp withdraw(nil), do: :ok

  defp withdraw(key_id) when is_binary(key_id) do
    case Head.Client.delete_preauth_key(key_id, receive_timeout: @withdraw_timeout_ms) do
      :ok ->
        :ok

      {:error, refusal} ->
        Logger.warning(
          "overlay pre-auth key left orphaned on the head - " <>
            "preauth_key_id: #{key_id}, refusal: #{inspect(refusal)}"
        )

        :ok
    end
  end

  @doc """
  Binds a pre-auth key to the node the head has just allocated.

  `{:ok, %{node_id: id, world: world}}` where `world` is the node's newest
  `Sixnet.Overlay.WorldRevision` **as long as that World names the head node
  id being asked about**, and `nil` otherwise. There are exactly two ways to
  get `nil`, and neither is a failure:

    * a **first registration**. The grant is deferred to
      `Sixnet.Overlay.GrantWorker` (queued inside this transaction) and the
      render it owes runs later still, so there is no World to hand back yet;
    * a **rebind**. There is a stored World, but it was rendered for the head
      node id this call is replacing, and serving it would hand the head a
      document keyed to an id it has just abandoned. Its re-render is queued in
      this transaction, exactly as a first registration's is.

  What the head does about `nil` is the controller's decision (Task A9), and it
  is the same in both cases: **serve nothing** — an empty World, or no World at
  all — and let the change stream deliver the real one when the render lands.
  A9 must not synthesise a World of its own and must not reach for the stored
  revision behind this answer's back; a document the renderer has not written
  is a document nothing can reconcile against.

  The five refusals:

    * `:unknown_key` — no enrollment holds this pre-auth key id. There is no
      aggregate to append to, so it is logged as a security event and nothing
      is written; a refusal that minted an enrollment would make an
      unauthenticated caller a writer of the ledger.
    * `:expired` — the pre-auth key is past `preauth_expires_at`, or the
      enrollment has already been expired. The enrollment is left where it is:
      the sweeper that ends stale ones is S3's, and a refusal is not the same
      fact as an expiry.
    * `:compromised` — a different node key or machine key was presented for a
      pre-auth key that is already bound, in **any** state (master §6), or the
      enrollment was declared compromised earlier.
    * `:refused` — everything else: a different head node id after the
      exchange, an enrollment somebody has already ended, a registration
      whose node has since been revoked, and the first registration of a
      machine or a runtime while its network is closed. A person's is
      `:subject_not_in_organization` then: the close ended their membership.
    * `:not_a_computer` — the session came through the computer listener
      (`computer_listener: true`) and the key's enrollment is not a live
      computer's (`Sixnet.Overlay.ComputerNodes`). Nothing is written.
  """
  @spec register(registration()) ::
          {:ok, %{node_id: Ecto.UUID.t(), world: WorldRevision.t() | nil}}
          | {:error, :unknown_key | :expired | :compromised | :refused | :not_a_computer | term()}
  def register(%{preauth_key_id: preauth_key_id} = callback) when is_binary(preauth_key_id) do
    # Orgless on purpose, and the one place in this context that is.
    # `Enrollments.get_by_preauth_key_id/2` is org-checked because an id in a
    # request body names a tenant as much as a row — but the head carries no
    # scope and no organization, and the pre-auth key id IS the tenant claim.
    # It is unique installation-wide, so the row it finds is the only row it
    # could have found.
    case Repo.get_by(Enrollment, preauth_key_id: preauth_key_id) do
      nil ->
        Logger.warning(
          "overlay head registered against an unknown pre-auth key - " <>
            "preauth_key_id: #{preauth_key_id}, " <>
            "head_node_id: #{callback.head_node_id}"
        )

        {:error, :unknown_key}

      %Enrollment{id: id, organization_id: org_id} = enrollment ->
        committed(
          AfterCommit.transact(fn ->
            scope = actor(Repo.get!(Network, org_id))

            with :ok <- NodeSubject.lock(scope, subject(enrollment)),
                 :ok <-
                   Ledger.lock_now(EnrollmentEvent.ledger_spec(), id, Repo,
                     organization_id: org_id
                   ) do
              # Re-read UNDER the lock. The row above was read without it and
              # may already be a decision another retry took.
              keep(decide(Repo.get!(Enrollment, id), callback))
            end
          end)
        )
    end
  end

  # A refusal is not always a rollback, and `:compromised` is the one that is
  # not: declaring an enrollment compromised is a WRITE, and it is the only
  # record the incident will ever have. Rolling it back would throw the record
  # away AND leave the enrollment in a state the next callback could bind — so
  # it is wrapped in `{:ok, …}`, committed, and unwrapped by `committed/1`.
  #
  # Everything else keeps the ordinary meaning. `{:error, reason}` out of a
  # write that failed halfway through a bind rolls the whole registration back,
  # which is exactly what a node with an event and no grant would otherwise be.
  defp keep({:error, :compromised}), do: {:ok, {:error, :compromised}}
  defp keep({:error, reason}), do: {:error, reason}
  defp keep({:ok, answer}), do: {:ok, {:ok, answer}}

  defp committed({:ok, reply}), do: reply
  defp committed({:error, reason}), do: {:error, reason}

  @doc """
  Trades an enrollment's nonce for the node's runtime token and credential.

  `node` is **not** in the request: it is the node the overlay ingress resolved
  from the address the gateway attributed to the connection
  (`Sixnet.Overlay.Ingress`), which is what makes "a different node
  presented this nonce" a fact rather than a claim. `request` carries the two
  things the sandbox was started with, `enrollment_id` and `nonce`.

  `{:ok, %{node_id:, runtime_token:, node_credential:, config:}}` — see
  `t:exchanged/0`. The two secrets are handed over **once**; what is kept is
  `nodes.node_credential_hash`, the token's `jti`, and an hour of encrypted
  `enrollment_material` so a lost response can be retried.

  A retry inside that hour re-reads the material and appends nothing. See "The
  exchange, and the hour it is idempotent for" above for why each third of the
  idempotency key is there.

  The refusals:

    * `:refused` — the nonce does not match, the enrollment names no node yet,
      its node has been revoked, or it is in a state that has nothing to trade
      (`minting`, `issued`, `expired`, `refused`). Nothing is written and the
      state does not move; the answer is identical whatever the enrollment says
      about itself, and identical again for an enrollment id that names no row.
    * `:compromised` — a DIFFERENT node presented a nonce that is correct.
      Somebody read it out of a sandbox's environment; the attempt is appended
      with the presenting node named and its own key recorded as evidence, and
      nothing afterwards can talk the enrollment back into a good state. Past
      the exchange the fold absorbs it and the row stays `exchanged` — the
      material has already been handed over, and the event is the record of who
      came looking for it a second time.
    * `:organization_closed` — the enrollment is a machine's or a runtime's,
      and its network is closed. Nothing is written, and the same exchange is
      good again once the network reopens.
    * `:material_purged` — the enrollment is already `exchanged` and its hour is
      up. There is nothing left to be idempotent with, so the runtime re-enrols
      rather than being handed a second credential nobody could revoke.
  """
  @spec exchange(Node.t(), exchange_request()) ::
          {:ok, exchanged()}
          | {:error, :refused | :compromised | :organization_closed | :material_purged | term()}
  def exchange(%Node{} = node, %{enrollment_id: enrollment_id, nonce: nonce})
      when is_binary(nonce) do
    # Orgless, like `register/1` and for the same reason: the caller carries no
    # scope. Here the tenant claim is the nonce — it is unique
    # installation-wide, and nothing below trusts the id on its own.
    case Repo.get(Enrollment, enrollment_id) do
      nil ->
        Logger.warning(
          "overlay exchange named an enrollment that does not exist - " <>
            "enrollment_id: #{enrollment_id}, node_id: #{node.id}"
        )

        {:error, :refused}

      %Enrollment{id: id, organization_id: org_id} = enrollment ->
        committed(
          AfterCommit.transact(fn ->
            scope = actor(Repo.get!(Network, org_id))

            with :ok <- NodeSubject.lock(scope, subject(enrollment)),
                 :ok <-
                   Ledger.lock_now(EnrollmentEvent.ledger_spec(), id, Repo,
                     organization_id: org_id
                   ) do
              # Re-read UNDER the lock: two retries of a lost response would
              # otherwise both read `registered` and both mint.
              keep(trade(Repo.get!(Enrollment, id), node, nonce))
            end
          end)
        )
    end
  end

  @doc """
  Says what an enrolment is for, to a device that brings it: every network
  presenting it would put the device in.

  A device that is on the network already is asked to agree before it is given
  to a second tenant (`attach/2`), and what it agrees to has to come from here:
  the enrolment's material names no network, and a name written into the file
  it came in is whatever the file's author wrote. `node` and the nonce are
  proved as `attach/2` proves them.

  Answers `{:ok, described}`:

    * `enrollment_id`, and `network_id`, `network_name` and `network_slug` of
      the enrolment's own network;
    * `person` - whether the enrolment is a person's. A person's device is in
      every network the person belongs to, and follows them: it is given an
      address in one they join later, and loses it in one they leave
      (`Sixnet.Overlay.UserGrants`). A machine's is in its own network only;
    * `networks` - each network the device would be in, as `id`, `name` and
      `slug`, the enrolment's own first. For a person these are the ones they
      belong to now, the platform's own left out as it is when the device is
      granted, whether or not a gateway stands there yet: a registration
      places one where there is none. One that asks for approval is among them,
      and there the device waits (`Sixnet.Overlay.DeviceApproval`).

  It changes nothing: the enrolment is not spent, nothing is claimed,
  and a nonce another device has used is not recorded as taken until it is
  presented to `attach/2`. Each answer is logged, with the device that asked.

  It answers only for an enrolment `attach/2` could still take: issued, not
  expired, bound to no device, not a runtime's, a computer's or the
  platform's, and for a network that is open. An enrolment's string outlives
  its use, and is not a lasting key to what its person belongs to.

  The refusals, in the order `attach/2` comes to them:

    * `:refused` — says no more than its name: there is no such enrolment, the
      nonce is not its nonce, or it can be presented by nobody any more.
    * `:organization_closed` — any other enrolment, whose network is closed. The
      same question is answered once the network reopens.
  """
  @spec describe(Node.t(), exchange_request()) ::
          {:ok,
           %{
             enrollment_id: Ecto.UUID.t(),
             network_id: Ecto.UUID.t(),
             network_name: String.t(),
             network_slug: String.t(),
             person: boolean(),
             networks: [%{id: Ecto.UUID.t(), name: String.t(), slug: String.t()}]
           }}
          | {:error, :refused | :organization_closed}
  def describe(%Node{} = node, %{enrollment_id: enrollment_id, nonce: nonce})
      when is_binary(nonce) do
    with %Enrollment{nonce_hash: nonce_hash} = enrollment when is_binary(nonce_hash) <-
           Repo.get(Enrollment, enrollment_id),
         true <- Plug.Crypto.secure_compare(hash(nonce), nonce_hash),
         :ok <- presentable(enrollment),
         :ok <- open(enrollment.organization_id),
         %Network{} = home <- Repo.get(Network, enrollment.organization_id) do
      networks = [home | Enum.reject(belonged_to(enrollment), &(&1.id == home.id))]

      Logger.info(
        "overlay describe answered - enrollment_id: #{enrollment.id}, node_id: #{node.id}, " <>
          "state: #{enrollment.state}, networks: #{length(networks)}"
      )

      {:ok,
       %{
         enrollment_id: enrollment.id,
         network_id: home.id,
         network_name: home.name,
         network_slug: home.slug,
         person: not is_nil(enrollment.user_id),
         networks: for(network <- networks, do: Map.take(network, [:id, :name, :slug]))
       }}
    else
      {:error, :organization_closed} ->
        Logger.info(
          "overlay describe named an enrollment for a closed network - " <>
            "enrollment_id: #{enrollment_id}, node_id: #{node.id}"
        )

        {:error, :organization_closed}

      _no ->
        Logger.warning(
          "overlay describe named no enrollment, not with its nonce, or one that " <>
            "cannot be presented any more - " <>
            "enrollment_id: #{enrollment_id}, node_id: #{node.id}"
        )

        {:error, :refused}
    end
  end

  # Whether `attach/2` could still take the enrolment from a device: the
  # clause of `attach_bound/2` that claims, without its locks. A spent,
  # expired or ended one, and one that is never attached, has nothing to say.
  defp presentable(
         %Enrollment{state: :issued, node_id: nil, case_runtime_id: nil, computer_id: nil} =
           enrollment
       ) do
    if live?(enrollment), do: admitted(enrollment), else: {:error, :refused}
  end

  defp presentable(%Enrollment{}), do: {:error, :refused}

  # The networks the enrolment's person belongs to, by name: where their
  # device comes to be (`grant_organizations/1`, and the reconciliation a
  # registration queues for the ones with no gateway yet). None for a
  # machine's.
  defp belonged_to(%Enrollment{user_id: nil}), do: []

  defp belonged_to(%Enrollment{user_id: user_id}) do
    platform = Network.platform_id()

    Subject
    |> Repo.get(user_id)
    |> Sixnet.Subjects.networks_of()
    |> Enum.reject(&(&1.id == platform))
  end

  @doc """
  Gives a device that is already on the network to a second tenant.

  An enrolment is a tenant saying "a device may join here as this person". A
  new device joins by registering with the enrolment's key. One that is on the
  network already has a key and must not register again, so it brings the
  enrolment here instead. `node` is the device, proved by the address the
  gateway attributed to it and by its own credential. The nonce is the
  tenant's word. The device keeps its one key and its one credential, and gets
  the addresses this tenant gives the person, beside the ones it has.

  The node is claimed for the enrolment's tenant (`Sixnet.Overlay.Nodes.claim/3`),
  the enrolment is spent, and the grants a registration would queue are queued,
  in one transaction. After it commits the enrolment's unused pre-auth key is
  withdrawn from the head, which is not otherwise told: the device is the one
  it knows, and its World is rendered again as its grants arrive.

  Answers `{:ok, %{node_id:, network_id:}}`. Asking again with the enrolment
  this device was attached by answers the same and changes nothing, so a lost
  response can be retried.

  The refusals, none of which says more than its name:

    * `:refused` — there is no such enrolment, the nonce is not its nonce, or it
      is spent, expired or ended; the device is revoked; the person, machine or
      membership it names is gone. Nor is everything attachable. A runtime's or
      a computer's enrolment is for the guest it was made for, the platform's is
      for its gateway, and a device that is the platform's, a runtime's or a
      computer's is nobody else's to have.
    * `:compromised` — another device has it. Whoever has a nonce that is
      right but not theirs took it from somewhere, so this is recorded as
      `exchange/2` records it.
    * `:already_claimed` — the device is this tenant's already, by another
      enrolment. Changing whose it is there starts with revoking it there. An
      enrolment made with `replace: true` is taken where the device is the same
      machine's node ("A device that is the machine's node already").
    * `:organization_closed` — the enrolment's network is closed.

  And two that are no refusals: `:render_busy`, where the claim waited five
  seconds for the render lock and did not have it
  (`Sixnet.Overlay.Nodes.claim/3`), and `{:revocation_orgs_changed, node_id}`,
  where the device was given a place in another network three times over while
  this took its locks. Nothing is written and the enrolment is not spent, so
  the same attach is good again.

  ## A device that is the machine's node already

  An enrolment made with `replace: true` may be brought by a device that is the
  machine's node now. The tenant's claim on it is renewed
  (`Sixnet.Overlay.Nodes.claim_or_renew/4`): the older one ends and the new one
  is made in this transaction. Its place in the network ends and is given back
  in it too, at the address and the name it had, so no World is rendered
  without it and the answer still reaches the device. What was declared on the
  place ends with the older claim, as when a tenant lets a device go.

  The machine may have other nodes, so the job that takes the older ones out is
  queued as for any device (`Sixnet.Overlay.ReplacementWorker`). The renewed
  claim is the newest, so this device is never one of them.
  """
  @spec attach(Node.t(), exchange_request()) ::
          {:ok, %{node_id: Ecto.UUID.t(), network_id: Ecto.UUID.t()}}
          | {:error,
             :refused
             | :compromised
             | :already_claimed
             | :organization_closed
             | :render_busy
             | term()}
  def attach(%Node{} = node, %{enrollment_id: enrollment_id, nonce: nonce})
      when is_binary(nonce) do
    case Repo.get(Enrollment, enrollment_id) do
      nil ->
        Logger.warning(
          "overlay attach named an enrollment that does not exist - " <>
            "enrollment_id: #{enrollment_id}, node_id: #{node.id}"
        )

        {:error, :refused}

      %Enrollment{id: id, organization_id: org_id} = enrollment ->
        replacement = Enrollments.replacement(enrollment)

        attached =
          Nodes.with_fresh_orgs(fn ->
            committed(
              AfterCommit.transact(fn ->
                scope = actor(Repo.get!(Network, org_id))

                # The same locks in the same order as `exchange/2`, and the
                # node's own last (`Nodes.claim/3`).
                with {:ok, renewal} <- lock_to_attach(scope, enrollment, node, replacement),
                     :ok <-
                       Ledger.lock_now(EnrollmentEvent.ledger_spec(), id, Repo,
                         organization_id: org_id
                       ) do
                  keep(present(Repo.get!(Enrollment, id), node, nonce, renewal))
                end
              end)
            )
          end)

        with {:ok, {answer, spent_key_id}} <- attached do
          :ok = withdraw(spent_key_id)
          {:ok, answer}
        end
    end
  end

  # An enrolment that replaces may end the claim the device has, and its places
  # with it, so every organization the device is in is locked with the
  # enrolment's own.
  defp lock_to_attach(scope, enrollment, _node, nil) do
    with :ok <- NodeSubject.lock(scope, subject(enrollment)), do: {:ok, nil}
  end

  defp lock_to_attach(_scope, %Enrollment{organization_id: org_id}, node, replacement) do
    beside = Nodes.revocation_org_ids(node.id)

    with :ok <- NodeSubject.lock_machine_organizations([org_id], beside),
         do: {:ok, Map.put(replacement, :locked, MapSet.new([org_id | beside]))}
  end

  # The nonce first and one answer for a wrong one, as in `trade/3`.
  defp present(%Enrollment{} = enrollment, %Node{} = node, nonce, renewal) do
    if Plug.Crypto.secure_compare(hash(nonce), enrollment.nonce_hash) do
      attach_bound(enrollment, node, renewal)
    else
      Logger.warning(
        "overlay attach presented the wrong nonce - " <>
          "enrollment_id: #{enrollment.id}, node_id: #{node.id}"
      )

      {:error, :refused}
    end
  end

  defp attach_bound(%Enrollment{state: :compromised}, _node, _renewal),
    do: {:error, :compromised}

  defp attach_bound(
         %Enrollment{node_id: bound} = enrollment,
         %Node{id: presenting} = node,
         _renewal
       )
       when is_binary(bound) and bound != presenting,
       do: compromise_exchange(enrollment, node)

  # This device's own. The answer again while the claim it made still stands,
  # and not once the tenant has taken the device back.
  defp attach_bound(%Enrollment{node_id: bound} = enrollment, %Node{}, _renewal)
       when is_binary(bound) do
    if Enum.any?(NodeClaims.live(bound), &(&1.enrollment_id == enrollment.id)),
      do: {:ok, {attached(enrollment, bound), nil}},
      else: {:error, :refused}
  end

  defp attach_bound(
         %Enrollment{state: :issued, case_runtime_id: nil, computer_id: nil} = enrollment,
         %Node{} = node,
         renewal
       ) do
    with true <- live?(enrollment) || {:error, :refused},
         :ok <- admitted(enrollment),
         :ok <- open(enrollment.organization_id),
         do: claim(enrollment, node, renewal)
  end

  defp attach_bound(%Enrollment{}, _node, _renewal), do: {:error, :refused}

  # The claim, then the enrolment it spends, then what a registration owes
  # (`bind/2`). `exchanged` as well as `registered`, because the nonce is spent
  # and there is nothing to trade it for: the device has its credential.
  defp claim(%Enrollment{} = enrollment, %Node{} = node, renewal) do
    network = Repo.get!(Network, enrollment.organization_id)
    actor = actor(network)

    attrs =
      enrollment
      |> subject()
      |> Map.merge(%{name: node_name(enrollment), enrollment_id: enrollment.id})
      |> claim_expiry(enrollment)

    with {:ok, {how, node}} <- Nodes.claim_or_renew(actor, node, attrs, renewal),
         {:ok, bound, registered_event_id} <-
           Enrollments.register_returning(actor, enrollment, %{
             node_id: node.id,
             node_key: open_key(node.id),
             machine_key: machine_key(node.id),
             head_node_id: node.head_node_id
           }),
         {:ok, spent} <- Enrollments.exchange(actor, bound),
         :ok <- ReplacementWorker.enqueue(spent),
         :ok <- place_again(how, actor, node, network, enrollment, registered_event_id),
         :ok <- enqueue_grants(node.id, grant_organizations(enrollment), registered_event_id),
         :ok <- reconcile_person(enrollment) do
      {:ok, {attached(enrollment, node.id), enrollment.preauth_key_id}}
    else
      {:error, reason}
      when reason in [:node_not_active, :node_not_shareable, :subject_not_in_organization] ->
        {:error, :refused}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The place a renewed claim's end took, given back before the commit. It is
  # what the queued grant would do, and that one then finds nothing to do. A
  # network with no prefix has given nobody a place yet. A place a link made and
  # ended is the link's to bring back, and is left as the queued grant leaves it.
  defp place_again(:claimed, _actor, _node, _network, _enrollment, _event_id), do: :ok
  defp place_again(:renewed, _, _, %Network{overlay_prefix: nil}, _, _), do: :ok

  defp place_again(:renewed, actor, node, network, enrollment, event_id) do
    opts = [causation_id: event_id, owner_id: enrollment.machine_id]

    case Grants.ensure_in_transaction(actor, node, network, opts) do
      {:ok, _place} -> :ok
      {:error, :obsolete} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # The machine key the device registered with, so that the head presenting this
  # enrolment's key later is held to the same device (`mismatched_key/2`).
  defp machine_key(node_id) do
    Repo.one(
      from(enrollment in Enrollment,
        where: enrollment.node_id == ^node_id and not is_nil(enrollment.machine_key),
        order_by: [asc: enrollment.inserted_at, asc: enrollment.id],
        limit: 1,
        select: enrollment.machine_key
      )
    )
  end

  # The platform's network is its gateway's, and no device a tenant has may have
  # a place there. A machine made for a computer is its computer's, whoever
  # minted this.
  defp admitted(%Enrollment{organization_id: org_id, machine_id: machine_id}) do
    cond do
      org_id == Network.platform_id() -> {:error, :refused}
      is_nil(machine_id) -> :ok
      is_nil(Repo.get!(Subject, machine_id).computer_id) -> :ok
      true -> {:error, :refused}
    end
  end

  defp attached(%Enrollment{organization_id: org_id}, node_id),
    do: %{node_id: node_id, network_id: org_id}

  # ── The exchange state machine ────────────────────────────────────────────

  # The nonce FIRST, ahead of every other clause. A caller holding an
  # enrollment id and nothing else must not be able to learn what state that
  # enrollment is in, so a wrong nonce gets one answer whatever it says.
  defp trade(%Enrollment{} = enrollment, %Node{} = node, nonce) do
    if Plug.Crypto.secure_compare(hash(nonce), enrollment.nonce_hash) do
      trade_bound(enrollment, node)
    else
      Logger.warning(
        "overlay exchange presented the wrong nonce - " <>
          "enrollment_id: #{enrollment.id}, node_id: #{node.id}"
      )

      {:error, :refused}
    end
  end

  # Already compromised: the record exists and nothing is added to it, exactly
  # as `decide/2` decides for a registration.
  defp trade_bound(%Enrollment{state: :compromised}, _node), do: {:error, :compromised}

  # No binding yet. The nonce is right, so this is the sandbox arriving before
  # the head's registration callback landed rather than an intruder — refused,
  # and refused without a record, because there is nothing wrong with it.
  defp trade_bound(%Enrollment{node_id: nil}, _node), do: {:error, :refused}

  defp trade_bound(%Enrollment{node_id: bound} = enrollment, %Node{id: presenting} = node)
       when bound != presenting,
       do: compromise_exchange(enrollment, node)

  defp trade_bound(%Enrollment{state: state} = enrollment, %Node{} = node)
       when state in [:registered, :exchanged] do
    cond do
      # Revocation is terminal and terminal everywhere. The reducer would
      # absorb the events anyway, which is worse than refusing: the node would
      # be handed a credential no row records.
      revoked?(enrollment.node_id) ->
        {:error, :refused}

      closed_to?(enrollment) ->
        {:error, :organization_closed}

      state == :exchanged ->
        replay(enrollment, node)

      true ->
        issue_material(enrollment, node)
    end
  end

  # `minting`, `issued`, `expired`, `refused`. Nothing to trade, and the
  # vocabulary stays closed rather than falling to a catch-all.
  defp trade_bound(%Enrollment{}, _node), do: {:error, :refused}

  # A retry of an exchange that already happened. The material IS the answer —
  # minting a second credential would leave the first one live and unrevokable
  # — so an hour past the exchange there is nothing to be idempotent with.
  defp replay(%Enrollment{} = enrollment, %Node{} = node) do
    case Enrollments.fetch_material(enrollment) do
      {:ok, material} -> {:ok, exchanged(node, material)}
      {:error, _expired_or_gone} -> {:error, :material_purged}
    end
  end

  # The exchange proper: the credential, the token where the enrollment names a
  # runtime, the material that makes the next hour idempotent, and the fact.
  # In that order, because each one is what the next is a record of. Then what
  # the node replaces, which is a job's to revoke.
  defp issue_material(%Enrollment{} = enrollment, %Node{} = node) do
    actor = actor(Repo.get!(Network, enrollment.organization_id))
    {credential, credential_hash} = Credentials.mint()

    with {:ok, node} <- Nodes.issue_credential(actor, node, credential_hash),
         {:ok, runtime_token} <- issue_runtime_token(actor, node, enrollment),
         material = %{"node_credential" => credential, "runtime_token" => runtime_token},
         {:ok, _expires_at} <- Enrollments.store_material(enrollment, material),
         {:ok, exchanged} <- Enrollments.exchange(actor, enrollment),
         :ok <- ReplacementWorker.enqueue(exchanged) do
      {:ok, exchanged(node, material)}
    end
  end

  # Master §6: a runtime token is issued only for an `agent_runs`-owned
  # enrollment. A machine or a user gets a node credential and nothing else.
  defp issue_runtime_token(_actor, _node, %Enrollment{case_runtime_id: nil}), do: {:ok, nil}

  defp issue_runtime_token(actor, %Node{} = node, %Enrollment{} = enrollment) do
    %{jti: jti, token: token} = Credentials.mint_runtime_token()

    with {:ok, _node} <-
           Nodes.issue_token(actor, node, %{
             jti: jti,
             enrollment_id: enrollment.id,
             case_runtime_id: enrollment.case_runtime_id
           }) do
      {:ok, token}
    end
  end

  # Somebody else holding a nonce that is correct. The evidence is the
  # presenting node — named in the reason, because a node id is what an
  # operator can act on — and its own open key, which is what
  # `presented_node_key` means everywhere else on this ledger.
  #
  # Appended in EVERY state, `exchanged` included, exactly as a mismatched key
  # is on a registration (master §6). The fold absorbs it once the enrollment
  # is terminal, so the row may not move; the event is the record, and an
  # attempt nobody wrote down is an attempt nobody can investigate.
  defp compromise_exchange(%Enrollment{} = enrollment, %Node{} = node) do
    organization = Repo.get!(Network, enrollment.organization_id)

    with {:ok, _enrollment} <-
           Enrollments.compromise(
             actor(organization),
             enrollment,
             "a different node presented this enrollment's nonce (#{node.id})",
             open_key(node.id)
           ) do
      {:error, :compromised}
    end
  end

  # Read back inside the same transaction, and identical on a retry: the
  # material is where both secrets come from, so the second answer is the first
  # one re-read rather than a second one composed.
  defp exchanged(%Node{id: node_id}, material) do
    %{
      node_id: node_id,
      runtime_token: material["runtime_token"],
      node_credential: material["node_credential"],
      config: config_document(node_id)
    }
  end

  # The document the renderer has already written, and never one composed here.
  # `nil` is the honest answer for a node the render queued in this very
  # transaction has not reached: master §2.5 says a node serves nothing until it
  # holds a config document, and the long poll is what delivers it.
  defp config_document(node_id) do
    case Store.latest_config(node_id) do
      %NodeConfigRevision{rendered: rendered} -> rendered
      nil -> nil
    end
  end

  @doc """
  Records the key rotation the head is about to commit, or refuses it.

  `:ok` on a rotation recorded and on a repeat of one already recorded —
  idempotent on `new_key`, because a second `key_rotated` would close the
  interval it had just opened and open a second one for the same key.

  Synchronous, and on the head's critical path by design (§4): the head does
  not commit a new key until this has returned, so a node cannot end up
  presenting a key Sixnet has never heard of.

  `{:error, :unknown_node}` when no node carries that head node id, and
  `{:error, :refused}` when the node is revoked or `old_key` is not the
  interval that is currently open. The second is the guard that matters: it is
  what stops a rotation computed against a key the node has already rotated
  away from being applied on top of a newer one.

  `{:error, changeset}`, with a unique constraint's error on `node_key`, when
  `new_key` is on record already and is not this node's open one. A key is
  recorded once in the installation, for the node that first held it, and stays
  recorded when that node moves on from it or is revoked. Nothing is written.

  Both keys are guarded `is_binary/1` and a callback missing either one raises
  rather than being interpreted. A node with no open interval reads `nil`, so a
  rotation carrying `old_key: nil` would match it and rotate a key nobody
  holds — the one input this comparison cannot be trusted with.
  """
  @spec rotate(rotation()) :: :ok | {:error, :unknown_node | :refused | term()}
  def rotate(%{head_node_id: head_node_id, old_key: old_key, new_key: new_key})
      when is_binary(old_key) and is_binary(new_key) do
    case Repo.get_by(Node, head_node_id: head_node_id) do
      nil ->
        {:error, :unknown_node}

      %Node{id: node_id} ->
        # The ordinary meaning of `{:error, _}` holds: it rolls back. A
        # `:refused` has written nothing, and a key on record already is
        # found once the event is appended, so that is undone.
        AfterCommit.transact(fn ->
          with :ok <- Ledger.lock_now(NodeEvent.ledger_spec(), node_id, Repo) do
            rotate_key(Repo.get!(Node, node_id), open_key(node_id), old_key, new_key)
          end
        end)
        |> case do
          {:ok, _node_or_nothing} -> :ok
          {:error, reason} -> {:error, reason}
        end
    end
  end

  # ── The registration state machine ────────────────────────────────────────

  # Already compromised: the record exists and nothing is added to it. A second
  # `compromised` would only lengthen a stream whose fold absorbs it, and an
  # unauthenticated caller must not be able to grow a ledger by retrying.
  defp decide(%Enrollment{state: :compromised}, _callback), do: {:error, :compromised}

  # The keys FIRST, ahead of every state clause below. Master §6: a different
  # node key or machine key for a pre-auth key that is already bound is
  # somebody else holding that key **in any state** — including the states that
  # would otherwise answer with an early `:expired` or `:refused` and write
  # nothing. An enrollment that lapsed an hour ago is exactly the one an
  # attacker would present, and "it had already ended" is not a reason to leave
  # no record of the attempt.
  defp decide(%Enrollment{} = enrollment, callback) do
    scope = actor(Repo.get!(Network, enrollment.organization_id))

    with :ok <- NodeSubject.in_organization(scope, subject(enrollment)) do
      case mismatched_key(enrollment, callback) do
        nil -> decide_listener(enrollment, callback)
        reason -> compromise(enrollment, reason, callback)
      end
    end
  end

  # An enrollment with no binding yet has nothing to disagree with.
  defp mismatched_key(%Enrollment{node_key: nil}, _callback), do: nil

  defp mismatched_key(%Enrollment{node_key: node_key}, %{node_key: presented})
       when node_key != presented,
       do: "a different node key was presented"

  defp mismatched_key(%Enrollment{machine_key: machine_key}, %{machine_key: presented})
       when machine_key != presented,
       do: "a different machine key was presented (#{presented})"

  defp mismatched_key(%Enrollment{}, _callback), do: nil

  # A session that came through the computer listener carries a computer's own
  # node and no other (T-642 J5). After the keys, so a stolen key is still
  # recorded, and before any state can bind.
  defp decide_listener(%Enrollment{} = enrollment, %{computer_listener: true} = callback) do
    case ComputerNodes.computer(enrollment) do
      {:computer, _runner} -> decide_state(enrollment, callback)
      :none -> {:error, :not_a_computer}
    end
  end

  defp decide_listener(%Enrollment{} = enrollment, callback),
    do: decide_state(enrollment, callback)

  defp decide_state(%Enrollment{state: :issued} = enrollment, callback) do
    cond do
      not live?(enrollment) -> {:error, :expired}
      closed_to?(enrollment) -> {:error, :refused}
      true -> bind(enrollment, callback)
    end
  end

  defp decide_state(%Enrollment{state: state} = enrollment, callback)
       when state in [:registered, :exchanged] do
    cond do
      # Revocation is terminal and terminal everywhere
      # (`Sixnet.Overlay.Nodes.revoke/3`), so the enrollment that produced a
      # revoked node is spent whatever it still says about itself. Read from
      # the row: the head presenting the right keys for a seized laptop is the
      # case this exists for, and it is indistinguishable from an ordinary
      # retry anywhere else.
      revoked?(enrollment.node_id) ->
        {:error, :refused}

      enrollment.head_node_id == callback.head_node_id ->
        {:ok, answer(enrollment.node_id, callback)}

      state == :registered ->
        rebind(enrollment, callback)

      true ->
        {:error, :refused}
    end
  end

  defp decide_state(%Enrollment{state: :expired}, _callback), do: {:error, :expired}

  # `:minting` is unreachable through this door — an enrollment with no
  # pre-auth key id cannot be found by one — and is refused rather than left to
  # a catch-all, so the vocabulary stays closed.
  defp decide_state(%Enrollment{state: state}, _callback) when state in [:minting, :refused],
    do: {:error, :refused}

  defp revoked?(node_id), do: Repo.get!(Node, node_id).status == :revoked

  # The first registration: a node, the binding, and the grants enqueued. In
  # that order — the node is what the binding points at, and the grants are
  # deferred to `Sixnet.Overlay.GrantWorker` so the head's synchronous
  # answer no longer waits on the host-index allocation and design §8's edge
  # derivation. Each enqueue is a transactional outbox inside `register/1`'s
  # transaction (it rolls back with the registration), and each carries the
  # `registered` event's id as the grant's causation. One job per
  # organization: a machine's or a case's is its enrollment's, a person's is
  # every organization the person belongs to that has a placed gateway, never
  # the platform organization; home first by convention, though the jobs run
  # concurrently (`grant_organizations/1`). The organizations the person joined
  # that have no gateway yet are `reconcile_person/1`'s: their first device is
  # what brings a gateway there.
  # `answer(node.id, callback)` is unchanged: an ungranted node has no World,
  # so it already returns `world: nil`.
  defp bind(%Enrollment{} = enrollment, callback) do
    organization = Repo.get!(Network, enrollment.organization_id)
    actor = actor(organization)

    with {:ok, node} <- enroll(actor, enrollment, callback),
         {:ok, _enrollment, registered_event_id} <-
           record_returning(actor, enrollment, node.id, callback),
         :ok <- enqueue_grants(node.id, grant_organizations(enrollment), registered_event_id),
         :ok <- reconcile_person(enrollment) do
      {:ok, answer(node.id, callback)}
    end
  end

  # Placing a gateway is three transactions of its own and is not for the
  # head's callback to wait on, so it is queued, in this transaction. The
  # person's lock is held here, which `UserGrants.reconcile/1` relies on.
  defp reconcile_person(%Enrollment{user_id: nil}), do: :ok

  defp reconcile_person(%Enrollment{user_id: user_id}) do
    with {:ok, _job} <- UserGrantWorker.enqueue(user_id), do: :ok
  end

  defp enqueue_grants(node_id, org_ids, registered_event_id) do
    Enum.reduce_while(org_ids, :ok, fn org_id, :ok ->
      case GrantWorker.enqueue(node_id, org_id, registered_event_id) do
        {:ok, _job} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  @doc """
  The organizations a registration is granted in at once.

  A machine's or a case runtime's node belongs where its enrollment does. A
  person's node belongs where the person does: every organization the person
  belongs to that has a placed gateway, never the platform organization
  (`Sixnet.Overlay.UserGrants.organizations_for/1` says why), and always
  the enrollment's home organization. Home first, in organization prefix
  order; the jobs run concurrently, so nothing allocates in that order. One
  node, one grant per organization.

  The organizations the person belongs to that have no gateway yet are not
  here. The registration queues `Sixnet.Overlay.UserGrants.reconcile/1`, which
  places one in each and grants the node there.
  """
  @spec grant_organizations(Enrollment.t()) :: [Ecto.UUID.t()]
  def grant_organizations(%Enrollment{user_id: user_id, organization_id: home})
      when not is_nil(user_id) do
    others =
      Subject
      |> Repo.get!(user_id)
      |> UserGrants.organizations_for()
      |> Enum.map(& &1.id)
      |> Enum.reject(&(&1 == home))

    [home | others]
  end

  def grant_organizations(%Enrollment{organization_id: org_id}), do: [org_id]

  # The same machine, the same keys, a head node id the head has changed its
  # mind about. The node row has to follow it: a World is served BY head node
  # id, so a node still carrying the old one is a node the head cannot look up.
  defp rebind(%Enrollment{node_id: node_id} = enrollment, callback) do
    organization = Repo.get!(Network, enrollment.organization_id)
    actor = actor(organization)

    with {:ok, node} <- Nodes.rebind_head(actor, Repo.get!(Node, node_id), callback.head_node_id),
         {:ok, _enrollment} <- record(actor, enrollment, node.id, callback) do
      {:ok, answer(node.id, callback)}
    end
  end

  defp compromise(%Enrollment{} = enrollment, reason, callback) do
    organization = Repo.get!(Network, enrollment.organization_id)

    with {:ok, _enrollment} <-
           Enrollments.compromise(
             actor(organization),
             enrollment,
             reason,
             callback.node_key
           ) do
      {:error, :compromised}
    end
  end

  defp enroll(actor, %Enrollment{} = enrollment, callback) do
    Nodes.enroll(
      actor,
      enrollment
      |> subject()
      |> Map.merge(%{
        name: node_name(enrollment),
        head_node_id: callback.head_node_id,
        node_key: callback.node_key,
        enrollment_id: enrollment.id
      })
      |> claim_expiry(enrollment)
    )
  end

  # The claim an enrollment makes lapses that long after it is made, if its
  # tenant said how long (`Sixnet.Overlay.ClaimExpiry`).
  defp claim_expiry(attrs, %Enrollment{claim_expires_in: nil}), do: attrs

  defp claim_expiry(attrs, %Enrollment{claim_expires_in: seconds}) when is_integer(seconds),
    do: Map.put(attrs, :claim_expires_at, DateTime.add(DateTime.utc_now(), seconds, :second))

  defp record(actor, %Enrollment{} = enrollment, node_id, callback) do
    Enrollments.register(actor, enrollment, binding(node_id, callback))
  end

  # `record/4`, and the id of the `registered` event it appended — the causation
  # the deferred grant carries (`Sixnet.Overlay.GrantWorker`). `bind/2` needs
  # it; `rebind/2` does not and stays on `record/4`.
  defp record_returning(actor, %Enrollment{} = enrollment, node_id, callback) do
    Enrollments.register_returning(actor, enrollment, binding(node_id, callback))
  end

  defp binding(node_id, callback) do
    %{
      node_id: node_id,
      node_key: callback.node_key,
      machine_key: callback.machine_key,
      head_node_id: callback.head_node_id
    }
  end

  # Read back inside the same transaction, so an answer describes the state
  # this call is about to commit and not the one before it.
  #
  # One rule, and it covers both of the `nil` cases the `@doc` names: a stored
  # World belongs to the head node id it was rendered for, and this answer
  # carries it only while that is the id being asked about. A first
  # registration has no World at all; a rebind — and every retry of one until
  # the render lands — has one that names the id the head has just abandoned,
  # which is not this registration's World however recent it is.
  defp answer(node_id, %{head_node_id: head_node_id}) do
    world =
      case Store.latest_world(node_id) do
        %WorldRevision{rendered: %{"head_node_id" => ^head_node_id}} = world -> world
        _stale_or_missing -> nil
      end

    %{node_id: node_id, world: world}
  end

  # A pre-auth key with no expiry recorded is not live: the head always mints
  # with `expiration=10m` (master §2.3), so a missing one means the `issued`
  # event was written by something that was not the head.
  defp live?(%Enrollment{preauth_expires_at: nil}), do: false

  defp live?(%Enrollment{preauth_expires_at: expires_at}),
    do: DateTime.after?(expires_at, DateTime.utc_now())

  defp subject(%Enrollment{machine_id: id}) when not is_nil(id), do: %{machine_id: id}
  defp subject(%Enrollment{user_id: id}) when not is_nil(id), do: %{user_id: id}
  defp subject(%Enrollment{case_runtime_id: id}) when not is_nil(id), do: %{case_runtime_id: id}

  # The head's callback carries no name (master §2.3), so the node is named
  # after whoever it belongs to. Slugified, because the name is what
  # `Sixnet.Overlay.Grants` mints the DNS label from, and a label is what an
  # operator types.
  defp node_name(%Enrollment{machine_id: id}) when not is_nil(id) do
    machine = Repo.get!(Subject, id)
    slug(machine.label || "machine")
  end

  # A person's node is named after the machine and the person —
  # `harbor.ada` — each segment slugged on its own so the dot between them
  # is the only dot in the name. An enrollment minted before the user door
  # carried a label is named after the person alone, as it always was.
  defp node_name(%Enrollment{user_id: id, machine_label: label}) when not is_nil(id) do
    %Subject{kind: "user", label: person_label} = Repo.get!(Subject, id)
    person = slug(person_label || "person")

    case label do
      nil -> person
      label -> "#{slug(label)}.#{person}"
    end
  end

  defp node_name(%Enrollment{case_runtime_id: id}) when not is_nil(id) do
    %Subject{kind: "runtime", label: label} = Repo.get!(Subject, id)
    slug(label || "case-runtime")
  end

  defp slug(name) do
    case Slug.slugify(name) do
      "" -> "node"
      slug -> slug
    end
  end

  # No human, and nothing to pretend otherwise with. The head is authenticated
  # by the shared secret at the controller; the state machine above is the
  # authorization.
  defp actor(%{id: _} = organization),
    do: Actor.system(:overlay_head, network_id: organization.id)

  # ── The rotation ──────────────────────────────────────────────────────────

  defp rotate_key(%Node{status: :revoked}, _open, _old_key, _new_key), do: {:error, :refused}

  # Already there. The head did not hear the answer and asked again.
  defp rotate_key(%Node{}, new_key, _old_key, new_key), do: {:ok, :unchanged}

  defp rotate_key(%Node{} = node, old_key, old_key, new_key),
    do: Nodes.rotate_key(Actor.system(:overlay_head), node, old_key, new_key)

  # The open interval is neither the key being replaced nor the one replacing
  # it — a rotation computed against a key this node has already rotated away
  # from, and applying it would close an interval the head knows nothing about.
  defp rotate_key(%Node{}, _open, _old_key, _new_key), do: {:error, :refused}

  defp open_key(node_id) do
    Repo.one(
      from(key in NodeKey,
        where: key.node_id == ^node_id and is_nil(key.active_until),
        select: key.node_key
      )
    )
  end
end
