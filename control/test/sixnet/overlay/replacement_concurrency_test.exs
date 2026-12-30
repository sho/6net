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
  import ExUnit.CaptureLog
  import SixnetWeb.ApiHelpers

  alias Ecto.Adapters.SQL.Sandbox
  alias Sixnet.Actor
  alias Sixnet.AfterCommit
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Overlay.EnrollmentFlow
  alias Sixnet.Overlay.GrantWorker
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaim
  alias Sixnet.Overlay.NodeClaims
  alias Sixnet.Overlay.NodeEvent
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.Nodes
  alias Sixnet.Overlay.ReplacementWorker
  alias Sixnet.Repo
  alias Sixnet.Subjects.Subject
  alias Sixnet.Tenants
  alias Sixnet.Tenants.Tenant
  alias SixnetWeb.OverlayRouter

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
      {:ok, exchanged} = EnrollmentFlow.exchange(node, material.trade)

      %{
        id: node.id,
        enrollment: material.trade.enrollment_id,
        trade: material.trade,
        credential: exchanged.node_credential
      }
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

  # Calls `fun` each time this process, in a transaction, has the first of its
  # advisory locks: once in every try.
  defp at_each_try(fun) do
    handler = {__MODULE__, make_ref()}
    Process.put(handler, :armed)

    each = fn _event, _measurements, meta, _config ->
      case Process.get(handler) do
        :armed ->
          if meta.query =~ "pg_advisory_xact_lock" do
            Process.put(handler, :done)
            fun.()
          end

        :done ->
          if meta.query =~ ~r/^rollback$/i, do: Process.put(handler, :armed)

        nil ->
          :ok
      end
    end

    :ok = :telemetry.attach(handler, [:sixnet, :repo, :query], each, nil)
    on_exit(fn -> :telemetry.detach(handler) end)
    fn -> Process.delete(handler) end
  end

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

  # The old node, attached by the machine's own enrolment that replaces, while
  # the job of a node that joined after it is there to take it out.
  describe "beside an attach of the old node, by the machine's next enrolment" do
    setup ctx do
      new = join!(ctx.one)
      %{new: new, next: unboxed(fn -> mint!(ctx.one, true) end)}
    end

    defp share!(ctx) do
      unboxed(fn ->
        material = mint!(ctx.two, false)
        {:ok, _attached} = attach(ctx.old, material)
      end)
    end

    defp attach(%{id: id}, %{trade: trade}),
      do: EnrollmentFlow.attach(Repo.get!(Node, id), trade)

    # The tenants that have the node, each once for every live claim.
    defp holders(%{id: id}),
      do: unboxed(fn -> id |> NodeClaims.live() |> Enum.map(& &1.tenant_id) |> Enum.sort() end)

    test "that is first, the job leaves it, and the attach's own takes the other", ctx do
      attaching = held_open(fn -> attach(ctx.old, ctx.next) end)
      waiting = start(fn -> job(ctx.new) end)
      await_blocked(waiting)
      send(attaching.pid, :go_on)

      assert {:ok, {:ok, _attached}} = Task.await(attaching, 20_000)
      assert waiting |> elem(0) |> Task.await(20_000) == :ok
      assert live(ctx.one) == [ctx.new.id, ctx.old.id]
      assert holders(ctx.old) == [ctx.one.id]

      assert unboxed(fn -> job(%{enrollment: ctx.next.trade.enrollment_id}) end) == :ok
      assert live(ctx.one) == [ctx.old.id]
    end

    test "that is second, a node nobody else has is revoked and the attach refused", ctx do
      assert {:ok, {:error, :refused}} =
               in_turn(fn -> job(ctx.new) end, fn -> attach(ctx.old, ctx.next) end)

      assert live(ctx.one) == [ctx.new.id]
      assert holders(ctx.old) == []
    end

    test "that is second, a node another tenant has too is attached again", ctx do
      share!(ctx)

      assert {:ok, {:ok, _}} =
               in_turn(fn -> job(ctx.new) end, fn -> attach(ctx.old, ctx.next) end)

      assert live(ctx.one) == [ctx.new.id, ctx.old.id]
      assert holders(ctx.old) == Enum.sort([ctx.one.id, ctx.two.id])
      assert reasons(ctx.old) == ["replaced"]
    end

    test "sent twice at the same moment as the job, its claim ends once", ctx do
      share!(ctx)
      attach = fn -> attach(ctx.old, ctx.next) end
      assert [{:ok, same}, {:ok, same}, :ok] = race([attach, attach, fn -> job(ctx.new) end])

      assert holders(ctx.old) == Enum.sort([ctx.one.id, ctx.two.id])
      assert live(ctx.one) == [ctx.new.id, ctx.old.id]
      assert reasons(ctx.old) == ["replaced"]
    end

    test "beside the other tenant's `DELETE`, each ends its own claim", ctx do
      share!(ctx)

      assert [{:ok, _}, {:ok, _}] =
               race([fn -> attach(ctx.old, ctx.next) end, fn -> delete(ctx.two, ctx.old) end])

      assert holders(ctx.old) == [ctx.one.id]
      assert Enum.sort(reasons(ctx.old)) == ["deleted", "replaced"]
    end

    # The attach has read which networks the node is in, and has not locked them.
    test "that the other tenant gets the node during, the attach locks its network too", ctx do
      log =
        capture_log(fn ->
          attaching = held_at_the_lock(fn -> attach(ctx.old, ctx.next) end)
          share!(ctx)
          send(attaching.pid, :go_on)
          assert {:ok, _attached} = Task.await(attaching, 20_000)
        end)

      assert log =~ "org set changed - node_id: #{ctx.old.id}"
      assert holders(ctx.old) == Enum.sort([ctx.one.id, ctx.two.id])
      assert reasons(ctx.old) == ["replaced"]
    end

    # Each try finds the node in one network more than it had locked.
    test "that finds it so at each of three tries is to be sent again, and is good", ctx do
      more = for _ <- 1..2, do: unboxed(&tenant!/0)
      on_exit(fn -> cleanup(Enum.map(more, & &1.id)) end)
      {:ok, others} = Agent.start_link(fn -> [ctx.two | more] end)

      disarm =
        at_each_try(fn ->
          [other | rest] = Agent.get(others, & &1)
          Agent.update(others, fn _ -> rest end)
          fn -> share!(%{ctx | two: other}) end |> Task.async() |> Task.await(20_000)
        end)

      capture_log(fn ->
        assert {503, %{"error" => "retry"}, ["1"]} = attach_over_http(ctx)
      end)

      disarm.()
      assert Agent.get(others, & &1) == []
      assert reasons(ctx.old) == []
      assert length(holders(ctx.old)) == 4
      minted = unboxed(fn -> Repo.get!(Enrollment, ctx.next.trade.enrollment_id) end)
      assert {minted.state, minted.node_id} == {:issued, nil}

      assert {200, %{"node_id" => id}, []} = attach_over_http(ctx)
      assert id == ctx.old.id
      assert reasons(ctx.old) == ["replaced"]
      assert length(holders(ctx.old)) == 4
    end

    defp attach_over_http(ctx) do
      unboxed(fn ->
        conn =
          :post
          |> Plug.Test.conn("/overlay/enroll/attach", Jason.encode!(ctx.next.trade))
          |> Plug.Conn.put_req_header("content-type", "application/json")
          |> Plug.Conn.put_req_header("x-overlay-peer", address!(ctx.one.network, ctx.old.id))
          |> Plug.Conn.put_req_header("x-node-capver", "2")
          |> Plug.Conn.put_req_header("authorization", "Bearer " <> ctx.old.credential)
          |> OverlayRouter.call(OverlayRouter.init([]))

        {conn.status, Jason.decode!(conn.resp_body),
         Plug.Conn.get_resp_header(conn, "retry-after")}
      end)
    end

    # The claim is ended and made in one transaction, so nobody reads the node
    # between the two.
    test "the node is never seen without the tenant's claim, or its place", ctx do
      attaching = held_open(fn -> attach(ctx.old, ctx.next) end)
      assert live(ctx.one) == [ctx.old.id, ctx.new.id]
      assert holders(ctx.old) == [ctx.one.id]

      send(attaching.pid, :go_on)
      assert {:ok, {:ok, _attached}} = Task.await(attaching, 20_000)
      assert holders(ctx.old) == [ctx.one.id]

      place = [node_id: ctx.old.id, organization_id: ctx.one.network]
      assert unboxed(fn -> Repo.get_by!(NodeGrant, place) end).status == :active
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
