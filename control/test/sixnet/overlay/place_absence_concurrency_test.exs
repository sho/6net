defmodule Sixnet.Overlay.PlaceAbsenceConcurrencyTest do
  @moduledoc """
  A device being kept out of a network, or let back, beside the writers that
  give it a place, across real transactions, on connections of their own.

  What a sandboxed test cannot show, because it has one connection:

    * that a place asked for while the device is being kept out waits, by a job
      and by a decision of the network's alike, and is not made;
    * that keeping it out while its place is being made waits for that, and ends
      the place;
    * that a reopen beside it leaves it out;
    * that the run letting it back queues is there beside a transaction that
      queued one and does not commit.

  So this runs unsandboxed and deletes what it committed.
  """

  use ExUnit.Case, async: false
  use Oban.Testing, repo: Sixnet.Repo

  import Ecto.Query
  import Sixnet.AccountsFixtures, only: [user_fixture: 0]
  import Sixnet.OverlayFixtures
  import Sixnet.Unboxed, only: [discard_commits_on_exit: 0]

  alias Ecto.Adapters.SQL.Sandbox
  alias Sixnet.Actor
  alias Sixnet.Overlay
  alias Sixnet.Overlay.GrantWorker
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaim
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.PlaceAbsence
  alias Sixnet.Overlay.PlaceStanding
  alias Sixnet.Overlay.Roster
  alias Sixnet.Overlay.UserGrants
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

  test "a place asked for while the device is being kept out waits, and is not made", ctx do
    keeping = held_after(fn -> keep_out(ctx) end)
    granting = Task.async(fn -> unboxed(fn -> grant(ctx) end) end)
    assert eventually(fn -> waiting_for_advisory_lock() == 1 end)

    assert {:ok, %{absent: true}} = resume(keeping)
    assert :ok = Task.await(granting, 20_000)
    assert place(ctx) == nil
  end

  test "a decision of the network's made meanwhile waits, and is written down", ctx do
    keeping = held_after(fn -> keep_out(ctx) end)
    letting_in = Task.async(fn -> unboxed(fn -> put_place(ctx) end) end)
    assert eventually(fn -> waiting_for_advisory_lock() == 1 end)

    assert {:ok, %{absent: true}} = resume(keeping)
    assert {:ok, :absent} = Task.await(letting_in, 20_000)
    assert place(ctx) == nil
    assert standing(ctx) == :in
  end

  test "a removal beside the run that gives the place back holds, whichever is first", ctx do
    assert :ok = unboxed(fn -> grant(ctx) end)

    for {first, second} <- [{&run/1, &end_place/1}, {&end_place/1, &run/1}] do
      {:ok, _place} = unboxed(fn -> put_place(ctx) end)
      {:ok, _absent} = unboxed(fn -> keep_out(ctx) end)
      {:ok, _let_back} = unboxed(fn -> let_back(ctx) end)
      assert standing(ctx) == :in

      going = held_after(fn -> {:ok, first.(ctx)} end)
      after_it = Task.async(fn -> unboxed(fn -> second.(ctx) end) end)
      assert eventually(fn -> waiting_for_advisory_lock() == 1 end)
      assert {:ok, _done} = resume(going)
      Task.await(after_it, 20_000)

      assert :ok = unboxed(fn -> run(ctx) end)
      assert %NodeGrant{status: :inactive} = place(ctx)
    end
  end

  test "a decision beside the end of the membership does not outlast it", ctx do
    assert {:ok, _absent} = unboxed(fn -> keep_out(ctx) end)
    person = unboxed(fn -> Repo.get!(Subject, ctx.person) end)

    deciding = held_after(fn -> put_place(ctx) end)
    ending = Task.async(fn -> unboxed(fn -> Roster.end_membership(person, ctx.network) end) end)
    assert eventually(fn -> waiting_for_advisory_lock() == 1 end)
    assert {:ok, :absent} = resume(deciding)
    assert {:ok, _ended} = Task.await(ending, 20_000)
    assert standing(ctx) in [nil, :left]
  end

  test "keeping it out while its place is made waits, and ends the place", ctx do
    for make <- [&grant/1, &put_place/1] do
      making = held_after(fn -> {:ok, make.(ctx)} end)
      keeping = Task.async(fn -> unboxed(fn -> keep_out(ctx) end) end)
      assert eventually(fn -> waiting_for_advisory_lock() == 1 end)

      assert {:ok, _made} = resume(making)
      assert %NodeGrant{} = place(ctx)
      assert {:ok, %{absent: true}} = Task.await(keeping, 20_000)
      assert %NodeGrant{status: :inactive} = place(ctx)
      assert {:ok, %{absent: false}} = unboxed(fn -> let_back(ctx) end)
    end
  end

  test "a reopen while it is being kept out waits, and leaves it out", ctx do
    assert :ok = unboxed(fn -> grant(ctx) end)
    {:ok, _closed} = unboxed(fn -> Roster.close_network(ctx.network) end)
    keeping = held_after(fn -> keep_out(ctx) end)
    reopening = Task.async(fn -> unboxed(fn -> Roster.reopen_network(ctx.network) end) end)
    assert eventually(fn -> waiting_for_advisory_lock() == 1 end)

    assert {:ok, %{absent: true}} = resume(keeping)
    assert {:ok, %Network{closed_at: nil}} = Task.await(reopening, 20_000)
    assert :ok = unboxed(fn -> run(ctx) end)
    assert %NodeGrant{status: :inactive} = place(ctx)
  end

  test "letting it back leaves a run, whatever becomes of another", ctx do
    # Under `testing: :manual` a unique insert takes no lock.
    oban_as_deployed!()
    assert {:ok, %{absent: true}} = unboxed(fn -> keep_out(ctx) end)

    given_up =
      held_after(fn ->
        {:ok, %{conflict?: false}} = UserGrantWorker.enqueue(ctx.person)
        {:error, :given_up}
      end)

    assert {:ok, %{absent: false}} = unboxed(fn -> let_back(ctx) end)
    assert {:error, :given_up} = resume(given_up)

    jobs = from(j in Oban.Job, where: j.worker == ^inspect(UserGrantWorker))
    assert unboxed(fn -> Repo.aggregate(jobs, :count) end) == 1
    assert :ok = unboxed(fn -> run(ctx) end)
    assert %NodeGrant{status: :active} = place(ctx)
    refute unboxed(fn -> PlaceAbsence.absent?(ctx.laptop, ctx.network.id) end)
  end

  test "a claim that is another's by the time the locks are had is not there", ctx do
    next = unboxed(fn -> user_fixture() end)
    assert :ok = unboxed(fn -> grant(ctx) end)
    assert {:ok, %{absent: true}} = unboxed(fn -> keep_out(ctx) end)

    for {ask, from, to} <- [
          {&keep_out/1, ctx.person, next.id},
          {&let_back/1, next.id, ctx.person}
        ] do
      asking = %{ctx | person: from}
      handing_on = held_after(fn -> {:ok, hand_on(asking, to)} end)
      asked = Task.async(fn -> unboxed(fn -> ask.(asking) end) end)
      assert eventually(fn -> waiting_for_advisory_lock() == 1 end)

      # Neither claim is by an enrolment, so what the call names is the new one too.
      assert {:ok, claim} = resume(handing_on)
      assert {:error, :not_found} = Task.await(asked, 20_000)
      refute unboxed(fn -> Repo.get_by(PlaceAbsence, claim_id: claim) end)
    end
  end

  test "a claim that has ended by the time the locks are had is not there", ctx do
    letting_go = held_after(fn -> {:ok, let_go(ctx)} end)
    asked = Task.async(fn -> unboxed(fn -> keep_out(ctx) end) end)
    assert eventually(fn -> waiting_for_advisory_lock() == 1 end)
    assert {:ok, _claim} = resume(letting_go)
    assert {:error, :node_not_claimed} = Task.await(asked, 20_000)
  end

  test "somebody else is answered without waiting for the person", ctx do
    next = unboxed(fn -> user_fixture() end)
    handing_on = held_after(fn -> {:ok, hand_on(ctx, next.id)} end)

    for ask <- [&keep_out/1, &let_back/1] do
      asked = Task.async(fn -> unboxed(fn -> ask.(%{ctx | person: next.id}) end) end)
      assert {:ok, {:error, :not_found}} = Task.yield(asked, 5_000) || Task.shutdown(asked)
    end

    assert {:ok, _claim} = resume(handing_on)
  end

  # Ends the person's claim, under the person's lock.
  defp let_go(ctx) do
    :ok = Overlay.lock_user_admission(ctx.person)
    live = from(c in NodeClaim, where: c.node_id == ^ctx.laptop and is_nil(c.ended_at))
    claim = Repo.one!(live)
    {1, _ended} = Repo.update_all(live, set: [ended_at: DateTime.utc_now()])
    claim
  end

  # The same, and makes one for `to`.
  defp hand_on(ctx, to) do
    now = DateTime.utc_now()
    claim = %{let_go(ctx) | id: UUIDv7.generate(), user_id: to, claimed_at: now}
    Repo.insert!(claim).id
  end

  defp actor(ctx),
    do: Actor.new(:user, id: ctx.person, network_id: ctx.network.id, role: :manage)

  defp keep_out(ctx),
    do: UserGrants.keep_out(actor(ctx), %Node{id: ctx.laptop}, ctx.network, nil)

  defp let_back(ctx),
    do: UserGrants.end_absence(actor(ctx), %Node{id: ctx.laptop}, ctx.network, nil)

  defp end_place(ctx),
    do: UserGrants.end_place(actor(ctx), %Node{id: ctx.laptop}, ctx.network, nil)

  defp standing(ctx),
    do: unboxed(fn -> PlaceStanding.of(ctx.laptop, ctx.network.id) end)

  defp put_place(ctx),
    do: UserGrants.put_place(actor(ctx), %Node{id: ctx.laptop}, ctx.network, nil)

  defp run(ctx), do: perform_job(UserGrantWorker, %{user_id: ctx.person})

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

  defp waiting_for_advisory_lock do
    %{rows: [[count]]} =
      unboxed(fn ->
        Repo.query!("""
        SELECT count(DISTINCT pid) FROM pg_locks
        WHERE NOT granted AND locktype = 'advisory'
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
