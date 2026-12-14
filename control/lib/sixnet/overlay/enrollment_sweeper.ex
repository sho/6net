defmodule Sixnet.Overlay.EnrollmentSweeper do
  @moduledoc """
  Every minute: ends the enrollments that stopped moving, and purges the
  exchange material whose hour is up.

  `Sixnet.Overlay.EnrollmentFlow.create_for_runtime/2` appends `minting`,
  calls the head with no transaction open behind it, and appends `issued`. That
  is the only safe shape — the head's answer takes as long as it takes and a
  transaction held across it is a lock on an enrollment nobody can bound — and
  it leaves two rows nothing else will ever finish:

    * **`minting`** past two minutes. Either the VM died between the append and
      the head's answer, or the head never answered. There is no key id on the
      row, so there is nothing to withdraw and nothing a retry could confuse
      itself with; the enrollment is simply over. Two minutes because the head
      call is bounded at thirty seconds (`Sixnet.Overlay.Head.Client`) — a
      row still `minting` four bounds later is not a call in flight.
    * **`issued`** past `preauth_expires_at`. A pre-auth key was minted and no
      machine ever presented it. The enrollment is ended first and the key is
      withdrawn afterwards — see "The order is expiry, then withdrawal" below.

  And `enrollment_material`, which is not an enrollment state at all: the
  runtime token and node credential an exchange handed out live encrypted for
  an hour so a lost response can be retried, and then they go
  (`Sixnet.Overlay.Enrollments.sweep_material/1`, whose docs say S3 arms
  it — this is that). It is swept here rather than in a worker of its own
  because it is the same clock and the same aggregate; a second cron entry
  would be a second thing to notice had stopped.

  ## Every decision is taken twice, on the same predicate both times

  The pass reads its candidates without a lock and then, for each one, takes
  the enrollment's own ledger lock and reads it again. Between the two reads a
  head registration may have arrived — S2's callback binds an `issued`
  enrollment straight to `registered`, and `registered` is not terminal, so an
  `expired` appended on top of it would end an enrollment whose node is at that
  moment joining the network. The re-read under the lock is what makes that
  impossible rather than unlikely, and it is why this is a loop of small
  transactions rather than one `update_all`.

  What the re-read asserts is the **whole** of the arm that selected the row,
  not just that the state is one this worker sweeps. The two arms overlap in
  their states and not in their predicates: a row selected as `minting` because
  it was two minutes old can be `issued` by the time the lock is taken — the
  head answered, `create_for_runtime/2` recorded the key — and it is then an
  enrollment with a fresh ten-minute window, selected on a predicate that no
  longer describes it. Re-asserting "state is `minting` or `issued`" would end
  it; re-asserting the minting arm in full keeps it. So the arm travels with
  the row from the select to the re-read.

  ## The order is expiry, then withdrawal

  The append is committed **before** the head is asked to withdraw the key, and
  the withdrawal happens outside every transaction — a network call held across
  one is a lock on an enrollment for as long as the head takes to answer.

  That order is what the crash window decides. Withdrawing first and dying
  leaves a LIVE `issued` enrollment whose key nothing can present: the row says
  a machine may still join and the head says it may not, and the next sweep will
  not reach it until its own expiry. Expiring first and dying leaves the
  opposite — an already-`expired` enrollment and an orphaned key, which nothing
  can present either, because the guarded append that would honour it has
  already refused. One of those is a contradiction and the other is a key that
  dies at its own ten-minute expiry.

  It is also what makes the guard mean something. The pass selects without a
  lock; between the select and the locked re-read a head registration may have
  arrived, and the enrollment is kept. Withdrawing before that re-read would
  have taken the key away from the node that was at that moment joining on it.
  Only an expiry that actually committed withdraws.

  ## A refusal from the head does not hold an expiry back

  `delete_preauth_key/1` is idempotent and treats a 404 as success, so a
  failure here is the head being unreachable or broken. The enrollment is
  expired anyway and the orphaned key dies at its own ten-minute expiry, which
  is what the short TTL is for; `ephemeral` answers a different question — it
  decides whether the head forgets the NODE that used a key, not when an unused
  key dies. The alternative — leaving the row `issued` — would mean re-sweeping
  it every minute for as long as the head stayed broken, and still not
  withdrawing the key.

  ## A pass is bounded

  At most 500 enrollments, oldest id first. A stable prefix that advances
  rather than a sample that reshuffles: what a pass does not reach is still due
  on the next one, a minute later.
  """

  use Oban.Worker,
    queue: :overlay,
    max_attempts: 3,
    unique: [period: 60, states: [:available, :scheduled, :executing]]

  import Ecto.Query

  alias Sixnet.Actor
  alias Sixnet.Ledger
  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Overlay.EnrollmentEvent
  alias Sixnet.Overlay.Enrollments
  alias Sixnet.Overlay.Head
  alias Sixnet.AfterCommit
  alias Sixnet.Repo

  require Logger

  # How long a `minting` enrollment may sit before it is over. See the
  # moduledoc: four times the head call's own bound.
  @minting_grace_seconds 120

  # A withdrawal is cleanup behind a pass with hundreds of rows still to reach,
  # and the key it withdraws dies at its own ten-minute expiry regardless. Five
  # seconds, so a head that has stopped answering costs the sweep a moment per
  # row rather than the client's full thirty-second bound.
  # `Sixnet.Overlay.EnrollmentFlow` takes the same bound for the same reason.
  @withdraw_timeout_ms 5_000

  # The most one pass will end. See the moduledoc.
  @batch 500

  @doc """
  Sweeps at `now`, and reports what it found.

  `{:ok, %{expired: n, material_purged: m}}`. Both numbers are counts of things
  that were actually written, so a pass with nothing to do answers zeroes
  rather than a failure.

  `now` is a parameter rather than a clock this reads for itself, exactly as
  `Sixnet.Overlay.Enrollments.sweep_material/1` takes one: the two ends of
  every window here are instants, and a test that has to backdate a projection
  column to move one is a test asserting against a database the application
  could not have produced.
  """
  @spec sweep() :: {:ok, %{expired: non_neg_integer(), material_purged: non_neg_integer()}}
  @spec sweep(DateTime.t()) ::
          {:ok, %{expired: non_neg_integer(), material_purged: non_neg_integer()}}
  def sweep(now \\ DateTime.utc_now()) do
    expired = now |> due() |> Enum.count(&end_it(&1, now))
    {purged, nil} = Enrollments.sweep_material(now)

    {:ok, %{expired: expired, material_purged: purged}}
  end

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    {:ok, _counts} = sweep()
    :ok
  end

  # `inserted_at` is when the `minting` append inserted the row, and the
  # projection never moves it afterwards — so it is the mint's own instant,
  # read off the projection rather than out of the stream because a per-pass
  # join to `enrollment_events` would buy the same answer at a higher price.
  defp due(now) do
    Repo.all(
      from(enrollment in Enrollment,
        where:
          (enrollment.state == ^:minting and enrollment.inserted_at <= ^minting_cutoff(now)) or
            (enrollment.state == ^:issued and enrollment.preauth_expires_at <= ^now),
        order_by: [asc: enrollment.id],
        limit: @batch
      )
    )
  end

  defp minting_cutoff(now), do: DateTime.add(now, -@minting_grace_seconds, :second)

  # The arm is read off the state the select found it in, and travels with the
  # row to the locked re-read. See "Every decision is taken twice".
  defp end_it(%Enrollment{state: :issued} = enrollment, now),
    do: expire(enrollment, :issued, now, "the pre-auth key expired")

  defp end_it(%Enrollment{state: :minting} = enrollment, now),
    do: expire(enrollment, :minting, now, "mint never completed")

  # The second read, under the enrollment's own lock, against the same
  # predicate that selected it. Anything else is something written in between,
  # and it is kept.
  #
  # The withdrawal comes after the commit and only on an expiry that actually
  # happened — see "The order is expiry, then withdrawal" — and it withdraws
  # the key the COMMITTED row holds rather than the one read before the lock.
  defp expire(%Enrollment{id: id, organization_id: org_id}, arm, now, reason) do
    AfterCommit.transact(fn ->
      with :ok <-
             Ledger.lock_now(EnrollmentEvent.ledger_spec(), id, Repo, organization_id: org_id),
           {:ok, live} <- still_due(Repo.get(Enrollment, id), arm, now) do
        Enrollments.expire(actor(), live, reason)
      end
    end)
    |> case do
      {:ok, %Enrollment{preauth_key_id: key_id}} ->
        :ok = withdraw(key_id)
        true

      {:error, reason} when reason in [:moved_on, :gone] ->
        false

      {:error, reason} ->
        refusal(id, reason)
    end
  end

  # `Repo.get/2`, because an organization deleted between the select and this
  # read takes its enrollments with it. A row that is gone is not a sweep
  # failure and is not worth a warning.
  defp still_due(nil, _arm, _now), do: {:error, :gone}

  defp still_due(%Enrollment{state: :minting, inserted_at: minted_at} = enrollment, :minting, now) do
    if DateTime.after?(minted_at, minting_cutoff(now)),
      do: {:error, :moved_on},
      else: {:ok, enrollment}
  end

  # A `nil` expiry never satisfied the arm's `<=` and does not satisfy it here:
  # an `issued` event written by something that was not the head is not a key
  # this worker can say has lapsed.
  defp still_due(%Enrollment{state: :issued, preauth_expires_at: nil}, :issued, _now),
    do: {:error, :moved_on}

  defp still_due(
         %Enrollment{state: :issued, preauth_expires_at: expires_at} = enrollment,
         :issued,
         now
       ) do
    if DateTime.after?(expires_at, now), do: {:error, :moved_on}, else: {:ok, enrollment}
  end

  defp still_due(%Enrollment{}, _arm, _now), do: {:error, :moved_on}

  defp refusal(id, reason) do
    Logger.warning(
      "overlay enrollment could not be expired - enrollment_id: #{id}, reason: #{inspect(reason)}"
    )

    false
  end

  # A `minting` enrollment never got a key id, and there is nothing to withdraw.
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

  # No human and no organization: the sweep acts on every tenant's enrollments
  # and the enrollment's own `organization_id` is what the append is scoped by.
  defp actor, do: Actor.new("worker", display: inspect(__MODULE__))
end
