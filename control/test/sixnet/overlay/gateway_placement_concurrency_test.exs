defmodule Sixnet.Overlay.GatewayPlacementConcurrencyTest do
  @moduledoc """
  Two placements of a gateway in one network at once, on real connections.

  A placement is three transactions, and it holds a session lock on its network
  across them (`Sixnet.Overlay.Platform.place_gateway/3`). The sandbox's one
  connection is one session, to which that lock is always free, so only here
  can a second placement be made to wait for a first.

  Each test stops the first placement where it has looked for another node's
  listener and written nothing yet, starts the second, and sees that it waits.
  """

  use ExUnit.Case, async: false

  import Ecto.Query
  import ExUnit.CaptureLog
  import Sixnet.AccountsFixtures
  import Sixnet.OverlayFixtures
  import Sixnet.Unboxed

  alias Ecto.Adapters.SQL.Sandbox
  alias Sixnet.Actor
  alias Sixnet.Overlay
  alias Sixnet.Overlay.GatewayPlacementWorker
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Grants.Slot
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeGrantEvent
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.NodeServiceEvent
  alias Sixnet.Overlay.Platform
  alias Sixnet.Overlay.Services
  alias Sixnet.Repo
  alias Sixnet.Subjects.Subject

  @probe {__MODULE__, :stop_after_the_look}

  setup do
    discard_commits_on_exit()
    :persistent_term.erase({GatewayPlacementWorker, :causes})

    # Whatever this makes is committed, so what removes it is here first, and
    # goes by what was there before: nothing else commits while an unboxed
    # test runs. The platform's network is seeded and stays, so the prefix and
    # the host slots a placement there gives it are put back as they were.
    platform = Network.platform_id()

    was =
      unboxed(fn ->
        %{
          nodes: Repo.all(from(n in Node, select: n.id)),
          subjects: Repo.all(from(s in Subject, select: s.id)),
          networks: Repo.all(from(n in Network, select: n.id)),
          prefix:
            Repo.one(from(n in Network, where: n.id == ^platform, select: n.overlay_prefix)),
          slots: Repo.aggregate(from(s in Slot, where: s.organization_id == ^platform), :count)
        }
      end)

    assert was.slots == 0, "the platform's network has host slots another test committed"

    on_exit(fn ->
      :persistent_term.erase({GatewayPlacementWorker, :causes})

      unboxed(fn ->
        Repo.delete_all(from(n in Node, where: n.id not in ^was.nodes))
        Repo.delete_all(from(s in Subject, where: s.id not in ^was.subjects))
        Repo.delete_all(from(n in Network, where: n.id not in ^was.networks))
        Repo.delete_all(from(s in Slot, where: s.organization_id == ^platform))

        Repo.update_all(from(n in Network, where: n.id == ^platform),
          set: [overlay_prefix: was.prefix]
        )
      end)
    end)

    made =
      unboxed(fn ->
        scope = overlay_scope_fixture()
        platform = platform_scope(scope)
        %{node: gateway} = gateway_fixture(platform)

        machine = machine_fixture(%{organization: system_org_fixture()})
        second = %{name: "gateway-two", machine_id: machine.id, head_node_id: "hn-#{unique()}"}
        {:ok, other} = Overlay.enroll_node(platform, second)

        # A network with a device in it and no gateway, and another like it.
        _device = machine_node_fixture(scope)
        elsewhere = bound_to(scope, organization_fixture())
        _far = machine_node_fixture(elsewhere)

        %{
          gateway: gateway,
          other: other,
          network: Repo.get!(Network, scope.network_id),
          elsewhere: Repo.get!(Network, elsewhere.network_id)
        }
      end)

    parent = self()
    handler = {__MODULE__, make_ref()}

    # A placement's first question, once it has its lock, is whether another
    # node's listener stands. The process that asks to be stopped is stopped
    # when that question has been answered.
    :ok =
      :telemetry.attach(
        handler,
        [:sixnet, :repo, :query],
        fn _event, _measurements, metadata, _config ->
          if Process.get(@probe) == :stop and looks_for_a_listener?(metadata.query) do
            Process.put(@probe, :stopped)
            send(parent, {:looked, self()})

            receive do
              :go_on -> :ok
            after
              20_000 -> raise "the test did not let the placement go on"
            end
          end
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    made
  end

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)

  # The network's listeners alone. What finds the installation's gateway reads
  # them joined to their claims, and a pass asks where the gateway's listener
  # was removed with a subquery, before it takes any lock.
  defp looks_for_a_listener?(query) do
    query =~ ~s(FROM "node_services") and not (query =~ "JOIN") and
      not (query =~ ~r/exists/i)
  end

  defp unique, do: System.unique_integer([:positive])

  defp actor, do: Actor.system(:test, network_id: Network.platform_id())

  defp in_task(fun), do: Task.async(fn -> unboxed(fun) end)

  # A task that is stopped once its placement has looked and written nothing.
  defp stopped(fun) do
    task =
      in_task(fn ->
        Process.put(@probe, :stop)
        fun.()
      end)

    assert_receive {:looked, pid}, 20_000
    {task, pid}
  end

  defp place_of(node, network) do
    unboxed(fn -> Repo.get_by(NodeGrant, node_id: node.id, organization_id: network.id) end)
  end

  # The kinds of every fact the two ledgers a placement writes hold for the
  # network, in order. Each network here begins with its device's `granted`.
  defp facts(network) do
    unboxed(fn ->
      for ledger <- [NodeGrantEvent, NodeServiceEvent] do
        Repo.all(
          from(event in ledger,
            where: event.organization_id == ^network.id,
            order_by: event.seq,
            select: event.kind
          )
        )
      end
    end)
  end

  @placed [["granted", "granted"], ["declared", "approved"]]

  test "of two different nodes placed at once in one network, the second waits for the first " <>
         "and is refused with nothing written",
       %{gateway: gateway, other: other, network: network, elsewhere: elsewhere} do
    assert facts(network) == [["granted"], []]
    {first, pid} = stopped(fn -> Platform.place_gateway(actor(), gateway, network) end)
    second = in_task(fn -> Platform.place_gateway(actor(), other, network) end)
    assert Task.yield(second, 1_000) == nil

    # A placement in another network is held up by neither.
    assert {:ok, %{service: %{status: :approved}}} =
             unboxed(fn -> Platform.place_gateway(actor(), gateway, elsewhere) end)

    send(pid, :go_on)
    assert {:ok, %{service: %{status: :approved}}} = Task.await(first, 20_000)
    assert Task.await(second, 20_000) == {:error, :gateway_already_placed}

    assert is_nil(place_of(other, network))
    assert %NodeGrant{status: :active} = place_of(gateway, network)
    assert facts(network) == @placed
  end

  test "a pass of the job and an enrolment's placement at once in one network leave one of " <>
         "each fact, and neither is refused",
       %{gateway: gateway, network: network, elsewhere: elsewhere} do
    {pass, pid} = stopped(fn -> GatewayPlacementWorker.perform(%Oban.Job{}) end)
    enrolment = in_task(fn -> Overlay.ensure_gateway(network) end)
    assert Task.yield(enrolment, 1_000) == nil

    send(pid, :go_on)
    assert Task.await(pass, 20_000) == :ok
    assert {:ok, %{port: 443}} = Task.await(enrolment, 20_000)

    assert %NodeGrant{status: :active} = place_of(gateway, network)
    assert facts(network) == @placed
    # The pass went on to the other network.
    assert facts(elsewhere) == @placed
    assert unboxed(fn -> Grants.networks_without_gateway() end) == []
    assert :persistent_term.get({GatewayPlacementWorker, :causes}, []) == []
  end

  describe "the placement lock" do
    test "is not waited for past five seconds: the placement gives up with nothing written, " <>
           "and an enrolment answers that the network has no gateway",
         %{gateway: gateway, other: other, network: network} do
      {first, pid} = stopped(fn -> Platform.place_gateway(actor(), gateway, network) end)
      began = System.monotonic_time(:millisecond)

      second = in_task(fn -> Platform.place_gateway(actor(), other, network) end)
      enrolment = in_task(fn -> Overlay.ensure_gateway(network) end)

      log =
        capture_log(fn ->
          assert Task.await(second, 15_000) == {:error, :placement_busy}
          assert Task.await(enrolment, 15_000) == {:error, :no_gateway}
        end)

      waited = System.monotonic_time(:millisecond) - began
      assert waited >= 5_000 and waited < 9_000
      assert log =~ "could not place the platform gateway #{gateway.id}"
      assert log =~ ":placement_busy"
      assert is_nil(place_of(other, network))
      assert facts(network) == [["granted"], []]

      send(pid, :go_on)
      assert {:ok, %{service: %{status: :approved}}} = Task.await(first, 20_000)
    end

    test "is given back by a placement that raises half way",
         %{gateway: gateway, network: network} do
      assert_raise RuntimeError, "half way", fn ->
        unboxed(fn -> Platform.placing(network.id, fn -> raise "half way" end) end)
      end

      assert {:ok, %{service: %{status: :approved}}} = promptly(gateway, network)
    end

    test "is given back when the process that holds it is killed half way",
         %{gateway: gateway, network: network} do
      test = self()

      holder =
        spawn(fn ->
          unboxed(fn ->
            Process.put(@probe, :stop)
            send(test, {:done, Platform.place_gateway(actor(), gateway, network)})
          end)
        end)

      assert_receive {:looked, ^holder}, 20_000
      down = Process.monitor(holder)

      capture_log(fn ->
        Process.exit(holder, :kill)
        assert_receive {:DOWN, ^down, :process, ^holder, :killed}, 5_000
        assert {:ok, %{service: %{status: :approved}}} = promptly(gateway, network)
      end)

      refute_received {:done, _result}
    end

    # A session that no longer holds the lock cannot answer that it gave it
    # back. Nothing can tell that from a lock it still holds and could not
    # release, so the session is ended.
    test "has its session ended when the database does not say it was given back",
         %{gateway: gateway, network: network} do
      log =
        capture_log(fn ->
          backend =
            unboxed(fn ->
              Platform.placing(network.id, fn ->
                Repo.query!("SELECT pg_advisory_unlock_all()")
                %{rows: [[backend]]} = Repo.query!("SELECT pg_backend_pid()")
                send(self(), {:backend, backend})
                :lost
              end)
            end)

          assert backend == :lost
        end)

      assert log =~ "The placement lock of network #{network.id} was not given back"
      assert_received {:backend, backend}

      gone? = fn ->
        unboxed(fn ->
          Repo.query!("SELECT count(*) FROM pg_stat_activity WHERE pid = $1", [backend]).rows
        end) == [[0]]
      end

      assert Enum.any?(1..50, fn _ -> gone?.() or (Process.sleep(100) && false) end)
      assert {:ok, %{service: %{status: :approved}}} = promptly(gateway, network)
    end
  end

  # The placement locks held on the network in this database, by any session,
  # as `pg_locks` has them: the class, and `2` for the two-number form of an
  # advisory lock, which is the only form this class is.
  defp held(network) do
    unboxed(fn ->
      Repo.query!(
        """
        SELECT classid::int4, objsubid::int4 FROM pg_locks
        WHERE locktype = 'advisory' AND objid = hashtext($1::text)::oid AND granted
          AND database = (SELECT oid FROM pg_database WHERE datname = current_database())
        """,
        [network.id]
      ).rows
    end)
  end

  describe "the placement lock's key" do
    # Every other advisory lock here is the one-number form. Were this one
    # too, it would be in their key space, and could meet one of theirs.
    test "is the two-number form, in a class of its own",
         %{gateway: gateway, network: network} do
      assert held(network) == []
      {first, pid} = stopped(fn -> Platform.place_gateway(actor(), gateway, network) end)
      assert held(network) == [[6_443, 2]]

      send(pid, :go_on)
      assert {:ok, %{service: %{status: :approved}}} = Task.await(first, 20_000)
      assert held(network) == []
    end
  end

  describe "a placement waiting for the lock" do
    # A waiter that slept on its connection would take one from the pool for
    # the whole of its wait, and a few of them the whole pool. The sandbox
    # gives every process here a connection of its own for as long as it
    # lives, so the pool cannot show it. What is held is that the waiter is
    # never asleep inside a checkout: seen where it is, each time it sleeps.
    test "holds no connection between two asks", %{gateway: gateway, network: network} do
      {first, pid} = stopped(fn -> Platform.place_gateway(actor(), gateway, network) end)
      waiter = in_task(fn -> Platform.placing(network.id, fn -> :through end) end)

      asleep =
        for _ <- 1..150,
            Process.sleep(10) == :ok,
            {:current_stacktrace, frames} = Process.info(waiter.pid, :current_stacktrace),
            Enum.any?(frames, &match?({Process, :sleep, 1, _where}, &1)) do
          for {module, function, _arity, _where} <- frames, do: {module, function}
        end

      assert length(asleep) > 20
      assert {Platform, :placing} in List.flatten(asleep)

      for frames <- asleep, {module, function} <- frames do
        refute module in [DBConnection, Ecto.Adapters.SQL],
               "asleep inside #{inspect(module)}.#{function}"
      end

      send(pid, :go_on)
      assert {:ok, %{service: %{status: :approved}}} = Task.await(first, 20_000)
      assert Task.await(waiter, 20_000) == :through
    end
  end

  # The Gentility import places from inside its own transaction. There the
  # three writers join that transaction, and the lock is the transaction's.
  describe "a placement inside a caller's transaction" do
    # The sequence a session lock leaked on: the database refuses a write and
    # aborts the transaction, after which it refuses every statement, the
    # unlock among them, and the connection went back to the pool holding the
    # lock. The gateway's place in the network ended, so the address is
    # refused by the index that gives a place once.
    test "leaves no lock when the database aborts the transaction, and the next goes through",
         %{gateway: gateway, other: other, network: network} do
      unboxed(fn ->
        {:ok, %{grant: grant, service: service}} =
          Platform.place_gateway(actor(), gateway, network)

        {:ok, %NodeService{}} = Services.remove(actor(), service, "moved")
        {:ok, _ended} = Grants.deactivate(actor(), grant, "moved")
      end)

      test = self()

      log =
        capture_log(fn ->
          outcome =
            unboxed(fn ->
              Repo.transaction(fn ->
                answer = Platform.place_gateway(actor(), gateway, network)
                # Asked from another session: this one's is refused everything.
                send(test, {:held, Task.await(Task.async(fn -> held(network) end))})
                send(test, {:after, Repo.query("SELECT 1")})
                answer
              end)
            end)

          send(test, {:outcome, outcome})
        end)

      # The database ended the lock when it aborted the transaction, before
      # the transaction was over: nothing was left for the placement to give
      # back, and nothing it could have asked.
      assert_received {:held, []}

      assert_received {:after,
                       {:error,
                        %DBConnection.ConnectionError{message: "transaction rolling back"}}}

      assert_received {:outcome, {:error, :rollback}}

      refute log =~ "was not given back"
      assert held(network) == []
      assert {:ok, %{service: %{status: :approved}}} = promptly(other, network)
    end

    test "waits for one that holds the session's lock, and holds off one that asks for it, " <>
           "until its transaction ends",
         %{gateway: gateway, network: network} do
      # The session's lock first, and a transaction's behind it.
      {first, pid} = stopped(fn -> Platform.place_gateway(actor(), gateway, network) end)

      within =
        in_task(fn -> Repo.transaction(fn -> Platform.placing(network.id, fn -> :in end) end) end)

      assert Task.yield(within, 1_000) == nil
      send(pid, :go_on)
      assert {:ok, %{service: %{status: :approved}}} = Task.await(first, 20_000)
      assert Task.await(within, 20_000) == {:ok, :in}
      assert held(network) == []

      # A transaction's first, held past the placement to the transaction's
      # end, and the session's behind it.
      test = self()

      holder =
        in_task(fn ->
          Repo.transaction(fn ->
            :through = Platform.placing(network.id, fn -> :through end)
            send(test, :placed)

            receive do
              :end_it -> :ended
            after
              20_000 -> raise "the test did not end the transaction"
            end
          end)
        end)

      assert_receive :placed, 20_000
      assert held(network) == [[6_443, 2]]
      behind = in_task(fn -> Platform.placing(network.id, fn -> :behind end) end)
      assert Task.yield(behind, 1_000) == nil

      send(holder.pid, :end_it)
      assert Task.await(holder, 20_000) == {:ok, :ended}
      assert Task.await(behind, 20_000) == :behind
      assert held(network) == []
    end
  end

  # A placement that had to wait for nothing: well inside the lock's wait.
  defp promptly(gateway, network) do
    task = in_task(fn -> Platform.place_gateway(actor(), gateway, network) end)

    case Task.yield(task, 3_000) do
      {:ok, result} -> result
      nil -> flunk("the placement waited, so the lock was still held")
    end
  end
end
