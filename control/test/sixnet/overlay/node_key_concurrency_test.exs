defmodule Sixnet.Overlay.NodeKeyConcurrencyTest do
  @moduledoc """
  Two nodes that each ask to move to the key the other has are each answered,
  and neither waits for the other.

  Real connections: in the sandbox every process shares one, and no call can
  wait for another.
  """

  use ExUnit.Case, async: false

  import Ecto.Query
  import Sixnet.AccountsFixtures
  import Sixnet.Unboxed

  alias Ecto.Adapters.SQL.Sandbox
  alias Sixnet.Overlay
  alias Sixnet.Overlay.EnrollmentFlow
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeKey
  alias Sixnet.Overlay.Nodes
  alias Sixnet.Repo

  @rounds 10

  setup do
    discard_commits_on_exit()

    {scope, nodes} =
      unboxed(fn ->
        scope = workos_user_org_scope_fixture()
        {scope, for(_node <- 1..3, do: enrolled(scope))}
      end)

    on_exit(fn ->
      unboxed(fn ->
        Repo.delete_all(from(n in Node, where: n.id in ^Enum.map(nodes, & &1.id)))
        Repo.delete!(Repo.get!(Network, scope.network_id))
      end)
    end)

    %{scope: scope, nodes: nodes}
  end

  test "two nodes that ask for each other's key at once are each told it is on record",
       %{nodes: [a, b, _c]} do
    for _round <- 1..@rounds do
      assert [one, two] = at_once([{a, b.key}, {b, a.key}])
      assert_on_record(one)
      assert_on_record(two)
    end

    assert Enum.map([a, b], &open_key/1) == [a.key, b.key]
  end

  test "so are three that ask round in a ring", %{nodes: [a, b, c]} do
    for _round <- 1..@rounds do
      for answer <- at_once([{a, b.key}, {b, c.key}, {c, a.key}]), do: assert_on_record(answer)
    end

    assert Enum.map([a, b, c], &open_key/1) == [a.key, b.key, c.key]
  end

  # Whatever is being written about the other node: its keys are written again
  # with each of its events.
  test "a node is answered while the node whose key it asks for is being written",
       %{scope: scope, nodes: [a, b, _c]} do
    moved_to = fresh()

    for write <- [
          fn -> Nodes.rename(scope, Repo.get!(Node, b.id), "renamed") end,
          fn -> EnrollmentFlow.rotate(rotation(b, moved_to)) end
        ] do
      writer = held_open(write)
      asker = Task.async(fn -> rotate(a, b.key) end)
      answer = Task.yield(asker, 5_000)
      let_commit(writer)

      # Asked for before the writer is let go, so it did not wait for it.
      Task.shutdown(asker)
      assert {:ok, refused} = answer
      assert_on_record(refused)
    end

    assert Enum.map([a, b], &open_key/1) == [a.key, moved_to]
  end

  # Neither finds the key on record when it looks. The second waits for the
  # first and for nothing else, and is told the same.
  test "two that ask at one moment for a key nobody has had: one has it, and one is told it is on record",
       %{nodes: [a, b, _c]} do
    key = fresh()

    first = held_open(fn -> EnrollmentFlow.rotate(rotation(a, key)) end)
    second = Task.async(fn -> rotate(b, key) end)
    assert Task.yield(second, 500) == nil
    let_commit(first)
    second |> Task.await(5_000) |> assert_on_record()

    assert Enum.map([a, b], &open_key/1) == [key, b.key]

    a = %{a | key: key}

    {_a, _b} =
      Enum.reduce(1..@rounds, {a, b}, fn _round, {a, b} ->
        key = fresh()

        case at_once([{a, key}, {b, key}]) do
          [:ok, refused] ->
            assert_on_record(refused)
            {%{a | key: key}, b}

          [refused, :ok] ->
            assert_on_record(refused)
            {a, %{b | key: key}}
        end
      end)
  end

  defp at_once(rotations) do
    rotations
    |> Enum.map(fn {node, new_key} -> Task.async(fn -> rotate(node, new_key) end) end)
    |> Task.await_many(30_000)
  end

  defp rotate(node, new_key),
    do: unboxed(fn -> EnrollmentFlow.rotate(rotation(node, new_key)) end)

  defp rotation(node, new_key),
    do: %{head_node_id: node.head, old_key: node.key, new_key: new_key}

  defp assert_on_record(answer) do
    assert {:error, %Ecto.Changeset{errors: [node_key: {_message, opts}]}} = answer
    assert opts[:constraint] == :unique
  end

  # Writes on a connection of its own, and answers with the transaction open.
  defp held_open(write) do
    test = self()

    writer =
      Task.async(fn ->
        unboxed(fn ->
          Repo.transaction(fn ->
            wrote = write.()
            send(test, {:wrote, self(), wrote})

            receive do
              :commit -> :ok
            end
          end)
        end)
      end)

    pid = writer.pid
    assert_receive {:wrote, ^pid, wrote}, 10_000
    assert wrote == :ok or match?({:ok, _node}, wrote)
    writer
  end

  defp let_commit(writer) do
    send(writer.pid, :commit)
    assert Task.await(writer, 10_000) == {:ok, :ok}
  end

  defp open_key(node) do
    unboxed(fn ->
      Repo.one!(
        from(k in NodeKey,
          where: k.node_id == ^node.id and is_nil(k.active_until),
          select: k.node_key
        )
      )
    end)
  end

  defp enrolled(scope) do
    unique = System.unique_integer([:positive])
    attrs = %{user_id: scope.id, name: "n-#{unique}", head_node_id: "hn-key-#{unique}"}
    key = fresh()
    {:ok, node} = Overlay.enroll_node(scope, Map.put(attrs, :node_key, key))
    %{id: node.id, head: node.head_node_id, key: key}
  end

  defp fresh, do: "nodekey:" <> Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)
end
