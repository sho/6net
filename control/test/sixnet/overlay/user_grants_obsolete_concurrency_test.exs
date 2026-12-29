defmodule Sixnet.Overlay.UserGrantsObsoleteConcurrencyTest do
  @moduledoc """
  A person's reconcile and a node of theirs that is revoked while it runs.

  `Sixnet.Overlay.UserGrants.reconcile/1` ensures a place for each of the
  person's nodes in each organization they belong to, in one transaction, and
  means to go on past a node that turns out to be revoked: the writer answers
  `{:error, :obsolete}` for it, "nothing to ensure, and not a failure".

  Two things are asked here, on real connections, because a sandboxed test
  has one connection and so no lock ever waits:

    * whether a revoke can land in that gap at all. It cannot: a revoke takes
      the grant ledgers' locks of every organization the node is in before
      the node's own, and the reconcile holds those from before it reads the
      person's nodes. So the revoke waits for the reconcile.
    * what the reconcile does when the node is revoked there all the same,
      by a writer that takes no organization lock. None does today, and the
      test stands in for one by writing the node's row under the node's lock.
      The reconcile goes on: the person's other node gets its place.

  It runs unsandboxed and deletes what it committed.
  """

  use ExUnit.Case, async: false

  import Ecto.Query
  import Sixnet.AccountsFixtures
  import Sixnet.ActorHelpers
  import Sixnet.OverlayFixtures, only: [gateway_fixture: 1, stub_head!: 0]
  import Sixnet.Unboxed

  alias Ecto.Adapters.SQL.Sandbox
  alias Sixnet.AfterCommit
  alias Sixnet.Ledger
  alias Sixnet.Overlay
  alias Sixnet.Overlay.CAKey
  alias Sixnet.Overlay.EnrollmentFlow
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeEvent
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.Nodes
  alias Sixnet.Overlay.UserGrants
  alias Sixnet.Repo
  alias Sixnet.Subjects.Subject

  # A person with two devices, joined through their own organization, and a
  # second organization they have just become a member of: neither device has
  # its place there yet, and the next reconcile is to give each one.
  setup do
    discard_commits_on_exit()
    Req.Test.set_req_test_to_shared()
    stub_head!()

    {scope, other, nodes, gateway} =
      unboxed(fn ->
        scope = workos_user_org_scope_fixture()
        {:ok, _prefix} = Overlay.prefix(network_of(scope))
        other = organization_fixture()
        {:ok, _prefix} = Overlay.prefix(other)
        gateway = gateway_fixture(in_network(scope, other))

        nodes =
          for _ <- 1..2 do
            {:ok, %{node_id: id}} = EnrollmentFlow.register(callback(issued(scope)))
            Repo.get!(Node, id)
          end

        {:ok, _added} = Overlay.add_membership(person_of(scope), other)
        {scope, other, nodes, gateway}
      end)

    on_exit(fn ->
      unboxed(fn ->
        network_ids = [scope.network_id, other.id]

        machine_id =
          Repo.one(from(n in Node, where: n.id == ^gateway.node.id, select: n.machine_id))

        Repo.delete_all(from(n in Node, where: n.id in ^Enum.map(nodes, & &1.id)))
        Repo.delete_all(from(n in Node, where: n.id == ^gateway.node.id))
        Repo.delete_all(from(s in Subject, where: s.id == ^machine_id))
        Repo.delete_all(CAKey)
        Repo.delete_all(from(s in Subject, where: s.organization_id in ^network_ids))
        Repo.delete_all(from(o in Network, where: o.id in ^network_ids))
      end)
    end)

    [first, second] = nodes
    %{scope: scope, other: other, first: first, second: second}
  end

  # The revoke read the node's organizations before the reconcile placed it
  # in another, and says so in the log as it starts again.
  @tag capture_log: true
  test "a revoke of the person's node waits for a reconcile that is under way", ctx do
    holder = hold_node(ctx.first)
    reconcile = start(fn -> UserGrants.reconcile(ctx.scope.id) end)

    # The reconcile has read the person's nodes and is inside the writer,
    # waiting for the node's lock.
    waits_for!(reconcile, holder)

    revoke = start(fn -> Nodes.revoke(ctx.scope, ctx.first, "removed") end)

    # The revoke does not get as far as the node: it waits for the reconcile.
    waits_for!(revoke, reconcile)
    assert Task.yield(revoke.task, 300) == nil

    send(holder.task.pid, :release)
    assert {:ok, :released} = Task.await(holder.task, 10_000)

    # So the reconcile found the node as it had read it, and placed both.
    assert {:ok, %{ensured: ensured, ended: []}} = Task.await(reconcile.task, 20_000)
    assert Enum.sort(Enum.map(ensured, & &1.node_id)) == Enum.sort([ctx.first.id, ctx.second.id])

    # And the revoke, which came after it, ended the place the reconcile made.
    assert {:ok, %Node{status: :revoked}} = Task.await(revoke.task, 20_000)
    assert places(ctx) == %{ctx.first.id => :inactive, ctx.second.id => :active}
  end

  test "a node revoked while the reconcile waits for it does not cost the person's other node its place",
       ctx do
    holder = hold_node(ctx.first)
    reconcile = start(fn -> UserGrants.reconcile(ctx.scope.id) end)
    waits_for!(reconcile, holder)

    # Revoked under the node's lock and no organization's: no writer does
    # that today, and this row is what one that did would leave.
    send(holder.task.pid, :revoke)
    assert {:ok, :revoked} = Task.await(holder.task, 10_000)

    assert {:ok, %{ensured: [placed], ended: []}} = Task.await(reconcile.task, 20_000)
    assert placed.node_id == ctx.second.id
    assert places(ctx) == %{ctx.second.id => :active}
  end

  # The person's nodes' places in the organization they joined.
  defp places(ctx) do
    unboxed(fn ->
      Repo.all(
        from(g in NodeGrant,
          where: g.organization_id == ^ctx.other.id,
          where: g.node_id in ^[ctx.first.id, ctx.second.id],
          select: {g.node_id, g.status}
        )
      )
    end)
    |> Map.new()
  end

  # Holds the node's own lock in a transaction until it is told what to do:
  # `:release` lets go of it, `:revoke` marks the node revoked first.
  defp hold_node(%Node{id: node_id}) do
    start(fn ->
      AfterCommit.transact(fn ->
        :ok = Ledger.lock_now(NodeEvent.ledger_spec(), node_id, Repo)

        receive do
          :release ->
            {:ok, :released}

          :revoke ->
            {1, _rows} =
              Repo.update_all(from(n in Node, where: n.id == ^node_id), set: [status: :revoked])

            {:ok, :revoked}
        after
          15_000 -> {:error, :never_told}
        end
      end)
    end)
  end

  # Runs `fun` on a connection of its own, and says which backend that is.
  defp start(fun) do
    test = self()

    task =
      Task.async(fn ->
        unboxed(fn ->
          %{rows: [[backend]]} = Repo.query!("SELECT pg_backend_pid()")
          send(test, {:backend, self(), backend})
          fun.()
        end)
      end)

    pid = task.pid
    assert_receive {:backend, ^pid, backend}, 10_000
    %{task: task, backend: backend}
  end

  # The database says the first is waiting for a lock the second holds.
  defp waits_for!(waiting, holding, tries \\ 200) do
    blocked? =
      unboxed(fn ->
        Repo.query!("SELECT $2::int = ANY (pg_blocking_pids($1::int))", [
          waiting.backend,
          holding.backend
        ]).rows == [[true]]
      end)

    cond do
      blocked? ->
        :ok

      tries == 0 ->
        flunk("backend #{waiting.backend} never waited for backend #{holding.backend}")

      true ->
        Process.sleep(50)
        waits_for!(waiting, holding, tries - 1)
    end
  end

  defp issued(scope) do
    {:ok, enrollment} =
      Overlay.mint_enrollment(scope, %{user_id: scope.id, nonce_hash: "sha256:#{unique()}"})

    {:ok, enrollment} =
      Overlay.issue_enrollment(
        scope,
        enrollment,
        "pk-#{unique()}",
        DateTime.add(DateTime.utc_now(), 600, :second)
      )

    enrollment
  end

  defp callback(enrollment) do
    %{
      preauth_key_id: enrollment.preauth_key_id,
      node_key: "nodekey:#{unique()}",
      machine_key: "mkey:#{unique()}",
      head_node_id: "hn-#{unique()}"
    }
  end

  defp unique, do: System.unique_integer([:positive])

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)
end
