defmodule Sixnet.Overlay.MachineAdmissionConcurrencyTest do
  use ExUnit.Case, async: false

  import Sixnet.ActorHelpers

  import Ecto.Query
  import Sixnet.AccountsFixtures
  import Sixnet.OverlayFixtures, only: [stub_head!: 0]
  import Sixnet.Unboxed

  alias Ecto.Adapters.SQL.Sandbox
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.Nodes
  alias Sixnet.Overlay.RenderMark
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.AfterCommit
  alias Sixnet.Repo

  setup do
    stub_head!()
    discard_commits_on_exit()
    scope = Sandbox.unboxed_run(Repo, fn -> workos_user_org_scope_fixture() end)

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        Repo.delete_all(
          from(m in Sixnet.Subjects.Subject, where: m.organization_id == ^scope.network_id)
        )

        Repo.delete!(Repo.get!(Network, scope.network_id))
      end)
    end)

    %{scope: scope}
  end

  test "delete and admission serialize on real connections, in either order", %{scope: scope} do
    for kind <- [:mint, :node], first <- [:delete, :admit] do
      machine =
        Sandbox.unboxed_run(Repo, fn -> machine_fixture(%{organization: network_of(scope)}) end)

      parent = self()

      first_writer =
        Task.async(fn ->
          Sandbox.unboxed_run(Repo, fn ->
            AfterCommit.transact(fn ->
              result = act(first, kind, scope, machine)
              send(parent, {:first_written, self()})

              receive do
                :commit -> result
              after
                5_000 -> flunk("first writer was not released")
              end
            end)
          end)
        end)

      assert_receive {:first_written, writer}, 5_000
      second = if first == :delete, do: :admit, else: :delete

      second_writer =
        Task.async(fn ->
          Sandbox.unboxed_run(Repo, fn ->
            send(parent, :second_started)
            result = act(second, kind, scope, machine)
            send(parent, :second_finished)
            result
          end)
        end)

      assert_receive :second_started, 5_000
      refute_receive :second_finished, 100
      send(writer, :commit)
      assert {:ok, _} = Task.await(first_writer, 5_000)
      result = Task.await(second_writer, 5_000)

      if first == :delete do
        assert {:error, :subject_not_in_organization} = result
      else
        assert {:ok, _} = result
      end

      assert_receive :second_finished

      Sandbox.unboxed_run(Repo, fn ->
        refute Repo.exists?(
                 from(n in Node, where: n.machine_id == ^machine.id and n.status != :revoked)
               )

        refute Repo.exists?(
                 from(e in Enrollment,
                   where:
                     e.machine_id == ^machine.id and
                       e.state in ^[:minting, :issued, :registered, :exchanged]
                 )
               )
      end)
    end
  end

  defp act(:delete, _kind, scope, machine), do: Sixnet.Overlay.remove_machine(scope, machine)

  test "a new org grant rolls back machine deletion and a retry removes everything", %{
    scope: scope
  } do
    {machine, node, org} =
      Sandbox.unboxed_run(Repo, fn ->
        machine = machine_fixture(%{organization: network_of(scope)})
        {:ok, node} = act(:admit, :node, scope, machine)
        org = organization_fixture()
        {:ok, _} = Overlay.prefix(org)
        {machine, node, org}
      end)

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn -> Repo.delete!(Repo.get!(Network, org.id)) end)
    end)

    parent = self()

    grant =
      Task.async(fn ->
        Sandbox.unboxed_run(Repo, fn ->
          AfterCommit.transact(fn ->
            assert {:ok, granted} = Sixnet.Overlay.Grants.ensure(scope, node, org)
            send(parent, {:grant_pending, self()})

            receive do
              :commit -> {:ok, granted}
            after
              5_000 -> flunk("grant was not released")
            end
          end)
        end)
      end)

    assert_receive {:grant_pending, writer}, 5_000

    deletion =
      Task.async(fn ->
        Sandbox.unboxed_run(Repo, fn ->
          send(parent, :delete_started)
          result = Sixnet.Overlay.remove_machine(scope, machine)
          send(parent, :delete_finished)
          result
        end)
      end)

    assert_receive :delete_started, 5_000
    refute_receive :delete_finished, 100
    send(writer, :commit)
    assert {:ok, _} = Task.await(grant, 5_000)
    assert {:error, :machine_access_changed} = Task.await(deletion, 5_000)

    Sandbox.unboxed_run(Repo, fn ->
      assert Repo.get!(Sixnet.Subjects.Subject, machine.id).removed_at == nil
      assert Repo.get!(Node, node.id).status == :active

      refute Repo.exists?(
               from(e in Sixnet.Overlay.NodeEvent,
                 where: e.node_id == ^node.id and e.kind == "revoked"
               )
             )

      assert {:ok, _} = Sixnet.Overlay.remove_machine(scope, machine)
      assert Repo.get!(Sixnet.Subjects.Subject, machine.id).removed_at != nil
      assert Repo.get!(Node, node.id).status == :revoked

      refute Repo.exists?(
               from(g in Sixnet.Overlay.NodeGrant,
                 where: g.node_id == ^node.id and g.status == :active
               )
             )
    end)
  end

  # A render's mark names the node, and its insert takes a lock on the node's
  # row. A revocation waits for the render's lock before it writes that row, and
  # holds nothing of it meanwhile. It is made to wait where the render has its
  # lock alone, and where it has its snapshot too.
  for {moment, statement} <- [
        {"its lock", "SELECT pg_advisory_lock"},
        {"its snapshot", ~s(SELECT o0."id" FROM "oban_jobs")}
      ] do
    test "revocation waiting on render does not hold the node row needed by the render mark, " <>
           "where the render has #{moment}",
         %{scope: scope} do
      node =
        Sandbox.unboxed_run(Repo, fn ->
          machine = machine_fixture(%{organization: network_of(scope)})
          {:ok, node} = act(:admit, :node, scope, machine)
          node
        end)

      parent = self()
      renderer = render_stopped_after(unquote(statement), node)

      revoker =
        Task.async(fn ->
          Sandbox.unboxed_run(Repo, fn ->
            send(parent, :revoke_started)
            result = Nodes.revoke(scope, node, "concurrent removal")
            send(parent, :revoke_finished)
            result
          end)
        end)

      assert_receive :revoke_started, 5_000
      assert Enum.any?(1..200, fn _ -> waits_for_advisory_lock?() or Process.sleep(25) != :ok end)
      refute_receive :revoke_finished, 100

      # Nobody has the row: it can be locked at once, in the strongest way.
      Sandbox.unboxed_run(Repo, fn ->
        assert Repo.one(from(n in Node, where: n.id == ^node.id, lock: "FOR UPDATE NOWAIT"))
      end)

      send(renderer.pid, :go_on)
      assert :ok = Task.await(renderer, 5_000)
      assert {:ok, %Node{status: :revoked}} = Task.await(revoker, 5_000)
      assert_receive :revoke_finished

      # The mark is the render's: it read the node as it was, with no place.
      Sandbox.unboxed_run(Repo, fn ->
        assert Repo.get_by!(RenderMark, node_id: node.id).outcome == :ungranted
      end)
    end
  end

  defp act(:admit, :mint, scope, machine) do
    Overlay.mint_enrollment(scope, %{machine_id: machine.id, nonce_hash: "nonce-#{machine.id}"})
  end

  defp act(:admit, :node, scope, machine) do
    Overlay.enroll_node(scope, %{
      machine_id: machine.id,
      name: "race",
      head_node_id: "race-#{machine.id}"
    })
  end

  # A render of the node, stopped when it has run the first statement that
  # begins with `statement`, until it is told to go on.
  defp render_stopped_after(statement, node) do
    parent = self()
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:sixnet, :repo, :query],
        fn _event, _measurements, %{query: query}, _config ->
          if Process.get(handler) == :armed and String.starts_with?(query, statement) do
            Process.put(handler, :spent)
            send(parent, {:stopped, self()})

            receive do
              :go_on -> :ok
            after
              10_000 -> raise "render was not released"
            end
          end
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    task =
      Task.async(fn ->
        Process.put(handler, :armed)

        Sandbox.unboxed_run(Repo, fn ->
          RenderWorker.perform(%Oban.Job{id: 0, args: %{"node_id" => node.id}})
        end)
      end)

    pid = task.pid
    assert_receive {:stopped, ^pid}, 5_000
    task
  end

  defp waits_for_advisory_lock? do
    Sandbox.unboxed_run(Repo, fn ->
      Repo.query!("""
      SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND NOT granted
        AND database = (SELECT oid FROM pg_database WHERE datname = current_database())
      """).rows
    end) != [[0]]
  end
end
