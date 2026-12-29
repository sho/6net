defmodule Sixnet.Overlay.ClosedNetworkEnrolmentConcurrencyTest do
  @moduledoc """
  A close and an enrolment that meet, on real connections: whichever of the
  close's transaction and the enrolment's comes second waits for the first and
  decides by what it left. In a sandboxed test nothing ever waits.

  Each test but the last holds a close that has not committed, starts one step
  of an enrolment, sees it wait, and lets the close commit. The last closes a
  network that machines are being enrolled into without a pause.

  It runs unsandboxed and deletes what it committed.
  """

  use ExUnit.Case, async: false

  import Ecto.Query
  import Sixnet.AccountsFixtures
  import Sixnet.OverlayFixtures, only: [case_runtime_fixture: 2]

  alias Ecto.Adapters.SQL.Sandbox
  alias Sixnet.Actor
  alias Sixnet.AfterCommit
  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Overlay.EnrollmentFlow
  alias Sixnet.Overlay.Head.Client
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.Roster
  alias Sixnet.Repo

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
    counter = :counters.new(1, [])

    Req.Test.stub(Client, fn
      %{method: "POST"} = conn ->
        Process.sleep(20)
        id = "pak-#{ctx.unique}-#{System.unique_integer([:positive])}"
        Req.Test.json(conn, %{"preAuthKey" => %{"id" => id, "key" => id}})

      conn ->
        Plug.Conn.send_resp(conn, 200, "{}")
    end)

    # Fewer than the pool has connections, so that what the close waits for is
    # a lock and not a connection.
    at_once = min(8, Repo.config()[:pool_size] - 2)

    machines =
      unboxed(fn -> for _ <- 1..at_once, do: machine_fixture(%{organization: network}) end)

    enrolling =
      for machine <- machines do
        Task.async(fn -> enrol_until_refused(actor, machine, counter) end)
      end

    await_count(counter, 5 * at_once)
    close = Task.async(fn -> unboxed(fn -> Roster.close_network(network) end) end)

    # A close takes some milliseconds here, and the database gives a statement
    # 15 seconds. This is far from both.
    assert {:ok, {:ok, %Network{closed_at: %DateTime{}}}} = Task.yield(close, 7_000)

    # They were enrolling until it closed, and it is why they stopped.
    assert enrolling |> Task.await_many(20_000) |> Enum.uniq() == [{:error, :organization_closed}]
  end

  defp enrol_until_refused(actor, machine, counter) do
    with {:ok, _minted} <-
           unboxed(fn -> EnrollmentFlow.create_for_machine(actor, machine) end) do
      :counters.add(counter, 1, 1)
      enrol_until_refused(actor, machine, counter)
    end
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

  defp enrollments(ctx) do
    unboxed(fn ->
      Repo.all(from(e in Enrollment, where: e.machine_id == ^ctx.machine.id, select: e.state))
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
