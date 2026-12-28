defmodule Sixnet.Overlay.UserGrantWorkerConcurrencyTest do
  @moduledoc """
  A membership whose transaction joined a waiting run is seen by that run.

  `Sixnet.Overlay.UserGrantWorker` is unique per person while it waits, so a
  write that finds a run waiting queues none of its own, and a queue may start
  the waiting one before the write commits. A render joined like that lost
  the fact (`Sixnet.Overlay.RenderOutboxConcurrencyTest`). This run does not,
  because the write holds the person's lock until it commits and the run
  takes that lock before it reads a membership. This is the test of that
  paragraph in the worker's moduledoc.

  It needs one transaction held open across another, so it runs unsandboxed
  and deletes what it committed, and it runs Oban's engine as a deployment
  does: under `testing: :manual` a unique insert takes no lock.
  """

  use ExUnit.Case, async: false

  import Ecto.Query
  import Sixnet.AccountsFixtures
  import Sixnet.ActorHelpers
  import Sixnet.OverlayFixtures, only: [gateway_fixture: 1, stub_head!: 0]
  import Sixnet.Unboxed

  alias Ecto.Adapters.SQL.Sandbox
  alias Sixnet.AfterCommit
  alias Sixnet.Overlay
  alias Sixnet.Overlay.CAKey
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.Nodes
  alias Sixnet.Overlay.UserGrants
  alias Sixnet.Overlay.UserGrantWorker
  alias Sixnet.Repo
  alias Sixnet.Subjects.Subject

  setup_all do
    settings = Application.fetch_env!(:sixnet, Oban)
    :ok = Supervisor.terminate_child(Sixnet.Supervisor, Oban)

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

    {scope, other, node, gateway} =
      unboxed(fn ->
        scope = workos_user_org_scope_fixture()
        other = organization_fixture()
        {:ok, _prefix} = Overlay.prefix(other)

        {:ok, node} =
          Nodes.enroll(scope, %{
            user_id: scope.id,
            name: "laptop",
            head_node_id: UUIDv7.generate()
          })

        gateway = gateway_fixture(in_network(scope, other))
        {scope, other, node, gateway}
      end)

    on_exit(fn ->
      unboxed(fn ->
        network_ids = [scope.network_id, other.id]

        machine_id =
          Repo.one(from(n in Node, where: n.id == ^gateway.node.id, select: n.machine_id))

        Repo.delete_all(from(n in Node, where: n.user_id == ^scope.id))
        Repo.delete_all(from(n in Node, where: n.id == ^gateway.node.id))
        Repo.delete_all(from(s in Subject, where: s.id == ^machine_id))
        Repo.delete_all(CAKey)
        Repo.delete_all(from(s in Subject, where: s.organization_id in ^network_ids))
        Repo.delete_all(from(o in Network, where: o.id in ^network_ids))
      end)
    end)

    %{scope: scope, other: other, node: node}
  end

  test "a run started before the membership commits waits for it, and grants the node", ctx do
    test = self()
    person = ctx.scope.id

    # A run for the person is waiting, queued by something earlier.
    {:ok, waiting} = unboxed(fn -> UserGrantWorker.enqueue(person) end)
    refute waiting.conflict?

    # The membership is written and its run asked for, and the transaction
    # stays open.
    adding =
      Task.async(fn ->
        unboxed(fn ->
          AfterCommit.transact(fn ->
            {:ok, _added} = Overlay.add_membership(person_of(ctx.scope), ctx.other)
            send(test, {:added, runs_of(person)})

            receive do
              :commit -> {:ok, :added}
            after
              20_000 -> {:error, :never_told_to_commit}
            end
          end)
        end)
      end)

    # It queued no run of its own: it relies on the one that was waiting.
    assert_receive {:added, [only]}, 10_000
    assert only == waiting.id

    # A queue starts the waiting run while the membership is uncommitted.
    running = Task.async(fn -> unboxed(fn -> UserGrants.reconcile(person) end) end)

    # It is waiting for the person's lock, which the membership's transaction
    # holds.
    assert Task.yield(running, 500) == nil

    send(adding.pid, :commit)
    assert {:ok, :added} = Task.await(adding, 10_000)
    assert {:ok, _reconciled} = Task.await(running, 20_000)

    # So it read the membership, and the node has its place in the network.
    assert :active ==
             unboxed(fn ->
               Repo.one(
                 from(g in NodeGrant,
                   where: g.node_id == ^ctx.node.id and g.organization_id == ^ctx.other.id,
                   select: g.status
                 )
               )
             end)
  end

  defp runs_of(person) do
    Repo.all(
      from(job in Oban.Job,
        where: job.worker == ^inspect(UserGrantWorker),
        where: fragment("?->>'user_id'", job.args) == ^person,
        select: job.id
      )
    )
  end

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)
end
