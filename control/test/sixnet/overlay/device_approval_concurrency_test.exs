defmodule Sixnet.Overlay.DeviceApprovalConcurrencyTest do
  @moduledoc """
  A network that begins or stops asking for approval beside the writers that
  give a device its place, across real transactions, on connections of their own.

  What a sandboxed test cannot show, because it has one connection:

    * that a place asked for while the setting is being written waits for it, and
      is decided by it;
    * that a setting asked for while a place is being made waits for that, and
      the device is then in;
    * that a run which was queued before the network stopped asking, and starts
      before that commits, still gives the device its place;
    * that a network which stops asking queues a run for each person even beside
      a transaction that queued one and does not commit;
    * that the setting and a close of the network wait for each other and are
      both done.

  So this runs unsandboxed and deletes what it committed.
  """

  use ExUnit.Case, async: false
  use Oban.Testing, repo: Sixnet.Repo

  import Ecto.Query
  import Sixnet.OverlayFixtures
  import Sixnet.Unboxed, only: [discard_commits_on_exit: 0]

  alias Ecto.Adapters.SQL.Sandbox
  alias Sixnet.Actor
  alias Sixnet.Overlay
  alias Sixnet.Overlay.DeviceApproval
  alias Sixnet.Overlay.GrantWorker
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaim
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeGrantEvent
  alias Sixnet.Overlay.Roster
  alias Sixnet.Overlay.UserGrantWorker
  alias Sixnet.Repo
  alias Sixnet.Subjects.Subject

  setup do
    discard_commits_on_exit()
    Req.Test.set_req_test_to_shared()
    stub_head!()
    scope = unboxed(fn -> overlay_scope_fixture() end)

    on_exit(fn ->
      unboxed(fn ->
        nodes =
          Repo.all(
            from(g in NodeGrant,
              where: g.organization_id == ^scope.network_id,
              select: g.node_id
            )
          ) ++ Repo.all(from(c in NodeClaim, where: c.user_id == ^scope.id, select: c.node_id))

        machines =
          Repo.all(
            from(c in NodeClaim,
              where: c.node_id in ^nodes and not is_nil(c.machine_id),
              select: c.machine_id
            )
          )

        Repo.delete_all(from(n in Node, where: n.id in ^nodes))
        Repo.delete_all(from(o in Network, where: o.id == ^scope.network_id))
        Repo.delete_all(from(s in Subject, where: s.id in ^machines))
      end)
    end)

    unboxed(fn ->
      gateway_fixture(scope)
      unique = System.unique_integer([:positive])

      {:ok, laptop} =
        Overlay.enroll_node(scope, %{
          name: "laptop-#{unique}",
          head_node_id: "hn-#{unique}",
          user_id: scope.id
        })

      Repo.delete_all(Oban.Job)
      %{network: Repo.get!(Network, scope.network_id), person: scope.id, laptop: laptop.id}
    end)
  end

  test "a place asked for while the network begins to ask waits, and is not made", ctx do
    asking = held_after(fn -> DeviceApproval.put(Actor.system(:test), ctx.network, true) end)
    granting = Task.async(fn -> unboxed(fn -> grant(ctx) end) end)
    assert eventually(fn -> waiting_for_advisory_lock() == 1 end)

    assert {:ok, %Network{device_approval: true}} = resume(asking)
    assert :ok = Task.await(granting, 20_000)
    assert place(ctx) == nil
    assert [_laptop] = unboxed(fn -> DeviceApproval.list(ctx.network) end)
  end

  test "a network that begins to ask while a place is made waits, and the device is in", ctx do
    granting = held_after(fn -> {:ok, grant(ctx)} end)

    asking =
      Task.async(fn ->
        unboxed(fn -> DeviceApproval.put(Actor.system(:test), ctx.network, true) end)
      end)

    assert eventually(fn -> waiting_for_advisory_lock() == 1 end)

    assert {:ok, :ok} = resume(granting)
    assert {:ok, %Network{device_approval: true}} = Task.await(asking, 20_000)
    assert %NodeGrant{status: :active} = place(ctx)
    assert [] = unboxed(fn -> DeviceApproval.list(ctx.network) end)
  end

  test "a run queued before the network stops asking, and begun before that commits, gives the place",
       ctx do
    {:ok, _asks} = unboxed(fn -> DeviceApproval.put(Actor.system(:test), ctx.network, true) end)
    {:ok, %{id: queued}} = unboxed(fn -> UserGrantWorker.enqueue(ctx.person) end)

    stopping = held_after(fn -> DeviceApproval.put(Actor.system(:test), ctx.network, false) end)
    # The one that waits is taken up now, as a queue may.
    running =
      Task.async(fn ->
        unboxed(fn -> perform_job(UserGrantWorker, %{user_id: ctx.person}) end)
      end)

    assert eventually(fn -> waiting_for_advisory_lock() == 1 end)
    assert {:ok, %Network{device_approval: false}} = resume(stopping)
    assert :ok = Task.await(running, 20_000)

    assert %NodeGrant{status: :active, id: id, updated_at: at} = place(ctx)

    # The setting queued one of its own beside it, which finds the place there.
    assert [^queued, _own] = runs()
    assert :ok = unboxed(fn -> perform_job(UserGrantWorker, %{user_id: ctx.person}) end)
    assert %NodeGrant{status: :active, id: ^id, updated_at: ^at} = place(ctx)
  end

  test "a run queued beside the setting by a transaction that does not commit leaves its own",
       ctx do
    # Under `testing: :manual` a unique insert takes no lock.
    oban_as_deployed!()
    {:ok, _asks} = unboxed(fn -> DeviceApproval.put(Actor.system(:test), ctx.network, true) end)

    given_up =
      held_after(fn ->
        {:ok, %{conflict?: false}} = UserGrantWorker.enqueue(ctx.person)
        {:error, :given_up}
      end)

    assert {:ok, %Network{device_approval: false}} =
             unboxed(fn -> DeviceApproval.put(Actor.system(:test), ctx.network, false) end)

    assert {:error, :given_up} = resume(given_up)
    assert [_own] = runs()
    assert :ok = unboxed(fn -> perform_job(UserGrantWorker, %{user_id: ctx.person}) end)
    assert %NodeGrant{status: :active} = place(ctx)
  end

  test "the setting and a close of the network, each while the other is under way", ctx do
    # The setting, stopped where it has the network's grant lock.
    asking =
      held_at_the_grant_lock(ctx, fn ->
        DeviceApproval.put(Actor.system(:test), ctx.network, true)
      end)

    closing = Task.async(fn -> unboxed(fn -> Roster.close_network(ctx.network) end) end)
    assert eventually(fn -> waiting_for_a_lock() == 1 end)
    assert {:ok, %Network{device_approval: true}} = resume(asking)
    assert {:ok, %Network{closed_at: %DateTime{}}} = Task.await(closing, 20_000)

    # And a reopen, stopped there.
    reopening = held_at_the_grant_lock(ctx, fn -> Roster.reopen_network(ctx.network) end)

    stopping =
      Task.async(fn ->
        unboxed(fn -> DeviceApproval.put(Actor.system(:test), ctx.network, false) end)
      end)

    assert eventually(fn -> waiting_for_a_lock() == 1 end)
    assert {:ok, %Network{closed_at: nil}} = resume(reopening)

    assert {:ok, %Network{closed_at: nil, device_approval: false}} =
             Task.await(stopping, 20_000)
  end

  # The runs of a person's that are queued, the oldest first.
  defp runs do
    worker = inspect(UserGrantWorker)
    jobs = from(j in Oban.Job, where: j.worker == ^worker, order_by: j.id, select: j.id)
    unboxed(fn -> Repo.all(jobs) end)
  end

  # Oban's engine as a deployment has it, with nothing that fetches or stages.
  defp oban_as_deployed! do
    settings = Application.fetch_env!(:sixnet, Oban)
    :ok = Supervisor.terminate_child(Sixnet.Supervisor, Oban)
    on_exit(fn -> {:ok, _pid} = Supervisor.restart_child(Sixnet.Supervisor, Oban) end)

    start_supervised!(
      {Oban,
       Keyword.merge(settings,
         testing: :disabled,
         queues: false,
         plugins: false,
         peer: false,
         stage_interval: :infinity,
         notifier: Oban.Notifiers.Isolated
       )}
    )
  end

  defp grant(ctx) do
    perform_job(GrantWorker, %{
      node_id: ctx.laptop,
      organization_id: ctx.network.id,
      registered_event_id: nil
    })
  end

  defp place(ctx) do
    unboxed(fn ->
      Repo.get_by(NodeGrant, node_id: ctx.laptop, organization_id: ctx.network.id)
    end)
  end

  # Runs `fun` in a transaction on a connection of its own, and holds it there
  # with everything done but the commit.
  defp held_after(fun) do
    test = self()

    task =
      Task.async(fn ->
        unboxed(fn ->
          Sixnet.AfterCommit.transact(fn ->
            done = fun.()
            send(test, {:held, self()})
            wait()
            done
          end)
        end)
      end)

    pid = task.pid
    assert_receive {:held, ^pid}, 10_000
    task
  end

  # Holds `fun` where it has just taken the network's grant lock.
  defp held_at_the_grant_lock(ctx, fun) do
    test = self()
    key = NodeGrantEvent.ledger_spec().org_lock_key.(ctx.network.id)
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:sixnet, :repo, :query],
        fn _event, _measured, meta, _config ->
          if Process.get(handler) == :armed and key in List.wrap(meta.params) do
            Process.put(handler, :spent)
            send(test, {:held, self()})
            wait()
          end
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    task =
      Task.async(fn ->
        Process.put(handler, :armed)
        unboxed(fun)
      end)

    pid = task.pid
    assert_receive {:held, ^pid}, 10_000
    task
  end

  defp wait do
    receive do
      :resume -> :ok
    after
      20_000 -> raise "never told to resume"
    end
  end

  defp resume(task) do
    send(task.pid, :resume)
    Task.await(task, 20_000)
  end

  defp waiting_for_advisory_lock, do: waiting("locktype = 'advisory'")
  # A row's lock is waited for as its holder's transaction.
  defp waiting_for_a_lock, do: waiting("true")

  defp waiting(which) do
    %{rows: [[count]]} =
      unboxed(fn ->
        Repo.query!("""
        SELECT count(DISTINCT pid) FROM pg_locks
        WHERE NOT granted AND #{which}
          AND pid IN (SELECT pid FROM pg_stat_activity WHERE datname = current_database())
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

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)
end
