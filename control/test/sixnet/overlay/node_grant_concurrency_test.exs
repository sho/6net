defmodule Sixnet.Overlay.NodeGrantConcurrencyTest do
  @moduledoc """
  `Grants.grant/3` allocates on real connections, not sandboxed ones.

  The allocator reads `max(host_index)` over the organization's
  `node_grant_slots` and then writes one past it — a check-then-act across
  rows, which is exactly what the grant ledger's own org advisory lock exists
  to serialise. Two nodes granted at the same moment would otherwise read the
  same high water mark and be handed the same address, and an address that
  names two nodes is the one thing the overlay's audit story cannot survive.

  A sandboxed test cannot see that: every process shares one connection, so the
  writers serialise for free and a missing lock passes. This runs unsandboxed,
  the way `Sixnet.Overlay.PrefixConcurrencyTest` does, and deletes the
  organization it committed — which takes its grants, its events and its slots
  with it.

  The organization is addressed in `setup`, so every writer below finds the
  prefix already there: what is under test is the per-org host index, not the
  installation-wide prefix walk its own test covers.

  Enrolling a node and granting it an address each queue a render, and an
  unboxed insert commits it: `Sixnet.Unboxed` takes those back out.
  """

  use ExUnit.Case, async: false

  import Sixnet.ActorHelpers

  import Ecto.Query
  import Sixnet.AccountsFixtures
  import Sixnet.Unboxed

  alias Ecto.Adapters.SQL.Sandbox
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Grants.Slot
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Repo

  @writers 5

  setup do
    discard_commits_on_exit()

    {scope, nodes} =
      Sandbox.unboxed_run(Repo, fn ->
        scope = workos_user_org_scope_fixture()
        {:ok, _prefix} = Overlay.prefix(network_of(scope))

        nodes =
          Enum.map(1..@writers, fn writer ->
            {:ok, node} =
              Overlay.enroll_node(scope, %{
                name: "node-#{writer}",
                user_id: scope.id,
                head_node_id: head_node_id()
              })

            node
          end)

        {scope, nodes}
      end)

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        Repo.delete!(Repo.get!(Network, scope.network_id))
        Enum.each(nodes, fn node -> Repo.delete!(Repo.get!(Node, node.id)) end)
      end)
    end)

    # The struct the writers are handed carries the prefix the setup allocated.
    organization =
      Sandbox.unboxed_run(Repo, fn -> Repo.get!(Network, scope.network_id) end)

    %{scope: scope, organization: organization, nodes: nodes}
  end

  test "concurrent grants hand out distinct, gapless host indices", context do
    %{scope: scope, organization: organization, nodes: nodes} = context

    results =
      nodes
      |> Enum.map(fn node ->
        Task.async(fn ->
          Sandbox.unboxed_run(Repo, fn -> Overlay.grant_address(scope, node, organization) end)
        end)
      end)
      |> Task.await_many(30_000)

    failures = Enum.reject(results, &match?({:ok, %{host_index: _}}, &1))

    assert failures == [],
           "#{length(failures)} of #{@writers} grants failed; " <>
             "first: #{inspect(List.first(failures))}"

    indices = for {:ok, grant} <- results, do: grant.host_index

    assert Enum.sort(indices) == Enum.to_list(1..@writers),
           "#{@writers} concurrent grants produced #{inspect(Enum.sort(indices))} — " <>
             "duplicated or skipped a slot"

    # The rows agree with what the callers were told: the projection wrote each
    # index, and the slot table remembers every one of them.
    stored =
      Sandbox.unboxed_run(Repo, fn ->
        Repo.all(
          from grant in NodeGrant,
            where: grant.organization_id == ^organization.id,
            select: grant.host_index
        )
      end)

    assert Enum.sort(stored) == Enum.to_list(1..@writers)

    slots =
      Sandbox.unboxed_run(Repo, fn ->
        Repo.all(
          from slot in Slot,
            where: slot.organization_id == ^organization.id,
            select: slot.host_index
        )
      end)

    assert Enum.sort(slots) == Enum.to_list(1..@writers)
  end

  # `nodes.head_node_id` is UNIQUE installation-wide. A literal shared by two
  # async test files is two sandboxed transactions queueing on one index entry
  # — a deadlock nobody can read off the failure — so every id here is minted.
  defp head_node_id, do: "hn-#{System.unique_integer([:positive])}"
end
