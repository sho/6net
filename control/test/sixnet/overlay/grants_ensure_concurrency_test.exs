defmodule Sixnet.Overlay.GrantsEnsureConcurrencyTest do
  @moduledoc """
  `Grants.ensure/3` is idempotent under a real race, not just a sandboxed one.

  Two provisioners on the same ungranted node — the shape a duplicate
  `GrantWorker` produces — must yield exactly ONE grant: one appends, the other
  reads that grant under the (re-entrant) org lock and returns it as a no-op.
  The loser must NOT hit the `unique_constraint([:node_id, :organization_id])`
  (the failure mode `grant/3` has and `ensure/3` exists to avoid), must NOT
  leak a second slot.

  A sandboxed test cannot see this: every process shares one connection, so the
  writers serialise for free and a missing lock passes. This runs unsandboxed,
  the way `Sixnet.Overlay.NodeGrantConcurrencyTest` does, and deletes the
  organization and node it committed.

  The organization is addressed in `setup`, so every writer below finds the
  prefix already there. Enrolling and granting each queue a render, and an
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
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Grants.Slot
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Repo

  @writers 2

  setup do
    discard_commits_on_exit()

    {scope, node} =
      Sandbox.unboxed_run(Repo, fn ->
        scope = workos_user_org_scope_fixture()
        {:ok, _prefix} = Overlay.prefix(network_of(scope))

        {:ok, node} =
          Overlay.enroll_node(scope, %{
            name: "node-#{System.unique_integer([:positive])}",
            user_id: scope.id,
            head_node_id: "hn-#{System.unique_integer([:positive])}"
          })

        {scope, node}
      end)

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        Repo.delete!(Repo.get!(Network, scope.network_id))
        Repo.delete!(Repo.get!(Node, node.id))
      end)
    end)

    organization =
      Sandbox.unboxed_run(Repo, fn -> Repo.get!(Network, scope.network_id) end)

    %{scope: scope, organization: organization, node: node}
  end

  test "concurrent duplicate provisioning yields exactly one grant, the rest no-ops", context do
    %{scope: scope, organization: organization, node: node} = context

    results =
      1..@writers
      |> Enum.map(fn _writer ->
        Task.async(fn ->
          Sandbox.unboxed_run(Repo, fn -> Grants.ensure(scope, node, organization) end)
        end)
      end)
      |> Task.await_many(30_000)

    # Every writer succeeds — none hits the unique index.
    failures = Enum.reject(results, &match?({:ok, %NodeGrant{}}, &1))

    assert failures == [],
           "#{length(failures)} of #{@writers} ensures did not return {:ok, grant}; " <>
             "first: #{inspect(List.first(failures))}"

    # And they all name the SAME grant: one row, one slot, one address.
    grant_ids = for {:ok, grant} <- results, do: grant.id
    assert Enum.uniq(grant_ids) |> length() == 1

    grants =
      Sandbox.unboxed_run(Repo, fn ->
        Repo.all(from(grant in NodeGrant, where: grant.organization_id == ^organization.id))
      end)

    assert length(grants) == 1
    assert hd(grants).node_id == node.id
    assert hd(grants).status == :active

    slots =
      Sandbox.unboxed_run(Repo, fn ->
        Repo.all(from(slot in Slot, where: slot.organization_id == ^organization.id))
      end)

    assert length(slots) == 1, "a duplicate provisioning leaked a slot: #{inspect(slots)}"
  end
end
