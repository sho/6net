defmodule Sixnet.Overlay.DerpRevocationsConcurrencyTest do
  @moduledoc """
  P8: two concurrent key closures commit in `seq` order, so a reader walking
  the feed never passes a row still in flight.

  A sandboxed test cannot see this: every process shares one connection, so
  the writers serialise for free and a missing lock passes. This runs
  unsandboxed, as `Sixnet.Overlay.GrantsEnsureConcurrencyTest` does, and
  deletes what it committed.
  """

  use ExUnit.Case, async: false

  import Ecto.Query
  import Sixnet.AccountsFixtures
  import Sixnet.Unboxed

  alias Ecto.Adapters.SQL.Sandbox
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay
  alias Sixnet.Overlay.DerpRevocation
  alias Sixnet.Overlay.DerpRevocations
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.Nodes
  alias Sixnet.Repo

  setup do
    discard_commits_on_exit()

    {scope, nodes} =
      Sandbox.unboxed_run(Repo, fn ->
        scope = workos_user_org_scope_fixture()
        {scope, [enrolled(scope), enrolled(scope)]}
      end)

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        node_ids = Enum.map(nodes, fn {node, _key} -> node.id end)
        Repo.delete_all(from(n in Node, where: n.id in ^node_ids))
        Repo.delete!(Repo.get!(Network, scope.network_id))
      end)
    end)

    %{scope: scope, nodes: nodes}
  end

  defp node_key, do: "nodekey:" <> Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)

  defp enrolled(scope) do
    key = node_key()

    {:ok, node} =
      Overlay.enroll_node(scope, %{
        name: "n-#{System.unique_integer([:positive])}",
        user_id: scope.id,
        head_node_id: "hn-#{System.unique_integer([:positive])}",
        node_key: key
      })

    {node, key}
  end

  test "the second closure waits for the first to commit, and the reader sees them in order",
       %{scope: scope, nodes: [{node_a, key_a}, {node_b, key_b}]} do
    parent = self()
    cursor = Sandbox.unboxed_run(Repo, fn -> tail() end)

    first =
      Task.async(fn ->
        Sandbox.unboxed_run(Repo, fn ->
          Repo.transact(fn ->
            {:ok, _node} = Nodes.rotate_key(scope, node_a, key_a, node_key())
            send(parent, :first_holds_the_lock)

            receive do
              :commit -> {:ok, :committed}
            end
          end)
        end)
      end)

    assert_receive :first_holds_the_lock

    second =
      Task.async(fn ->
        Sandbox.unboxed_run(Repo, fn ->
          Repo.transact(fn ->
            {:ok, _node} = Nodes.rotate_key(scope, node_b, key_b, node_key())
            {:ok, :committed}
          end)
        end)
      end)

    # While the first holds `overlay:derp_revocations`, the second cannot take
    # a seq, and a reader sees neither row.
    assert Task.yield(second, 500) == nil

    assert {:step, ^cursor} =
             Sandbox.unboxed_run(Repo, fn -> DerpRevocations.next(cursor, DateTime.utc_now()) end)

    send(first.pid, :commit)
    assert {:ok, :committed} = Task.await(first)
    assert {:ok, :committed} = Task.await(second)

    {:ok, served, _after} =
      Sandbox.unboxed_run(Repo, fn -> DerpRevocations.page(cursor, DateTime.utc_now()) end)

    assert Enum.map(served, & &1.node_key) == [key_a, key_b]
  end

  defp tail, do: Repo.one(from(r in DerpRevocation, select: coalesce(max(r.seq), 0)))
end
