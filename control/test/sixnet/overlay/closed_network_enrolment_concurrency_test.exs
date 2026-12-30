defmodule Sixnet.Overlay.ClosedNetworkEnrolmentConcurrencyTest do
  @moduledoc """
  A close and an enrolment that meet, on real connections: whichever of the
  close's transaction and the enrolment's comes second waits for the first and
  decides by what it left. In a sandboxed test nothing ever waits.

  Most hold a close that has not committed, start one step of an enrolment, see
  it wait, and let the close commit. The others close a network that machines and
  computers are being enrolled into without a pause, and see that an enrolment
  that comes after a close has its turn after it.

  It runs unsandboxed and deletes what it committed.
  """

  use ExUnit.Case, async: false

  import Ecto.Query
  import Sixnet.AccountsFixtures

  import Sixnet.OverlayFixtures,
    only: [case_runtime_fixture: 2, enrollment_fixture: 2, gateway_fixture: 1]

  alias Ecto.Adapters.SQL.Sandbox
  alias Sixnet.Actor
  alias Sixnet.ActorHelpers
  alias Sixnet.AfterCommit
  alias Sixnet.Overlay
  alias Sixnet.Overlay.CAKey
  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Overlay.EnrollmentFlow
  alias Sixnet.Overlay.Head.Client
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaim
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.Roster
  alias Sixnet.Repo
  alias Sixnet.Subjects
  alias Sixnet.Subjects.Subject

  setup do
    Sixnet.Unboxed.discard_commits_on_exit()
    Req.Test.set_req_test_to_shared()
    unique = System.unique_integer([:positive])

    {network, machine} =
      unboxed(fn ->
        network = organization_fixture()
        {network, machine_fixture(%{organization: network})}
      end)

    on_exit(fn ->
      unboxed(fn ->
        Repo.delete!(Repo.get!(Network, network.id))
        Repo.delete_all(from(n in Node, where: n.head_node_id == ^"hn-#{unique}"))
      end)
    end)

    ctx = %{
      network: network,
      machine: machine,
      actor: Actor.system(:test, network_id: network.id),
      unique: unique
    }

    head(ctx, fn -> :ok end)
    ctx
  end

  test "a mint that finds a close under way waits for it, and writes nothing", ctx do
    close = closing(ctx)
    mint = start(fn -> EnrollmentFlow.create_for_machine(ctx.actor, ctx.machine) end)
    await_blocked(mint)
    commit(close)

    assert answer(mint) == {:error, :organization_closed}
    assert enrollments(ctx) == []
    refute_received :asked_for_a_key
  end

  test "a runtime's mint that finds a close under way waits for it, and writes nothing", ctx do
    runtime = unboxed(fn -> case_runtime_fixture(ctx.actor, %{}) end)
    close = closing(ctx)
    mint = start(fn -> EnrollmentFlow.create_for_runtime(ctx.actor, runtime) end)
    await_blocked(mint)
    commit(close)

    assert answer(mint) == {:error, :organization_closed}
    refute_received :asked_for_a_key
  end

  test "a person's mint that finds a close under way waits for it: they are no member", ctx do
    person =
      unboxed(fn ->
        person = user_fixture()
        organization_membership_fixture(ctx.network, person)
        person
      end)

    close = closing(ctx)
    mint = start(fn -> EnrollmentFlow.create_for_user(ctx.actor, person, "laptop") end)
    await_blocked(mint)
    commit(close)

    assert answer(mint) == {:error, :subject_not_in_organization}
    refute_received :asked_for_a_key
  end

  test "a key that comes back while a close is under way is not issued", ctx do
    test = self()

    head(ctx, fn ->
      send(test, {:close, self()})

      receive do
        :closing -> :ok
      after
        10_000 -> flunk("no close was begun")
      end
    end)

    mint = start(fn -> EnrollmentFlow.create_for_machine(ctx.actor, ctx.machine) end)
    assert_receive {:close, asked}, 10_000
    close = closing(ctx)
    send(asked, :closing)
    await_blocked(mint)
    commit(close)

    assert answer(mint) == {:error, :organization_closed}
    assert enrollments(ctx) == [:expired]
    assert_received :took_the_key_back
  end

  test "a registration that finds a close under way waits for it, and binds nothing", ctx do
    {:ok, _minted} = unboxed(fn -> EnrollmentFlow.create_for_machine(ctx.actor, ctx.machine) end)
    close = closing(ctx)

    registration = start(fn -> register(ctx) end)
    await_blocked(registration)
    commit(close)

    assert answer(registration) == {:error, :refused}
    assert enrollments(ctx) == [:issued]
  end

  test "an exchange that finds a close under way waits for it, and gives nothing", ctx do
    {node, trade} =
      unboxed(fn ->
        {:ok, %{enrollment: %{id: id}, nonce: nonce}} =
          EnrollmentFlow.create_for_machine(ctx.actor, ctx.machine)

        {:ok, %{node_id: node}} = register(ctx)
        {Repo.get!(Node, node), %{enrollment_id: id, nonce: nonce}}
      end)

    close = closing(ctx)
    exchange = start(fn -> EnrollmentFlow.exchange(node, trade) end)
    await_blocked(exchange)
    commit(close)

    assert answer(exchange) == {:error, :organization_closed}
    assert enrollments(ctx) == [:registered]
  end

  test "a close does not wait for enrolments to stop", ctx do
    %{network: network, actor: actor} = ctx
    slow_head(ctx)

    machines =
      unboxed(fn -> for _ <- 1..at_once(), do: machine_fixture(%{organization: network}) end)

    closes_beside(network, machines, fn machine ->
      EnrollmentFlow.create_for_machine(actor, machine)
    end)
  end

  describe "a computer's join" do
    setup ctx do
      # A join that is answered carries the platform's root, and mints it.
      on_exit(fn -> unboxed(fn -> Repo.delete_all(CAKey) end) end)
      on_exit(fn -> forget_nodes(ctx.network) end)

      unboxed(fn ->
        gateway_fixture(ActorHelpers.actor_for(user_fixture(), ctx.network, :manage))
      end)

      :ok
    end

    test "that finds a close under way waits for it, and writes nothing", ctx do
      guest = computer!(ctx)
      close = closing(ctx)
      join = start(fn -> enrol(ctx, guest) end)
      await_blocked(join)
      commit(close)

      assert answer(join) == {:error, :organization_closed}
      assert enrollments(ctx, guest.machine) == []
      refute_received :asked_for_a_key
    end

    test "that would keep its node waits for a close under way too, and keeps the node", ctx do
      guest = computer!(ctx)
      node = joined!(ctx, guest)
      key = [node_key: node.node_key]
      assert unboxed(fn -> enrol(ctx, guest, key) end) == {:ok, {:kept, node.node_id}}

      close = closing(ctx)
      join = start(fn -> enrol(ctx, guest, key) end)
      await_blocked(join)
      commit(close)

      assert answer(join) == {:error, :organization_closed}
      assert unboxed(fn -> Repo.get!(Node, node.node_id) end).status == :active
    end

    test "that comes after a close has its turn after it", ctx do
      [first, second] = for _ <- 1..2, do: computer!(ctx)

      # The first has the enrollment lock, and the close is behind it.
      held = held_at_the_lock(fn -> enrol(ctx, first) end)
      close = start(fn -> Roster.close_network(ctx.network) end)
      await_blocked(close)
      later = start(fn -> enrol(ctx, second) end)
      await_blocked(later)

      send(held.pid, :go_on)
      assert {:ok, %Network{closed_at: %DateTime{}}} = answer(close)
      assert answer(later) == {:error, :organization_closed}
      assert enrollments(ctx, second.machine) == []
      Task.await(held, 20_000)
    end

    test "is not what a close waits for the last of", ctx do
      slow_head(ctx)
      guests = for _ <- 1..at_once(), do: computer!(ctx)
      closes_beside(ctx.network, guests, &enrol(ctx, &1))
    end
  end

  # Fewer than the pool has connections, so that what a close waits for is a
  # lock and not a connection.
  defp at_once, do: min(8, Repo.config()[:pool_size] - 2)

  # Closes the network while each of `subjects` is enrolled again and again.
  defp closes_beside(network, subjects, enrol) do
    counter = :counters.new(1, [])

    enrolling =
      for subject <- subjects do
        Task.async(fn -> enrol_until_refused(fn -> enrol.(subject) end, counter) end)
      end

    await_count(counter, 5 * length(subjects))
    close = Task.async(fn -> unboxed(fn -> Roster.close_network(network) end) end)

    # A close takes some milliseconds here, and the database gives a statement
    # 15 seconds. This is far from both.
    assert {:ok, {:ok, %Network{closed_at: %DateTime{}}}} = Task.yield(close, 7_000)

    # They were enrolling until it closed, and it is why they stopped.
    assert enrolling |> Task.await_many(20_000) |> Enum.uniq() == [{:error, :organization_closed}]
  end

  defp enrol_until_refused(enrol, counter) do
    with {:ok, _minted} <- unboxed(enrol) do
      :counters.add(counter, 1, 1)
      enrol_until_refused(enrol, counter)
    end
  end

  # A computer and the machine made for it.
  defp computer!(%{network: %Network{id: network_id}}) do
    unboxed(fn ->
      {:ok, computer} =
        Subjects.put(%{
          id: UUIDv7.generate(),
          kind: "computer",
          label: "guest",
          runner: "test-runner",
          organization_id: network_id
        })

      machine = machine_fixture(%{organization_id: network_id, computer_id: computer.id})
      %{computer: computer, machine: machine}
    end)
  end

  defp enrol(ctx, %{computer: computer, machine: machine}, opts \\ []),
    do: Overlay.enroll_computer(ctx.actor, ctx.network, computer, machine, opts)

  # The enrolment of a node that has joined as this computer's.
  defp joined!(ctx, %{computer: computer, machine: machine}) do
    unboxed(fn ->
      enrollment_fixture(ctx.actor,
        machine_id: machine.id,
        computer_id: computer.id,
        state: :exchanged
      )
    end)
  end

  # The nodes with a place in the network or an enrolment for it, and the
  # gateway's machine.
  defp forget_nodes(%Network{id: network_id}) do
    unboxed(fn ->
      places = from(g in NodeGrant, where: g.organization_id == ^network_id, select: g.node_id)
      bound = from(e in Enrollment, where: e.organization_id == ^network_id, select: e.node_id)
      nodes = Enum.reject(Repo.all(places) ++ Repo.all(bound), &is_nil/1)

      claims = from(c in NodeClaim, where: c.node_id in ^nodes and not is_nil(c.machine_id))
      machines = Repo.all(from(c in claims, select: c.machine_id))
      Repo.delete_all(from(n in Node, where: n.id in ^nodes))
      Repo.delete_all(from(s in Subject, where: s.id in ^machines))
    end)
  end

  # `fun` on a connection of its own, held once it has its first advisory lock
  # until it is told to go on.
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

  defp await_count(counter, count, left \\ 4_000) do
    cond do
      :counters.get(counter, 1) >= count ->
        :ok

      left == 0 ->
        flunk("#{:counters.get(counter, 1)} enrolments, not #{count}")

      true ->
        Process.sleep(5)
        await_count(counter, count, left - 1)
    end
  end

  defp register(ctx) do
    EnrollmentFlow.register(%{
      preauth_key_id: "pak-#{ctx.unique}",
      node_key: "nodekey:#{ctx.unique}",
      machine_key: "mkey:#{ctx.unique}",
      head_node_id: "hn-#{ctx.unique}"
    })
  end

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)

  defp head(ctx, meanwhile) do
    test = self()

    Req.Test.stub(Client, fn
      %{method: "POST"} = conn ->
        send(test, :asked_for_a_key)
        meanwhile.()
        key = %{"id" => "pak-#{ctx.unique}", "key" => "hskey-#{ctx.unique}"}
        Req.Test.json(conn, %{"preAuthKey" => key})

      conn ->
        send(test, :took_the_key_back)
        Plug.Conn.send_resp(conn, 200, "{}")
    end)
  end

  # A head that takes its time, and gives each enrolment a key of its own.
  defp slow_head(ctx) do
    Req.Test.stub(Client, fn
      %{method: "POST"} = conn ->
        Process.sleep(20)
        id = "pak-#{ctx.unique}-#{System.unique_integer([:positive])}"
        Req.Test.json(conn, %{"preAuthKey" => %{"id" => id, "key" => id}})

      conn ->
        Plug.Conn.send_resp(conn, 200, "{}")
    end)
  end

  defp enrollments(ctx, machine \\ nil) do
    %{id: machine_id} = machine || ctx.machine

    unboxed(fn ->
      Repo.all(from(e in Enrollment, where: e.machine_id == ^machine_id, select: e.state))
    end)
  end

  # A close that has done everything but commit.
  defp closing(ctx) do
    test = self()

    {task, _backend} =
      start(fn ->
        AfterCommit.transact(fn ->
          {:ok, closed} = Roster.close_network(ctx.network)
          send(test, {:closing, self()})

          receive do
            :commit -> {:ok, closed}
          after
            20_000 -> {:error, :never_told}
          end
        end)
      end)

    pid = task.pid
    assert_receive {:closing, ^pid}, 10_000
    task
  end

  defp commit(task) do
    send(task.pid, :commit)
    assert {:ok, %Network{closed_at: %DateTime{}}} = Task.await(task, 20_000)
  end

  defp answer({task, _backend}), do: Task.await(task, 20_000)

  # `fun` on a connection of its own, and the backend that connection is.
  defp start(fun) do
    test = self()

    task =
      Task.async(fn ->
        Sandbox.unboxed_run(Repo, fn ->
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
end
