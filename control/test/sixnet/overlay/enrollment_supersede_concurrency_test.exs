defmodule Sixnet.Overlay.EnrollmentSupersedeConcurrencyTest do
  @moduledoc """
  `create_for_runtime/2` supersedes on real connections, not sandboxed ones.

  The supersede reads a runtime's live enrollments **without** a lock and then
  takes each one's lock and reads it again, so there is a window, and the thing
  that moves inside it is the enrollment's own earlier mint: a `minting` row
  whose head call finally answered becomes `issued`, and picks up a pre-auth
  key the first read never saw. Expiring it and then withdrawing the key off
  the struct from before the lock leaves that key live on the head with no
  enrollment left that could present it — an orphan nothing sweeps, because
  the only row that named it is already `expired`.

  A sandboxed test cannot see any of that: every process shares one connection,
  so `pg_advisory_xact_lock` is re-entrant and never blocks. This runs
  unsandboxed, the way `Sixnet.Overlay.EnrollmentFlowConcurrencyTest` does,
  and deletes the organization it committed, which takes the runtime, the
  enrollments and the events with it.

  The interleaving is forced rather than raced. A holder takes the enrollment's
  ledger lock and keeps it; the superseding call is started and blocks on that
  lock, which it can only reach after its unlocked read; the holder then issues
  the enrollment and commits. What the head is asked to withdraw afterwards is
  the whole assertion.

  Any Oban job these writes queue is committed too, and `Sixnet.Unboxed`
  takes it back out.
  """

  use ExUnit.Case, async: false

  import Sixnet.ActorHelpers

  import Sixnet.AccountsFixtures
  import Sixnet.Unboxed

  alias Ecto.Adapters.SQL
  alias Ecto.Adapters.SQL.Sandbox
  alias Sixnet.Overlay.Network
  alias Sixnet.Ledger
  alias Sixnet.Overlay
  alias Sixnet.Overlay.EnrollmentEvent
  alias Sixnet.Overlay.EnrollmentFlow
  alias Sixnet.Overlay.Head.Client
  alias Sixnet.Repo

  @moduletag :capture_log

  # How long to wait for the superseding call to reach the lock it cannot have.
  @blocked_timeout_ms 5_000

  setup do
    discard_commits_on_exit()

    unique = System.unique_integer([:positive])

    {scope, runtime, enrollment} =
      Sandbox.unboxed_run(Repo, fn ->
        scope = workos_user_org_scope_fixture()
        {:ok, _prefix} = Overlay.prefix(network_of(scope))

        runtime =
          Sixnet.OverlayFixtures.case_runtime_fixture(scope, %{
            sprite_name: "sprite-supersede-#{unique}"
          })

        {:ok, enrollment} =
          Overlay.mint_enrollment(scope, %{
            case_runtime_id: runtime.id,
            nonce_hash: "sha256:supersede-#{unique}"
          })

        {scope, runtime, enrollment}
      end)

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        Repo.delete!(Repo.get!(Network, scope.network_id))
      end)
    end)

    %{scope: scope, runtime: runtime, enrollment: enrollment, unique: unique}
  end

  test "a mint that lands under the lock is superseded with the key it now holds", ctx do
    test_pid = self()

    Req.Test.stub(Client, fn conn ->
      case conn.method do
        "POST" ->
          Req.Test.json(conn, %{
            "preAuthKey" => %{"id" => "pak-new-#{ctx.unique}", "key" => "hskey-#{ctx.unique}"}
          })

        "DELETE" ->
          send(test_pid, {:withdrew, conn.query_string})
          Plug.Conn.send_resp(conn, 200, "{}")
      end
    end)

    holder = hold_lock(ctx)
    assert_receive {:holding, ^holder}, @blocked_timeout_ms

    superseding =
      Task.async(fn ->
        Sandbox.unboxed_run(Repo, fn ->
          EnrollmentFlow.create_for_runtime(ctx.scope, ctx.runtime)
        end)
      end)

    # It has read the runtime's live enrollments — the read that precedes the
    # lock is the only way to be waiting on it — and it saw a `minting` row
    # with no key id at all.
    await_blocked_on_advisory_lock()

    send(holder, :issue)
    assert_receive {:issued, ^holder}, @blocked_timeout_ms

    assert {:ok, %{enrollment: fresh}} = Task.await(superseding, 30_000)
    assert fresh.id != ctx.enrollment.id

    superseded = unboxed(fn -> Repo.reload!(ctx.enrollment) end)
    assert superseded.state == :expired
    assert superseded.preauth_key_id == "pak-slow-#{ctx.unique}"

    # The whole point: the key the enrollment picked up while the supersede was
    # waiting for its lock is the key the head is asked to take back.
    withdrawn = "id=pak-slow-#{ctx.unique}"
    assert_received {:withdrew, ^withdrawn}
  end

  # Holds the enrollment's ledger lock in a transaction of its own until it is
  # told to issue, which it does under that same lock — exactly as the mint's
  # own guarded `issued` append would.
  defp hold_lock(ctx) do
    test_pid = self()

    spawn_link(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        Repo.transact(fn ->
          :ok =
            Ledger.lock_now(EnrollmentEvent.ledger_spec(), ctx.enrollment.id, Repo,
              organization_id: ctx.enrollment.organization_id
            )

          send(test_pid, {:holding, self()})

          receive do
            :issue ->
              Overlay.issue_enrollment(
                ctx.scope,
                ctx.enrollment,
                "pak-slow-#{ctx.unique}",
                DateTime.add(DateTime.utc_now(), 600, :second)
              )
          end
        end)
      end)

      send(test_pid, {:issued, self()})
    end)
  end

  # An advisory lock somebody is waiting on. Nothing else in a `async: false`
  # module is holding one, so the waiter is the superseding call.
  #
  # `pg_locks` is cluster-wide, so the probe is scoped to this connection's own
  # database: a partitioned suite run, or anything else sharing the cluster,
  # would otherwise answer this question with somebody else's lock.
  @waiting_advisory_locks """
  SELECT count(*) FROM pg_locks
  WHERE locktype = 'advisory'
    AND NOT granted
    AND database = (SELECT oid FROM pg_database WHERE datname = current_database())
  """

  defp await_blocked_on_advisory_lock(deadline \\ nil) do
    deadline = deadline || System.monotonic_time(:millisecond) + @blocked_timeout_ms

    waiting =
      unboxed(fn ->
        %{rows: [[count]]} = SQL.query!(Repo, @waiting_advisory_locks, [])
        count
      end)

    cond do
      waiting > 0 ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        flunk("nothing blocked on the lock")

      true ->
        # A spin on a real connection is a query per pass; this is a wait, so
        # it is spelled as one.
        Process.sleep(5)
        await_blocked_on_advisory_lock(deadline)
    end
  end

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)
end
