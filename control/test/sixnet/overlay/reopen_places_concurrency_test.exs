defmodule Sixnet.Overlay.ReopenPlacesConcurrencyTest do
  @moduledoc """
  The grants a reopen queues, on real connections: one that is waiting already
  and starts before the reopen commits takes nothing from them, and jobs that
  are running do not hold off a close. In a sandboxed test nothing ever waits,
  and everything is seen before it commits.

  It runs unsandboxed and deletes what it committed.
  """

  use ExUnit.Case, async: false
  use Oban.Testing, repo: Sixnet.Repo

  import Ecto.Query
  import Sixnet.AccountsFixtures
  import Sixnet.OverlayFixtures, only: [case_runtime_fixture: 2]

  alias Ecto.Adapters.SQL.Sandbox
  alias Sixnet.Actor
  alias Sixnet.AfterCommit
  alias Sixnet.Overlay.EnrollmentFlow
  alias Sixnet.Overlay.GrantWorker
  alias Sixnet.Overlay.Head.Client
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.Roster
  alias Sixnet.Repo

  setup do
    Sixnet.Unboxed.discard_commits_on_exit()
    Req.Test.set_req_test_to_shared()
    unique = System.unique_integer([:positive])
    network = unboxed(fn -> organization_fixture() end)

    on_exit(fn ->
      unboxed(fn ->
        Repo.delete!(Repo.get!(Network, network.id))
        Repo.delete_all(from(n in Node, where: like(n.head_node_id, ^"hn-#{unique}-%")))
      end)
    end)

    Req.Test.stub(Client, fn
      %{method: "POST"} = conn ->
        id = "pak-#{unique}-#{System.unique_integer([:positive])}"
        Req.Test.json(conn, %{"preAuthKey" => %{"id" => id, "key" => id}})

      conn ->
        Plug.Conn.send_resp(conn, 200, "{}")
    end)

    %{network: network, actor: Actor.system(:test, network_id: network.id), unique: unique}
  end

  for kind <- [:machine, :runtime] do
    test "a #{kind}'s waiting grant that starts before the reopen commits takes nothing from it",
         ctx do
      node = unboxed(fn -> registered!(ctx, unquote(kind)) end)
      {:ok, _closed} = unboxed(fn -> Roster.close_network(ctx.network) end)
      keep_the_grants()
      assert [%{state: "available"}] = grants(node)

      reopen = reopening(ctx)

      # The network is closed to everybody else until the reopen commits. The
      # job waits for nothing, and is cancelled.
      assert %{cancelled: 1, success: 0} =
               unboxed(fn -> Oban.drain_queue(queue: :overlay, with_safety: false) end)

      commit(reopen)
      keep_the_grants()
      assert [%{state: "cancelled"}, %{state: "available"}] = grants(node)
      refute place(ctx, node)

      assert %{success: 1} =
               unboxed(fn -> Oban.drain_queue(queue: :overlay, with_safety: false) end)

      assert %NodeGrant{status: :active} = place(ctx, node)
    end
  end

  test "a close does not wait for grant jobs to stop", ctx do
    at_once = min(5, Repo.config()[:pool_size] - 2)
    nodes = unboxed(fn -> for _ <- 1..at_once, do: registered!(ctx, :machine) end)
    counter = :counters.new(1, [])

    granting =
      for node <- nodes,
          do: Task.async(fn -> unboxed(fn -> grant_until_closed(ctx, node, counter) end) end)

    await_count(counter, 5 * at_once)
    close = Task.async(fn -> unboxed(fn -> Roster.close_network(ctx.network) end) end)

    # A close takes some milliseconds here, and the database gives a statement
    # 15 seconds. This is far from both.
    assert {:ok, {:ok, %Network{closed_at: %DateTime{}}}} = Task.yield(close, 7_000)

    # They were granting until it closed, and it is why they stopped.
    assert granting |> Task.await_many(20_000) |> Enum.uniq() ==
             [{:cancel, :organization_closed}]
  end

  # Each run takes a grant's locks and reads the place under them.
  defp grant_until_closed(ctx, node, counter) do
    args = %{node_id: node, organization_id: ctx.network.id, registered_event_id: nil}

    with :ok <- perform_job(GrantWorker, args) do
      :counters.add(counter, 1, 1)
      grant_until_closed(ctx, node, counter)
    end
  end

  defp await_count(counter, count, left \\ 4_000) do
    cond do
      :counters.get(counter, 1) >= count ->
        :ok

      left == 0 ->
        flunk("#{:counters.get(counter, 1)} grants, not #{count}")

      true ->
        Process.sleep(5)
        await_count(counter, count, left - 1)
    end
  end

  defp registered!(ctx, kind) do
    {:ok, %{enrollment: enrollment}} =
      case kind do
        :machine ->
          machine = machine_fixture(%{organization: ctx.network})
          EnrollmentFlow.create_for_machine(ctx.actor, machine)

        :runtime ->
          EnrollmentFlow.create_for_runtime(ctx.actor, case_runtime_fixture(ctx.actor, %{}))
      end

    ordinal = "#{ctx.unique}-#{System.unique_integer([:positive])}"

    {:ok, %{node_id: node}} =
      EnrollmentFlow.register(%{
        preauth_key_id: enrollment.preauth_key_id,
        node_key: "nodekey:#{ordinal}",
        machine_key: "mkey:#{ordinal}",
        head_node_id: "hn-#{ordinal}"
      })

    node
  end

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)

  # The renders are not what this is about.
  defp keep_the_grants do
    unboxed(fn ->
      Repo.delete_all(from(job in Oban.Job, where: job.worker != ^inspect(GrantWorker)))
    end)
  end

  defp grants(node) do
    unboxed(fn ->
      Repo.all(
        from(job in Oban.Job,
          where: job.worker == ^inspect(GrantWorker),
          where: fragment("?->>'node_id'", job.args) == ^node,
          order_by: job.id
        )
      )
    end)
  end

  defp place(ctx, node) do
    unboxed(fn -> Repo.get_by(NodeGrant, node_id: node, organization_id: ctx.network.id) end)
  end

  # A reopen that has done everything but commit.
  defp reopening(ctx) do
    test = self()

    task =
      Task.async(fn ->
        unboxed(fn ->
          AfterCommit.transact(fn ->
            {:ok, reopened} = Roster.reopen_network(ctx.network)
            send(test, {:reopening, self()})

            receive do
              :commit -> {:ok, reopened}
            after
              20_000 -> {:error, :never_told}
            end
          end)
        end)
      end)

    pid = task.pid
    assert_receive {:reopening, ^pid}, 10_000
    task
  end

  defp commit(task) do
    send(task.pid, :commit)
    assert {:ok, %Network{closed_at: nil}} = Task.await(task, 20_000)
  end
end
