defmodule Sixnet.Overlay.HeadNodeIdConcurrencyTest do
  @moduledoc """
  Two nodes that each ask to move to the head node id the other has are each
  answered, and neither waits for the other.

  Real connections: in the sandbox every process shares one, and no call can
  wait for another.
  """

  use ExUnit.Case, async: false

  import Ecto.Query
  import Sixnet.AccountsFixtures
  import Sixnet.Unboxed

  alias Ecto.Adapters.SQL.Sandbox
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.Nodes
  alias Sixnet.Repo

  @rounds 5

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

  test "two nodes that ask for each other's head node id at once are each told it is on record",
       %{scope: scope, nodes: [a, b, _c]} do
    for _round <- 1..@rounds do
      assert [one, two] = once_written(scope, [{a, b.head}, {b, a.head}])
      assert_on_record(one)
      assert_on_record(two)
    end

    assert Enum.map([a, b], &head/1) == [a.head, b.head]
  end

  test "so are three that ask round in a ring", %{scope: scope, nodes: [a, b, c]} do
    for _round <- 1..@rounds,
        answer <- once_written(scope, [{a, b.head}, {b, c.head}, {c, a.head}]),
        do: assert_on_record(answer)

    assert Enum.map([a, b, c], &head/1) == [a.head, b.head, c.head]
  end

  # The last write moves the other node to another id: a call that reads just
  # before that is committed is told the id is on record.
  test "a node is answered while the node whose head node id it asks for is being written",
       %{scope: scope, nodes: [a, b, _c]} do
    moved_to = fresh()

    for write <- [
          fn -> Nodes.rename(scope, Repo.get!(Node, b.id), "renamed") end,
          fn -> Nodes.rebind_head(scope, Repo.get!(Node, b.id), moved_to) end
        ] do
      writer = held_open(write)
      asker = Task.async(fn -> move(scope, a, b.head) end)
      answer = Task.yield(asker, 5_000)
      let_commit(writer)

      # Asked for before the writer is let go, so it did not wait for it.
      Task.shutdown(asker)
      assert {:ok, refused} = answer
      assert_on_record(refused)
    end

    assert Enum.map([a, b], &head/1) == [a.head, moved_to]

    # Nobody has it now.
    assert {:ok, %Node{}} = move(scope, a, b.head)
    assert head(a) == b.head
  end

  # Neither finds the id on record when it looks. The second waits for the
  # first and for nothing else, and is told the same.
  test "two that ask at one moment for an id nobody has: one has it, and one is told it is on record",
       %{scope: scope, nodes: [a, b, _c]} do
    id = fresh()

    first = held_open(fn -> Nodes.rebind_head(scope, Repo.get!(Node, a.id), id) end)
    second = Task.async(fn -> move(scope, b, id) end)
    assert Task.yield(second, 500) == nil
    let_commit(first)
    second |> Task.await(5_000) |> assert_on_record()

    assert Enum.map([a, b], &head/1) == [id, b.head]

    for _round <- 1..@rounds do
      id = fresh()
      answers = at_once(scope, [{a, id}, {b, id}])

      assert [refused] = Enum.reject(answers, &match?({:ok, %Node{head_node_id: ^id}}, &1))
      assert_on_record(refused)
      assert Enum.count([a, b], &(head(&1) == id)) == 1
    end
  end

  # One of the two is a node's first registration, which has no row to move.
  test "the second has the id where the first is not committed, and is told so by the index where it is",
       %{scope: scope, nodes: [a, _b, _c]} do
    for {ending, kept?} <- [undo: false, commit: true] do
      id = fresh()

      first =
        held_open(fn ->
          Overlay.enroll_node(scope, %{user_id: scope.id, name: "n", head_node_id: id})
        end)

      second = Task.async(fn -> move(scope, a, id) end)
      assert Task.yield(second, 500) == nil
      send(first.pid, ending)
      Task.await(first, 10_000)
      answer = Task.await(second, 5_000)

      if kept? do
        assert_on_record(answer)
        unboxed(fn -> Repo.delete!(Repo.get_by!(Node, head_node_id: id)) end)
      else
        assert {:ok, %Node{head_node_id: ^id}} = answer
        assert head(a) == id
      end
    end
  end

  # Each has written its own node, in a transaction that is still open, when
  # they ask. Nothing of it is kept.
  defp once_written(scope, moves) do
    test = self()

    askers =
      for {node, id} <- moves do
        Task.async(fn ->
          unboxed(fn ->
            Repo.transaction(fn ->
              {:ok, written} = Nodes.rename(scope, Repo.get!(Node, node.id), fresh())
              send(test, {:written, self()})

              receive do
                :ask -> Repo.rollback(Nodes.rebind_head(scope, written, id))
              end
            end)
          end)
        end)
      end

    for %Task{pid: pid} <- askers, do: assert_receive({:written, ^pid}, 10_000)
    for %Task{pid: pid} <- askers, do: send(pid, :ask)
    for {:error, answer} <- Task.await_many(askers, 30_000), do: answer
  end

  defp at_once(scope, moves) do
    moves
    |> Enum.map(fn {node, id} -> Task.async(fn -> move(scope, node, id) end) end)
    |> Task.await_many(30_000)
  end

  defp move(scope, node, id),
    do: unboxed(fn -> Nodes.rebind_head(scope, Repo.get!(Node, node.id), id) end)

  defp assert_on_record(answer) do
    assert {:error, %Ecto.Changeset{errors: [head_node_id: {_message, opts}]}} = answer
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
              :undo -> Repo.rollback(:undone)
            end
          end)
        end)
      end)

    pid = writer.pid
    assert_receive {:wrote, ^pid, wrote}, 10_000
    assert {:ok, %Node{}} = wrote
    writer
  end

  defp let_commit(writer) do
    send(writer.pid, :commit)
    assert Task.await(writer, 10_000) == {:ok, :ok}
  end

  defp head(node), do: unboxed(fn -> Repo.get!(Node, node.id).head_node_id end)

  defp enrolled(scope) do
    attrs = %{user_id: scope.id, name: "n", head_node_id: fresh(), node_key: fresh_key()}
    {:ok, node} = Overlay.enroll_node(scope, attrs)
    %{id: node.id, head: node.head_node_id}
  end

  defp fresh, do: "hn-id-#{Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)}"

  defp fresh_key, do: "nodekey:" <> Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)
end
