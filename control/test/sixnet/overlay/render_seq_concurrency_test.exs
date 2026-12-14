defmodule Sixnet.Overlay.Render.SeqConcurrencyTest do
  @moduledoc """
  `Store.put_world/4` allocates `overlay_changes.seq` on real connections, not
  sandboxed ones.

  The allocator reads `max(seq)` over the whole table and then writes one past
  it — a check-then-act across rows, which is exactly what the global
  `overlay:render` advisory lock exists to serialise. Two renders committing at
  the same moment would otherwise read the same high water mark and be handed
  the same number, and a head walking the cursor would take one of the two and
  lose the other's node forever.

  A sandboxed test cannot see that: every process shares one connection, so the
  writers serialise for free and a missing lock passes. This runs unsandboxed,
  the way `Sixnet.Overlay.NodeGrantConcurrencyTest` does, and deletes the
  organization and nodes it committed — which takes their revisions and changes
  with them. `seq` is installation-wide and never reset, so the assertions are
  relative to the lowest number this run was handed rather than to 1.

  Enrolling a node queues a render, and an unboxed insert commits it:
  `Sixnet.Unboxed` takes those back out.
  """

  use ExUnit.Case, async: false

  import Ecto.Query
  import Sixnet.AccountsFixtures
  import Sixnet.Unboxed

  alias Ecto.Adapters.SQL.Sandbox
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Change
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.Render.Store
  alias Sixnet.Repo

  @writers 5

  setup do
    discard_commits_on_exit()

    {scope, nodes} =
      Sandbox.unboxed_run(Repo, fn ->
        scope = workos_user_org_scope_fixture()

        nodes =
          Enum.map(1..@writers, fn writer ->
            {:ok, node} =
              Overlay.enroll_node(scope, %{
                name: "node-#{writer}-#{System.unique_integer([:positive])}",
                user_id: scope.id,
                head_node_id: "hn-#{System.unique_integer([:positive])}"
              })

            node
          end)

        {scope, nodes}
      end)

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        Enum.each(nodes, fn node -> Repo.delete!(Repo.get!(Node, node.id)) end)
        Repo.delete!(Repo.get!(Network, scope.network_id))
      end)
    end)

    %{scope: scope, nodes: nodes}
  end

  test "concurrent renders hand out distinct, gapless change seqs", %{nodes: nodes} do
    results =
      nodes
      |> Enum.map(fn node ->
        Task.async(fn ->
          Sandbox.unboxed_run(Repo, fn ->
            Store.put_world(Repo, node.id, 1, %{"n" => node.name})
          end)
        end)
      end)
      |> Task.await_many(30_000)

    failures = Enum.reject(results, &match?({:ok, {_world, _change}}, &1))

    assert failures == [],
           "#{length(failures)} of #{@writers} renders failed; " <>
             "first: #{inspect(List.first(failures))}"

    seqs = for {:ok, {_world, change}} <- results, do: change.seq
    lowest = Enum.min(seqs)

    assert Enum.sort(seqs) == Enum.to_list(lowest..(lowest + @writers - 1)),
           "#{@writers} concurrent renders produced #{inspect(Enum.sort(seqs))} — " <>
             "duplicated or skipped a seq"

    # Every node's first World is revision 1: the revision counter is per node,
    # and the shared lock does not run one node's numbering into another's.
    assert for({:ok, {world, _change}} <- results, do: world.revision) ==
             List.duplicate(1, @writers)

    # And what committed is what was handed out. A number returned by a
    # transaction that then rolled back would show up here as a missing row.
    node_ids = Enum.map(nodes, & &1.id)

    committed =
      Sandbox.unboxed_run(Repo, fn ->
        Repo.all(from(change in Change, where: change.node_id in ^node_ids, select: change.seq))
      end)

    assert Enum.sort(committed) == Enum.sort(seqs)
  end
end
