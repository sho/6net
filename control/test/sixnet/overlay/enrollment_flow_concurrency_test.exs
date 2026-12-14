defmodule Sixnet.Overlay.EnrollmentFlowConcurrencyTest do
  @moduledoc """
  `EnrollmentFlow.register/1` decides on real connections, not sandboxed ones.

  The head calls back from inside its own write transaction and retries the
  ones it abandons, so two identical callbacks arriving at once is not a
  contrived race — it is the ordinary failure mode of the thing it is talking
  to. Both read the enrollment, both see `issued`, and both decide "this is the
  first registration": one enrollment, two nodes, and neither transaction saw
  what the other was doing. The enrollment's own advisory lock, taken before
  the read that decides, is what makes the second one a retry instead.

  A sandboxed test cannot see any of that — every process shares one connection,
  so the writers serialise for free and a missing lock passes. This runs
  unsandboxed, the way `Sixnet.Overlay.NodeGrantConcurrencyTest` does, and
  deletes the organization it committed, which takes the enrollment, the grant
  and the events with it.

  Binding the node queues a render, and an unboxed insert commits it:
  `Sixnet.Unboxed` takes those back out.
  """

  use ExUnit.Case, async: false

  import Sixnet.ActorHelpers

  import Ecto.Query
  import Sixnet.AccountsFixtures
  import Sixnet.Unboxed

  alias Ecto.Adapters.SQL.Sandbox
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay
  alias Sixnet.Overlay.EnrollmentEvent
  alias Sixnet.Overlay.EnrollmentFlow
  alias Sixnet.Overlay.Node
  alias Sixnet.Repo

  @callers 5

  setup do
    discard_commits_on_exit()

    unique = System.unique_integer([:positive])

    {scope, enrollment} =
      Sandbox.unboxed_run(Repo, fn ->
        scope = workos_user_org_scope_fixture()
        {:ok, _prefix} = Overlay.prefix(network_of(scope))

        {:ok, enrollment} =
          Overlay.mint_enrollment(scope, %{
            user_id: scope.id,
            nonce_hash: "sha256:concurrent-#{unique}"
          })

        {:ok, enrollment} =
          Overlay.issue_enrollment(
            scope,
            enrollment,
            "pk-concurrent-#{unique}",
            DateTime.add(DateTime.utc_now(), 600, :second)
          )

        {scope, enrollment}
      end)

    callback = %{
      preauth_key_id: enrollment.preauth_key_id,
      node_key: "nodekey:concurrent-#{unique}",
      machine_key: "mkey:concurrent-#{unique}",
      head_node_id: "hn-concurrent-#{unique}"
    }

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        # The organization takes the enrollment, its events and the grant; a
        # node belongs to no tenant (design §3) and has to be named.
        Repo.delete!(Repo.get!(Network, scope.network_id))
        Repo.delete_all(from(n in Node, where: n.head_node_id == ^callback.head_node_id))
      end)
    end)

    %{enrollment: enrollment, callback: callback}
  end

  test "identical callbacks racing each other bind one node between them", ctx do
    results =
      1..@callers
      |> Enum.map(fn _caller ->
        Task.async(fn ->
          Sandbox.unboxed_run(Repo, fn -> EnrollmentFlow.register(ctx.callback) end)
        end)
      end)
      |> Task.await_many(30_000)

    failures = Enum.reject(results, &match?({:ok, %{node_id: _}}, &1))

    assert failures == [],
           "#{length(failures)} of #{@callers} callbacks failed; " <>
             "first: #{inspect(List.first(failures))}"

    node_ids = for {:ok, %{node_id: node_id}} <- results, do: node_id

    assert Enum.uniq(node_ids) |> length() == 1,
           "#{@callers} identical callbacks bound #{length(Enum.uniq(node_ids))} nodes"

    # And the ledger agrees with what they were told: one binding, written once.
    registered =
      Sandbox.unboxed_run(Repo, fn ->
        Repo.all(
          from(e in EnrollmentEvent,
            where: e.enrollment_id == ^ctx.enrollment.id and e.kind == "registered"
          )
        )
      end)

    assert length(registered) == 1
  end
end
