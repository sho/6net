defmodule Sixnet.Overlay.RenderOutboxConcurrencyTest do
  @moduledoc """
  A fact that commits is rendered by a job that starts after its commit, on
  real connections rather than sandboxed ones.

  The outbox queues a render in the fact's own transaction. A render of the
  same node that is already waiting was queued by a transaction that has
  committed, so a queue may start it at any moment, and a fact that relied on
  it while its own transaction was still open is not in the rows that render
  reads. Nothing then renders the node again until the reconciler's next
  minute. Three shapes of that:

    * a path granted while a render of its host is waiting;
    * a path withdrawn while one is, which leaves the path open at the host;
    * two transactions that queue the same node at once.

  Then what keeps that from costing a render per fact, and what it must not
  cost: the jobs a render cancels as it starts, the ones it must leave, and
  that no transaction and no render waits for another because of any of it.

  A sandboxed test shares one connection and cannot hold one transaction open
  across another's commit, so this runs unsandboxed and deletes what it
  committed. This file is also the only place the rule itself is exercised.
  In the sandbox every transaction of a test is inside the one the sandbox
  opened and carries its id, so `enqueue/1` takes a job an earlier
  transaction left waiting for its own and joins it. A change that broke "a
  job another transaction left waiting is not joined" would fail here and
  nowhere in the sandboxed suite.

  It also runs Oban's engine as a deployment does. Under
  `testing: :manual` the engine leaves out the advisory lock a unique insert
  takes, and that lock is what made the second of two concurrent inserts
  insert nothing.

  No queue runs here. `take/2` and `run/1` do what one does: take renders of
  a node that are committed and waiting, mark them executing, and perform
  them.
  """

  use ExUnit.Case, async: false

  import Ecto.Query
  import Sixnet.OverlayFixtures
  import Sixnet.Unboxed

  alias Ecto.Adapters.SQL.Sandbox
  alias Sixnet.AfterCommit
  alias Sixnet.Overlay
  alias Sixnet.Overlay.CAKey
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeConfigRevision
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Overlay.WorldRevision
  alias Sixnet.Repo
  alias Sixnet.Subjects.Subject

  @expires_at ~U[2036-08-28 10:00:00.000000Z]
  @worker inspect(RenderWorker)

  setup_all do
    settings = Application.fetch_env!(:sixnet, Oban)
    :ok = Supervisor.terminate_child(Sixnet.Supervisor, Oban)

    # Nothing here fetches, stages or leads: the test is the queue.
    {:ok, oban} =
      settings
      |> Keyword.merge(
        testing: :disabled,
        queues: false,
        plugins: false,
        peer: false,
        stage_interval: :infinity,
        notifier: Oban.Notifiers.Isolated
      )
      |> Oban.start_link()

    on_exit(fn ->
      ref = Process.monitor(oban)
      Process.exit(oban, :shutdown)
      assert_receive {:DOWN, ^ref, _, _, _}, 5_000
      {:ok, _pid} = Supervisor.restart_child(Sixnet.Supervisor, Oban)
    end)

    :ok
  end

  setup do
    discard_commits_on_exit()
    Req.Test.set_req_test_to_shared()
    stub_head!()

    ctx =
      unboxed(fn ->
        scope = overlay_scope_fixture()
        gateway = gateway_fixture(scope)
        {laptop, _grant} = user_node_fixture(scope)
        {server, _grant} = machine_node_fixture(scope)

        %{
          scope: scope,
          gateway: gateway,
          laptop: laptop,
          server: server
        }
      end)

    on_exit(fn ->
      unboxed(fn ->
        node_ids = [ctx.gateway.node.id, ctx.laptop.id, ctx.server.id]
        machine_ids = Repo.all(from(n in Node, where: n.id in ^node_ids, select: n.machine_id))

        Repo.delete_all(from(n in Node, where: n.id in ^node_ids))
        Repo.delete_all(from(o in Network, where: o.id == ^ctx.scope.network_id))
        Repo.delete_all(from(s in Subject, where: s.id in ^Enum.reject(machine_ids, &is_nil/1)))
        Repo.delete_all(CAKey)
      end)
    end)

    render_everything(ctx)
    ctx
  end

  test "a path granted while a render of its host is waiting reaches the host's World", ctx do
    service = service!(ctx, 20_001)
    render_everything(ctx)

    # The approval commits and leaves a render of the host waiting.
    {:ok, service} = unboxed(fn -> Overlay.approve_service(ctx.scope, service, "ours") end)
    assert length(waiting(ctx.server)) == 1

    # The path is written and its render asked for, and its transaction is
    # still open when the queue starts the render that is waiting.
    {granting, {:ok, _reach}} = held_open(fn -> grant(ctx, service) end)
    assert run_waiting(ctx.server) == 1
    refute shows?(ctx, 20_001)

    commit(granting)
    run_waiting(ctx.server)

    assert shows?(ctx, 20_001)
  end

  test "a path withdrawn while a render of its host is waiting leaves the host's World", ctx do
    service = service!(ctx, 20_002)
    {:ok, service} = unboxed(fn -> Overlay.approve_service(ctx.scope, service, "ours") end)
    {:ok, reach} = unboxed(fn -> grant(ctx, service) end)
    render_everything(ctx)
    assert shows?(ctx, 20_002)

    # Any committed fact about the host leaves a render of it waiting.
    _other = service!(ctx, 20_003)
    assert length(waiting(ctx.server)) == 1

    {withdrawing, {:ok, _reach}} =
      held_open(fn -> Overlay.revoke_reach(ctx.scope, reach, "no longer needed") end)

    assert run_waiting(ctx.server) == 1
    assert shows?(ctx, 20_002)

    commit(withdrawing)
    run_waiting(ctx.server)

    refute shows?(ctx, 20_002)
  end

  test "two transactions that queue the same node at once are both rendered", ctx do
    service = service!(ctx, 20_004)
    {:ok, service} = unboxed(fn -> Overlay.approve_service(ctx.scope, service, "ours") end)
    render_everything(ctx)

    # Both are open, and each has asked for a render of the host.
    {declaring, {:ok, _other}} = held_open(fn -> declare(ctx, 20_005) end)
    {granting, {:ok, _reach}} = held_open(fn -> grant(ctx, service) end)

    # The first commits, and the queue starts its render while the second is
    # still open.
    commit(declaring)
    assert run_waiting(ctx.server) == 1
    refute shows?(ctx, 20_004)

    commit(granting)
    run_waiting(ctx.server)

    assert shows?(ctx, 20_004)
  end

  describe "inside a transaction" do
    test "a second call is given the job the first queued, marked with the transaction", ctx do
      transaction = open()

      assert {:ok, [first]} = within(transaction, fn -> RenderWorker.enqueue([ctx.server.id]) end)
      assert {:ok, [again]} = within(transaction, fn -> RenderWorker.enqueue([ctx.server.id]) end)

      assert again.id == first.id
      assert again.conflict?
      refute first.conflict?

      commit(transaction)

      assert [%Oban.Job{id: id, meta: %{"queued_in" => queued_in}}] = waiting(ctx.server)
      assert id == first.id
      assert queued_in =~ ~r/^\d+$/
    end

    test "a nested transaction and a savepoint carry the outermost transaction's id", ctx do
      transaction = open()
      outermost = within(transaction, &transaction_id/0)

      assert {:ok, [outer]} = within(transaction, fn -> RenderWorker.enqueue([ctx.server.id]) end)

      # A nested `Repo.transaction/1` is the same transaction.
      assert {:ok, {:ok, [joined, nested]}} =
               within(transaction, fn ->
                 Repo.transaction(fn -> RenderWorker.enqueue([ctx.server.id, ctx.laptop.id]) end)
               end)

      assert joined.id == outer.id
      assert joined.conflict?
      refute nested.conflict?

      # A savepoint has an id of its own, and it is not the one written.
      {inner, [joined, lost]} =
        within(transaction, fn ->
          Repo.query!("SAVEPOINT held_back")
          {:ok, jobs} = RenderWorker.enqueue([ctx.laptop.id, ctx.gateway.node.id])
          inner = transaction_id()
          Repo.query!("ROLLBACK TO SAVEPOINT held_back")
          {inner, jobs}
        end)

      assert inner == outermost
      assert joined.id == nested.id
      refute lost.conflict?

      # What the savepoint queued went with it, so the next call queues again.
      assert {:ok, [again]} =
               within(transaction, fn -> RenderWorker.enqueue([ctx.gateway.node.id]) end)

      refute again.conflict?
      refute again.id == lost.id

      commit(transaction)

      for {node, job} <- [{ctx.server, outer}, {ctx.laptop, nested}, {ctx.gateway.node, again}] do
        assert [%Oban.Job{id: id, meta: %{"queued_in" => ^outermost}}] = waiting(node)
        assert id == job.id
      end
    end

    test "a job another transaction left waiting is not joined", ctx do
      {:ok, [waiting]} = unboxed(fn -> Repo.transaction(fn -> enqueue!(ctx.server) end) end)

      transaction = open()
      assert {:ok, [own]} = within(transaction, fn -> RenderWorker.enqueue([ctx.server.id]) end)

      refute own.conflict?
      refute own.id == waiting.id

      commit(transaction)
      assert Enum.map(waiting(ctx.server), & &1.id) == [waiting.id, own.id]
    end
  end

  describe "outside a transaction" do
    test "the job that is waiting is joined, also on a connection only checked out", ctx do
      {:ok, [waiting]} = unboxed(fn -> Repo.transaction(fn -> enqueue!(ctx.server) end) end)

      assert {:ok, [joined]} = unboxed(fn -> RenderWorker.enqueue([ctx.server.id]) end)
      assert joined.id == waiting.id
      assert joined.conflict?

      # A connection held for a run of statements is not a transaction: each
      # statement on it commits by itself, and nothing here is uncommitted.
      assert {:ok, [joined]} =
               unboxed(fn -> Repo.checkout(fn -> RenderWorker.enqueue([ctx.server.id]) end) end)

      assert joined.id == waiting.id
      assert Enum.map(waiting(ctx.server), & &1.id) == [waiting.id]
    end

    # A render that is running has cancelled the jobs behind it, and until it
    # commits they read as waiting to everyone else. It may have read its
    # rows before the caller's fact committed, so a caller answered with one
    # of those jobs would be answered with a render that never happens.
    test "a job a running render has cancelled is not joined, and one nothing holds is", ctx do
      _first = service!(ctx, 20_030)
      _second = service!(ctx, 20_031)
      assert [first, second] = waiting(ctx.server)

      # A queue starts the first. It takes the lock, cancels the second, reads
      # every row and writes its mark, and stops there, uncommitted.
      assert [job] = take(ctx.server, 1)
      assert job.id == first.id
      rendering = paused_after(~s(INSERT INTO "overlay_render_marks"), fn -> run(job) end)

      assert Enum.map(waiting(ctx.server), & &1.id) == [second.id]

      assert {:ok, [own]} = unboxed(fn -> RenderWorker.enqueue([ctx.server.id]) end)
      refute own.id == second.id
      refute own.conflict?

      resume(rendering)

      # The job the caller was answered with is the one that is left to run.
      assert unboxed(fn -> Repo.get!(Oban.Job, second.id) end).state == "cancelled"
      assert Enum.map(waiting(ctx.server), & &1.id) == [own.id]

      # And a job nothing holds is joined, as before.
      assert {:ok, [again]} = unboxed(fn -> RenderWorker.enqueue([ctx.server.id]) end)
      assert again.id == own.id
      assert again.conflict?
    end

    # The render has fixed the moment it reads and has not cancelled yet, so
    # the job it is about to cancel is one nothing holds.
    test "a job is joined that a running render has yet to cancel, and the render has the " <>
           "caller's fact",
         ctx do
      _first = service!(ctx, 20_033)
      _second = service!(ctx, 20_034)
      assert [_first, second] = waiting(ctx.server)
      assert [job] = take(ctx.server, 1)

      rendering =
        paused_after("SET TRANSACTION ISOLATION LEVEL", fn -> run(job) end, fn ->
          Repo.query!("SELECT count(*) FROM oban_jobs")
        end)

      # A fact that queues no job, and then a sweep that found it.
      unboxed(fn ->
        network = from(n in Network, where: n.id == ^ctx.scope.network_id)
        {1, _} = Repo.update_all(network, set: [closed_at: DateTime.utc_now()])
        assert {:ok, [joined]} = RenderWorker.enqueue([ctx.server.id])
        assert joined.id == second.id
      end)

      assert renders_of(ctx.server, fn -> resume(rendering) end) == [:closed]
      assert waiting(ctx.server) == []
    end

    test "a job a queue starts between the lookup and its answer has read the caller's fact",
         ctx do
      service = service!(ctx, 20_032)
      {:ok, service} = unboxed(fn -> Overlay.approve_service(ctx.scope, service, "ours") end)
      render_everything(ctx)

      # A fact is committed, and its render is waiting.
      {:ok, _reach} = unboxed(fn -> grant(ctx, service) end)
      assert [waiting] = waiting(ctx.server)
      refute shows?(ctx, 20_032)

      # A caller outside a transaction looks the waiting job up and stops.
      joining =
        paused_after(~s(UPDATE "oban_jobs"), fn ->
          unboxed(fn -> RenderWorker.enqueue([ctx.server.id]) end)
        end)

      # A queue starts the job and finishes it before the caller is answered.
      assert run_waiting(ctx.server) == 1

      send(joining.pid, :resume)
      assert {:ok, [joined]} = Task.await(joining, 20_000)
      assert joined.id == waiting.id
      assert unboxed(fn -> Repo.get!(Oban.Job, waiting.id) end).state == "completed"
      assert shows?(ctx, 20_032)
    end
  end

  describe "no transaction waits for another" do
    test "two that queue the same two nodes in opposite orders both commit", ctx do
      first = open()
      second = open()

      assert {:ok, [_]} = within(first, fn -> RenderWorker.enqueue([ctx.server.id]) end)
      assert {:ok, [_]} = within(second, fn -> RenderWorker.enqueue([ctx.laptop.id]) end)
      assert {:ok, [_]} = within(first, fn -> RenderWorker.enqueue([ctx.laptop.id]) end)
      assert {:ok, [_]} = within(second, fn -> RenderWorker.enqueue([ctx.server.id]) end)

      commit(first)
      commit(second)

      assert length(waiting(ctx.server)) == 2
      assert length(waiting(ctx.laptop)) == 2
    end
  end

  describe "what a render absorbs" do
    test "ten facts queued behind a busy queue cost one render", ctx do
      for port <- 20_010..20_019, do: service!(ctx, port)
      assert length(waiting(ctx.server)) == 10

      outcomes =
        renders_of(ctx.server, fn ->
          # A queue with one slot free takes the oldest.
          assert [first] = take(ctx.server, 1)
          run(first)

          assert waiting(ctx.server) == []
          assert run_waiting(ctx.server) == 0
        end)

      assert outcomes == [:rendered]
      assert length(leasable(ctx.server, 20_010..20_019)) == 10

      oldest = first_id(ctx.server, 10)

      states =
        unboxed(fn ->
          Repo.all(
            from(job in jobs_of(ctx.server),
              where: job.id >= ^oldest,
              group_by: job.state,
              select: {job.state, count()}
            )
          )
        end)

      assert Map.new(states) == %{"completed" => 1, "cancelled" => 9}
    end

    # A fact that commits after the moment a render reads is not one the
    # render can vouch for, whether it commits before the render's first read
    # of a fact or after its last. The moment is its cancel's.
    for {moment, statement} <- [
          {"cancelled the jobs behind it", ~s(SELECT o0."id" FROM "oban_jobs")},
          {"written its mark", ~s(INSERT INTO "overlay_render_marks")}
        ] do
      test "a fact that commits once a render has #{moment} keeps its own render", ctx do
        service = service!(ctx, 20_020)
        {:ok, service} = unboxed(fn -> Overlay.approve_service(ctx.scope, service, "ours") end)
        render_everything(ctx)

        _other = service!(ctx, 20_021)
        assert [job] = take(ctx.server, 1)

        rendering = paused_after(unquote(statement), fn -> run(job) end)

        {:ok, _reach} = unboxed(fn -> grant(ctx, service) end)
        assert [%Oban.Job{} = own] = waiting(ctx.server)

        resume(rendering)

        # It was not cancelled, and it is what carries the path.
        assert Enum.map(waiting(ctx.server), & &1.id) == [own.id]
        assert run_waiting(ctx.server) == 1
        assert shows?(ctx, 20_020)
      end
    end

    # The other side of the same line: a fact that commits while a render
    # holds the lock and has not yet cancelled is read by that render.
    for {moment, statement} <- [
          {"taken its lock", "SELECT pg_advisory_lock"},
          {"read the clock", "SELECT clock_timestamp()"}
        ] do
      test "a fact that commits once a render has #{moment}, before its cancel, is cancelled, " <>
             "and rendered by it",
           ctx do
        service = service!(ctx, 20_022)
        {:ok, service} = unboxed(fn -> Overlay.approve_service(ctx.scope, service, "ours") end)
        render_everything(ctx)

        _other = service!(ctx, 20_023)
        assert [job] = take(ctx.server, 1)

        rendering = paused_after(unquote(statement), fn -> run(job) end)

        {:ok, _reach} = unboxed(fn -> grant(ctx, service) end)
        assert [%Oban.Job{} = own] = waiting(ctx.server)

        resume(rendering)

        assert waiting(ctx.server) == []
        assert unboxed(fn -> Repo.get!(Oban.Job, own.id) end).state == "cancelled"
        assert shows?(ctx, 20_022)
      end
    end

    test "a render killed after it cancelled the jobs behind it leaves them waiting", ctx do
      _first = service!(ctx, 20_024)
      _second = service!(ctx, 20_025)
      assert [first, second] = waiting(ctx.server)
      assert [job] = take(ctx.server, 1)

      rendering = paused_after(~s(INSERT INTO "overlay_render_marks"), fn -> run(job) end)
      Process.unlink(rendering.pid)
      ref = Process.monitor(rendering.pid)
      Process.exit(rendering.pid, :kill)
      assert_receive {:DOWN, ^ref, _, _, :killed}, 5_000

      # The cancel goes with the render's transaction, once the database has
      # noticed the connection is gone. Until then the job is locked, and a
      # queue passes over it. Then it is taken, and runs.
      assert eventually(fn -> run_waiting(ctx.server) == 1 end)

      assert unboxed(fn -> Repo.get!(Oban.Job, second.id) end).state == "completed"
      assert unboxed(fn -> Repo.get!(Oban.Job, first.id) end).state == "executing"
      assert length(leasable(ctx.server, 20_024..20_025)) == 2
    end

    # Not this worker's doing, and written down in its moduledoc: as of Oban
    # 2.24.2 the stager's update waits for a locked row and then writes it
    # without looking again. If this stops failing the way it does, the note
    # there is out of date.
    test "Oban's stager, held up by a render's cancel, puts the cancelled job back", ctx do
      _first = service!(ctx, 20_026)
      _second = service!(ctx, 20_027)
      assert [first, second] = waiting(ctx.server)

      # The second failed once and is due to be tried again.
      unboxed(fn ->
        Repo.query!(
          "UPDATE oban_jobs SET state = 'retryable', attempt = 1, " <>
            "scheduled_at = (now() AT TIME ZONE 'utc') - interval '1 second' WHERE id = $1",
          [second.id]
        )
      end)

      assert [job] = take(ctx.server, 1)
      assert job.id == first.id
      rendering = paused_after(~s(INSERT INTO "overlay_render_marks"), fn -> run(job) end)

      staging =
        Task.async(fn ->
          unboxed(fn -> Oban.Engine.stage_jobs(Oban.config(Oban), Oban.Job, limit: 5_000) end)
        end)

      # It waits for the row the render has locked, and so for the render.
      assert Task.yield(staging, 500) == nil
      resume(rendering)
      assert {:ok, staged} = Task.await(staging, 10_000)
      assert second.id in Enum.map(staged, & &1.id)

      assert %Oban.Job{state: "available", cancelled_at: %DateTime{}, meta: meta} =
               unboxed(fn -> Repo.get!(Oban.Job, second.id) end)

      assert meta["absorbed_by"] == first.id

      # It runs, and has nothing to write: the render that cancelled it read
      # its fact.
      assert renders_of(ctx.server, fn -> assert run_waiting(ctx.server) == 1 end) ==
               [:unchanged]

      assert length(leasable(ctx.server, 20_026..20_027)) == 2
    end
  end

  describe "two instances" do
    test "a job another instance's queue holds is left alone, and renders", ctx do
      {:ok, _} = unboxed(fn -> Repo.transaction(fn -> enqueue!(ctx.server) end) end)
      {:ok, [held]} = unboxed(fn -> Repo.transaction(fn -> enqueue!(ctx.server) end) end)
      assert [job] = take(ctx.server, 1)

      # What a fetch holds between choosing a job and marking it executing.
      fetching = open()

      within(fetching, fn ->
        Repo.query!("SELECT id FROM oban_jobs WHERE id = $1 FOR UPDATE", [held.id])
      end)

      # The render does not wait for the row, and does not cancel it.
      rendering = Task.async(fn -> run(job) end)
      assert {:ok, :ok} = Task.yield(rendering, 5_000)
      assert Enum.map(waiting(ctx.server), & &1.id) == [held.id]

      commit(fetching)

      # So it runs, and the cost is a render that finds nothing moved.
      assert renders_of(ctx.server, fn -> assert run_waiting(ctx.server) == 1 end) ==
               [:unchanged]
    end

    test "two renders of one node take turns behind the render lock", ctx do
      {:ok, _} = unboxed(fn -> Repo.transaction(fn -> enqueue!(ctx.server) end) end)
      {:ok, _} = unboxed(fn -> Repo.transaction(fn -> enqueue!(ctx.server) end) end)
      assert [first, second] = take(ctx.server, 2)

      outcomes =
        renders_of(ctx.server, fn ->
          holding = paused_after("SELECT clock_timestamp()", fn -> run(first) end)
          waiting = Task.async(fn -> run(second) end)

          # The second is in the database's queue for the lock the first holds.
          assert eventually(fn -> waiting_for_advisory_lock() == 1 end)
          assert Task.yield(waiting, 100) == nil

          resume(holding)
          assert :ok = Task.await(waiting, 10_000)
        end)

      assert outcomes == [:unchanged, :unchanged]
    end
  end

  # ── What the tests do ─────────────────────────────────────────────────────

  defp declare(ctx, port) do
    Overlay.declare_service(ctx.scope, ctx.server, %{
      organization_id: ctx.scope.network_id,
      kind: :api,
      port: port,
      destination: nil
    })
  end

  defp service!(ctx, port) do
    {:ok, service} = unboxed(fn -> declare(ctx, port) end)
    service
  end

  defp grant(ctx, service) do
    Overlay.grant_reach(ctx.scope, %{
      grantee_node_id: ctx.laptop.id,
      service_id: service.id,
      basis: :explicit,
      basis_ref: nil,
      expires_at: @expires_at
    })
  end

  # Whether the host's newest World admits the laptop to the port. The gateway
  # reaches every approved port, so the port alone says nothing.
  defp shows?(ctx, port) do
    from = MapSet.new(world(ctx.laptop)["addresses"], &bare/1)

    Enum.any?(world(ctx.server)["filters"], fn filter ->
      port in filter["ports"] and bare(filter["src"]) in from
    end)
  end

  defp bare(address), do: address |> String.split("/") |> hd()

  defp world(%{id: node_id}) do
    unboxed(fn ->
      Repo.one(
        from(w in WorldRevision,
          where: w.node_id == ^node_id,
          order_by: [desc: w.revision],
          limit: 1,
          select: w.rendered
        )
      )
    end)
  end

  defp enqueue!(node) do
    {:ok, jobs} = RenderWorker.enqueue([node.id])
    jobs
  end

  # The services of the host its gateway may lease, from its newest config.
  defp leasable(node, ports) do
    unboxed(fn ->
      Repo.one(
        from(c in NodeConfigRevision,
          where: c.node_id == ^node.id,
          order_by: [desc: c.revision],
          limit: 1,
          select: c.rendered
        )
      )
    end)
    |> Map.fetch!("services")
    |> Enum.filter(&(&1["port"] in ports))
  end

  # ── The queue ─────────────────────────────────────────────────────────────

  defp jobs_of(node) do
    from(job in Oban.Job,
      where: job.worker == @worker,
      where: fragment("?->>'node_id'", job.args) == ^node.id
    )
  end

  # The node's renders that are committed and waiting, oldest first.
  defp waiting(node) do
    unboxed(fn ->
      Repo.all(from(job in jobs_of(node), where: job.state == "available", order_by: job.id))
    end)
  end

  defp first_id(node, newest) do
    unboxed(fn ->
      Repo.all(
        from(job in jobs_of(node), order_by: [desc: job.id], limit: ^newest, select: job.id)
      )
    end)
    |> List.last()
  end

  # What a queue with `demand` slots free does: the oldest waiting renders of
  # the node that nothing has locked are marked executing, as
  # `Oban.Engines.Basic.fetch_jobs/3` marks them, and handed over.
  defp take(node, demand) do
    unboxed(fn ->
      {:ok, jobs} =
        Repo.transaction(fn ->
          ids =
            Repo.all(
              from(job in jobs_of(node),
                where: job.state == "available",
                order_by: job.id,
                limit: ^demand,
                select: job.id,
                lock: "FOR UPDATE SKIP LOCKED"
              )
            )

          {_count, jobs} =
            Repo.update_all(
              from(job in Oban.Job, where: job.id in ^ids, select: job),
              set: [state: "executing", attempted_at: DateTime.utc_now()],
              inc: [attempt: 1]
            )

          Enum.sort_by(jobs, & &1.id)
        end)

      jobs
    end)
  end

  # Performs a job a queue took, and completes it as Oban does: only if it is
  # still the executing job it was handed.
  defp run(%Oban.Job{} = job) do
    unboxed(fn ->
      :ok = RenderWorker.perform(job)

      {1, _} =
        Repo.update_all(
          from(row in Oban.Job, where: row.id == ^job.id and row.state == "executing"),
          set: [state: "completed", completed_at: DateTime.utc_now()]
        )

      :ok
    end)
  end

  # A queue with room for everything: answers how many renders it ran.
  defp run_waiting(node) do
    jobs = take(node, 100)
    Enum.each(jobs, &run/1)
    length(jobs)
  end

  # Every node, until nothing is waiting: the state a quiet installation is in.
  defp render_everything(ctx) do
    ran =
      Enum.sum(Enum.map([ctx.gateway.node, ctx.laptop, ctx.server], &run_waiting/1))

    if ran > 0, do: render_everything(ctx), else: :ok
  end

  # What each render of the node came to while `fun` ran, in order.
  defp renders_of(node, fun) do
    handler = {__MODULE__, make_ref()}
    test = self()
    node_id = node.id

    :ok =
      :telemetry.attach(
        handler,
        [:sixnet, :overlay, :render],
        fn _event, _measurements, metadata, _config ->
          if metadata.node_id == node_id, do: send(test, {:rendered, handler, metadata.outcome})
        end,
        nil
      )

    try do
      fun.()
    after
      :telemetry.detach(handler)
    end

    Stream.repeatedly(fn ->
      receive do
        {:rendered, ^handler, outcome} -> outcome
      after
        0 -> nil
      end
    end)
    |> Enum.take_while(& &1)
  end

  # ── Renders stopped part of the way through ───────────────────────────────

  # Runs `fun` in a process of its own and stops it when it has run the first
  # statement that begins with `statement`, having told the test. `first` is
  # run there before it stops, on the connection the statement was run on.
  defp paused_after(statement, fun, first \\ fn -> :ok end) do
    handler = {__MODULE__, make_ref()}
    test = self()

    :ok =
      :telemetry.attach(
        handler,
        [:sixnet, :repo, :query],
        fn _event, _measurements, %{query: query}, _config ->
          if Process.get(handler) == :armed and String.starts_with?(query, statement) do
            Process.put(handler, :spent)
            first.()
            send(test, {:paused, self()})

            receive do
              :resume -> :ok
            after
              20_000 -> raise "never told to resume"
            end
          end
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    task =
      Task.async(fn ->
        Process.put(handler, :armed)
        fun.()
      end)

    pid = task.pid
    assert_receive {:paused, ^pid}, 10_000
    task
  end

  defp resume(task) do
    send(task.pid, :resume)
    assert :ok = Task.await(task, 20_000)
  end

  defp waiting_for_advisory_lock do
    %{rows: [[count]]} =
      unboxed(fn ->
        Repo.query!("""
        SELECT count(*) FROM pg_locks
        WHERE locktype = 'advisory' AND NOT granted
          AND database = (SELECT oid FROM pg_database WHERE datname = current_database())
        """)
      end)

    count
  end

  defp eventually(fun, tries \\ 200, _slept \\ :ok) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> eventually(fun, tries - 1, Process.sleep(25))
    end
  end

  # ── Transactions held open ────────────────────────────────────────────────

  # A transaction on a connection of its own, open until it is told to commit.
  defp open do
    test = self()

    Task.async(fn ->
      unboxed(fn -> AfterCommit.transact(fn -> held(test) end) end)
    end)
  end

  defp held(test) do
    receive do
      {:run, fun} ->
        send(test, {:ran, self(), fun.()})
        held(test)

      :commit ->
        {:ok, :committed}
    after
      20_000 -> {:error, :never_told_to_commit}
    end
  end

  # Runs `fun` inside it, and answers what `fun` did.
  defp within(task, fun) do
    pid = task.pid
    send(pid, {:run, fun})
    assert_receive {:ran, ^pid, answer}, 10_000
    answer
  end

  # Runs `fun` in a transaction that is left open afterwards.
  defp held_open(fun) do
    task = open()
    {task, within(task, fun)}
  end

  defp commit(task) do
    send(task.pid, :commit)
    assert {:ok, :committed} = Task.await(task, 20_000)
  end

  defp transaction_id do
    %{rows: [[id]]} = Repo.query!("SELECT pg_current_xact_id()::text")
    id
  end

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)
end
