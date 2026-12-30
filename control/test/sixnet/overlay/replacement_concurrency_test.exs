defmodule Sixnet.Overlay.ReplacementConcurrencyTest do
  @moduledoc """
  The job that takes a machine's older nodes out
  (`Sixnet.Overlay.ReplacementWorker`) beside other writers of the same nodes,
  on real connections. In a sandboxed test nothing ever waits.

  However they fall, the machine is left with the node that registered last, or
  with what a revocation that somebody else asked for left it.
  """

  use ExUnit.Case, async: false

  import Ecto.Query
  import SixnetWeb.ApiHelpers

  alias Ecto.Adapters.SQL.Sandbox
  alias Sixnet.Actor
  alias Sixnet.AfterCommit
  alias Sixnet.Overlay
  alias Sixnet.Overlay.EnrollmentFlow
  alias Sixnet.Overlay.GrantWorker
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaim
  alias Sixnet.Overlay.NodeClaims
  alias Sixnet.Overlay.NodeEvent
  alias Sixnet.Overlay.Nodes
  alias Sixnet.Overlay.ReplacementWorker
  alias Sixnet.Repo
  alias Sixnet.Subjects.Subject
  alias Sixnet.Tenants
  alias Sixnet.Tenants.Tenant

  setup do
    Sixnet.Unboxed.discard_commits_on_exit()
    Req.Test.set_req_test_to_shared()
    platform_head!()

    # Without the platform's gateway, as `Sixnet.Overlay.NodeClaimsConcurrencyTest`
    # is and for its reason, so enrolments are minted by the flow's own call.
    [one, two] = for _ <- 1..2, do: unboxed(&tenant!/0)
    on_exit(fn -> cleanup([one.id, two.id]) end)

    old = join!(one, false)
    %{one: one, two: two, old: old}
  end

  defp cleanup(tenants) do
    unboxed(fn ->
      nodes = Repo.all(from(c in NodeClaim, where: c.tenant_id in ^tenants, select: c.node_id))
      Repo.delete_all(from(n in Node, where: n.id in ^nodes))
      Repo.delete_all(from(n in Network, where: n.tenant_id in ^tenants))
      Repo.delete_all(from(s in Subject, where: s.tenant_id in ^tenants))
      Repo.delete_all(from(t in Tenant, where: t.id in ^tenants))
    end)
  end

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)

  defp tenant! do
    {:ok, tenant, credential} = Tenants.create("replace-#{System.unique_integer([:positive])}")
    network = network!(credential)

    %{
      id: tenant.id,
      network: network,
      machine: Repo.get!(Subject, machine!(credential, network)),
      actor: Actor.system(:test, network_id: network)
    }
  end

  ## A machine's nodes

  defp mint!(tenant, replace) do
    {:ok, %{enrollment: %{id: id}, preauth_key: "hskey-auth-" <> n, nonce: nonce}} =
      EnrollmentFlow.create_for_machine(tenant.actor, tenant.machine,
        replace: replace,
        reason: "replaced"
      )

    %{ordinal: n, trade: %{enrollment_id: id, nonce: nonce}}
  end

  # Registers a node with this material, and gives it its place.
  defp register!(tenant, %{ordinal: n}) do
    {:ok, %{node_id: id}} =
      EnrollmentFlow.register(%{
        preauth_key_id: "pak-#{n}",
        node_key: "nodekey:#{n}",
        machine_key: "mkey:#{n}",
        head_node_id: "hn-#{n}"
      })

    args = %{"node_id" => id, "organization_id" => tenant.network}
    :ok = GrantWorker.perform(%Oban.Job{args: args})
    Repo.get!(Node, id)
  end

  defp join!(tenant, replace \\ true) do
    unboxed(fn ->
      material = mint!(tenant, replace)
      node = register!(tenant, material)
      {:ok, _exchanged} = EnrollmentFlow.exchange(node, material.trade)
      %{id: node.id, enrollment: material.trade.enrollment_id, trade: material.trade}
    end)
  end

  # The job a join queued, as the queue would run it.
  defp job(%{enrollment: id}),
    do: ReplacementWorker.perform(%Oban.Job{args: %{"enrollment_id" => id}})

  # `DELETE /nodes/:node_id`.
  defp delete(tenant, %{id: id}),
    do: Overlay.release_node(tenant.actor, Repo.get!(Node, id), tenant.id, "deleted")

  defp live(tenant),
    do: unboxed(fn -> Enum.map(Nodes.active_for_machine(tenant.machine.id), & &1.id) end)

  # Why a node was revoked, each time it was.
  defp reasons(%{id: id}) do
    unboxed(fn ->
      Repo.all(
        from(event in NodeEvent,
          where: event.node_id == ^id and event.kind in ["revoked", "claim_ended"],
          order_by: event.seq,
          select: event.payload["reason"]
        )
      )
    end)
  end

  ## Two at once

  # `first` has its first advisory lock, and holds it until `second` waits.
  defp in_turn(first, second) do
    held = held_at_the_lock(first)
    waiting = start(second)
    await_blocked(waiting)
    send(held.pid, :go_on)
    {Task.await(held, 20_000), waiting |> elem(0) |> Task.await(20_000)}
  end

  defp held_at_the_lock(fun) do
    test = self()
    handler = {__MODULE__, make_ref()}

    hold = fn _event, _measurements, meta, _config ->
      if Process.get(handler) == :armed and meta.query =~ "pg_advisory_xact_lock" do
        Process.delete(handler)
        send(test, {:held, self()})

        receive do
          :go_on -> :ok
        after
          20_000 -> raise "never told to go on"
        end
      end
    end

    :ok = :telemetry.attach(handler, [:sixnet, :repo, :query], hold, nil)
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

  # `fun` in a transaction that has done everything but commit.
  defp held_open(fun) do
    test = self()

    task =
      Task.async(fn ->
        unboxed(fn ->
          AfterCommit.transact(fn ->
            result = fun.()
            send(test, {:held, self()})

            receive do
              :go_on -> {:ok, result}
            after
              20_000 -> {:error, :never_told}
            end
          end)
        end)
      end)

    pid = task.pid
    assert_receive {:held, ^pid}, 10_000
    task
  end

  # `fun` on a connection of its own, and the backend that connection is.
  defp start(fun) do
    test = self()

    task =
      Task.async(fn ->
        unboxed(fn ->
          %{rows: [[backend]]} = Repo.query!("SELECT pg_backend_pid()")
          send(test, {:connected, self(), backend})
          fun.()
        end)
      end)

    pid = task.pid
    assert_receive {:connected, ^pid, backend}, 10_000
    {task, backend}
  end

  defp await_blocked({task, backend}, left \\ 2_000) do
    %{rows: [[blocked]]} =
      unboxed(fn -> Repo.query!("SELECT cardinality(pg_blocking_pids($1)) > 0", [backend]) end)

    cond do
      blocked ->
        :ok

      early = Task.yield(task, 5) ->
        flunk("it did not wait, and answered #{inspect(early)}")

      left == 0 ->
        flunk("it neither waited nor answered")

      true ->
        await_blocked({task, backend}, left - 1)
    end
  end

  # All at once, each on a connection of its own.
  defp race(funs) do
    parent = self()

    tasks =
      for fun <- funs do
        Task.async(fn ->
          unboxed(fn ->
            send(parent, {:ready, self()})
            receive do: (:go -> fun.())
          end)
        end)
      end

    for %{pid: pid} <- tasks, do: assert_receive({:ready, ^pid}, 5_000)
    for %{pid: pid} <- tasks, do: send(pid, :go)
    Task.await_many(tasks, 30_000)
  end

  describe "beside a `DELETE` of the old node" do
    test "that is first, the node is revoked once and by it", ctx do
      new = join!(ctx.one)
      assert {{:ok, _}, :ok} = in_turn(fn -> delete(ctx.one, ctx.old) end, fn -> job(new) end)

      assert reasons(ctx.old) == ["deleted"]
      assert live(ctx.one) == [new.id]
    end

    test "that is second, the node is revoked once and by the job", ctx do
      new = join!(ctx.one)
      assert {:ok, {:ok, _}} = in_turn(fn -> job(new) end, fn -> delete(ctx.one, ctx.old) end)

      assert reasons(ctx.old) == ["replaced"]
      assert live(ctx.one) == [new.id]
    end

    test "by another tenant that has it too, both let go and it is gone", ctx do
      unboxed(fn ->
        material = mint!(ctx.two, false)
        {:ok, _attached} = EnrollmentFlow.attach(Repo.get!(Node, ctx.old.id), material.trade)
      end)

      new = join!(ctx.one)
      assert [:ok, {:ok, _}] = race([fn -> job(new) end, fn -> delete(ctx.two, ctx.old) end])

      assert unboxed(fn -> NodeClaims.live(ctx.old.id) end) == []
      assert unboxed(fn -> Repo.get!(Node, ctx.old.id) end).status == :revoked
      assert live(ctx.one) == [new.id]
      assert live(ctx.two) == []
    end
  end

  describe "beside a `DELETE` of the new node" do
    # Read again under the locks: when the job began the new node was there.
    test "that is first, the old node stays", ctx do
      new = join!(ctx.one)
      assert {{:ok, _}, :ok} = in_turn(fn -> delete(ctx.one, new) end, fn -> job(new) end)

      assert reasons(ctx.old) == []
      assert live(ctx.one) == [ctx.old.id]
    end

    test "that is second, each is revoked by its own", ctx do
      new = join!(ctx.one)
      assert {:ok, {:ok, _}} = in_turn(fn -> job(new) end, fn -> delete(ctx.one, new) end)

      assert {reasons(ctx.old), reasons(new)} == {["replaced"], ["deleted"]}
      assert live(ctx.one) == []
    end
  end

  describe "beside a second join" do
    test "that registers after the job began, its node is not revoked", ctx do
      new = join!(ctx.one)
      material = unboxed(fn -> mint!(ctx.one, true) end)

      assert {:ok, %Node{id: second} = node} =
               in_turn(fn -> job(new) end, fn -> register!(ctx.one, material) end)

      assert live(ctx.one) == [new.id, second]
      {:ok, _exchanged} = unboxed(fn -> EnrollmentFlow.exchange(node, material.trade) end)
      assert unboxed(fn -> job(%{enrollment: material.trade.enrollment_id}) end) == :ok
      assert live(ctx.one) == [second]
    end

    test "that registers first, its node is not revoked either", ctx do
      new = join!(ctx.one)
      material = unboxed(fn -> mint!(ctx.one, true) end)

      registering = held_open(fn -> register!(ctx.one, material) end)
      waiting = start(fn -> job(new) end)
      await_blocked(waiting)
      send(registering.pid, :go_on)

      assert {:ok, %Node{id: second}} = Task.await(registering, 20_000)
      assert waiting |> elem(0) |> Task.await(20_000) == :ok
      assert live(ctx.one) == [new.id, second]
      assert reasons(ctx.old) == ["replaced"]
    end

    test "whose job runs at the same moment, the last to register stays", ctx do
      [first, second, third] = for _ <- 1..3, do: join!(ctx.one)
      jobs = for joined <- [first, second, third], do: fn -> job(joined) end

      assert race(jobs ++ jobs) == List.duplicate(:ok, 6)
      assert live(ctx.one) == [third.id]
      for node <- [ctx.old, first, second], do: assert(reasons(node) == ["replaced"])
    end

    test "and the exchange sent twice at once, one job is queued", ctx do
      {node, trade} =
        unboxed(fn ->
          material = mint!(ctx.one, true)
          {register!(ctx.one, material), material.trade}
        end)

      exchange = fn -> EnrollmentFlow.exchange(node, trade) end
      assert [{:ok, same}, {:ok, same}] = race([exchange, exchange])

      queued =
        from(job in Oban.Job,
          where: job.worker == ^inspect(ReplacementWorker),
          where: fragment("?->>'enrollment_id'", job.args) == ^trade.enrollment_id
        )

      assert unboxed(fn -> Repo.aggregate(queued, :count) end) == 1
    end
  end
end
