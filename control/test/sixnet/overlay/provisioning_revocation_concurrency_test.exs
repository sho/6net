defmodule Sixnet.Overlay.ProvisioningRevocationConcurrencyTest do
  @moduledoc """
  Provisioning races revocation on real connections, not sandboxed ones.

  A2 makes `Sixnet.Overlay.Grants.ensure/4` an asynchronous grant writer, so
  a grant can now appear on a node while a revoke of that node is in flight —
  the interleaving `Sixnet.Overlay.Nodes.revoke/3`'s old "a grant cannot
  appear while this runs" comment no longer covers. The serialization point is
  the node's own subject lock (`node_events`): `ensure/4` holds it through its
  liveness recheck and revoke re-reads the grants under it, so whichever commits
  first, the other sees the world it left.

  What must hold, in **either** order:

    * revoke first → `ensure/4` rechecks status under `node_events`, finds the
      node revoked, and returns `:obsolete` — no grant, no slot spent;
    * grant first → revoke re-reads under `node_events`, finds the fresh grant
      in its seeded org set, and cascades it — no active grant strands on a
      revoked node.

  Neither order deadlocks: both take org A's ledgers before `node_events`, in
  the one canonical order. A sandboxed test cannot see any of this — one shared
  connection serialises the writers for free and a missing lock passes — so this
  runs unsandboxed, deletes what it committed, and `Sixnet.Unboxed` takes
  the queued renders/grants back out.
  """

  use ExUnit.Case, async: false

  import Sixnet.ActorHelpers

  import Ecto.Query
  import Sixnet.AccountsFixtures
  import Sixnet.OverlayFixtures
  import Sixnet.Unboxed

  alias Ecto.Adapters.SQL.Sandbox
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Overlay.EnrollmentFlow
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Grants.Slot
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Repo

  setup do
    stub_head!()
    discard_commits_on_exit()

    {scope, node} =
      unboxed(fn ->
        scope = workos_user_org_scope_fixture()
        {:ok, _prefix} = Overlay.prefix(network_of(scope))

        enrollment = issued(scope)
        {:ok, %{node_id: node_id}} = EnrollmentFlow.register(callback(enrollment))

        {scope, Repo.get!(Node, node_id)}
      end)

    on_exit(fn ->
      unboxed(fn ->
        Repo.delete!(Repo.get!(Network, scope.network_id))
        Repo.delete!(Repo.get!(Node, node.id))
      end)
    end)

    organization = unboxed(fn -> Repo.get!(Network, scope.network_id) end)

    %{scope: scope, organization: organization, node: node}
  end

  test "grant and revoke race: no active grant strands, no slot leaks, either order", ctx do
    %{scope: scope, organization: organization, node: node} = ctx

    [ensure_result, revoke_result] =
      [
        Task.async(fn -> unboxed(fn -> Grants.ensure(scope, node, organization) end) end),
        Task.async(fn ->
          unboxed(fn -> Overlay.revoke_node(scope, node, organization, "seized") end)
        end)
      ]
      |> Task.await_many(30_000)

    # Neither deadlocked. Revoke always succeeds (authorized by the enrollment
    # binding if it wins, by the fresh grant if it loses); the grant either wins
    # (`{:ok, grant}`) or finds the node revoked first (`{:error, :obsolete}`).
    assert {:ok, %Node{status: :revoked}} = revoke_result

    assert match?({:ok, %NodeGrant{}}, ensure_result) or ensure_result == {:error, :obsolete},
           "ensure raced to an unexpected result: #{inspect(ensure_result)}"

    grants =
      unboxed(fn ->
        Repo.all(from(g in NodeGrant, where: g.organization_id == ^organization.id))
      end)

    slots =
      unboxed(fn -> Repo.all(from(s in Slot, where: s.organization_id == ^organization.id)) end)

    # The invariant that holds under both interleavings: nothing active survives
    # on the revoked node, and a slot exists only where its grant does (grant +
    # slot are spent atomically under the org lock, so a lost `ensure/4` leaks
    # neither).
    assert Enum.all?(grants, &(&1.status == :inactive)),
           "a grant stranded active on a revoked node: #{inspect(grants)}"

    assert length(grants) == length(slots),
           "a slot leaked without its grant: grants=#{inspect(grants)} slots=#{inspect(slots)}"

    assert unboxed(fn -> Repo.get!(Node, node.id).status end) == :revoked
  end

  test "a strict grant waiting for a new org rechecks revocation before admission", ctx do
    org = unboxed(fn -> organization_fixture() end)
    on_exit(fn -> unboxed(fn -> Repo.delete!(Repo.get!(Network, org.id)) end) end)
    unboxed(fn -> Overlay.prefix(org) end)
    parent = self()

    holder =
      Task.async(fn ->
        unboxed(fn ->
          Sixnet.AfterCommit.transact(fn ->
            :ok = Grants.lock_organizations([org.id])
            send(parent, {:org_locked, self()})

            receive do
              :release -> {:ok, :released}
            after
              5_000 -> flunk("org lock was not released")
            end
          end)
        end)
      end)

    assert_receive {:org_locked, holder_pid}, 5_000

    grant =
      Task.async(fn ->
        unboxed(fn ->
          send(parent, :grant_started)
          result = Grants.grant(ctx.scope, ctx.node, org)
          send(parent, :grant_finished)
          result
        end)
      end)

    assert_receive :grant_started, 5_000
    refute_receive :grant_finished, 100

    assert {:ok, %Node{status: :revoked}} =
             unboxed(fn -> Sixnet.Overlay.Nodes.revoke(ctx.scope, ctx.node, "removed") end)

    send(holder_pid, :release)
    assert {:ok, :released} = Task.await(holder, 5_000)
    assert {:error, :node_not_active} = Task.await(grant, 5_000)

    refute unboxed(fn ->
             Repo.exists?(
               from(g in NodeGrant, where: g.node_id == ^ctx.node.id and g.status == :active)
             )
           end)
  end

  test "revoke retries after an uncommitted grant expands its org set", ctx do
    org = unboxed(fn -> organization_fixture() end)
    on_exit(fn -> unboxed(fn -> Repo.delete!(Repo.get!(Network, org.id)) end) end)
    parent = self()

    grant =
      Task.async(fn ->
        unboxed(fn ->
          Sixnet.AfterCommit.transact(fn ->
            assert {:ok, granted} = Grants.ensure(ctx.scope, ctx.node, org)
            send(parent, {:grant_written, self()})

            receive do
              :commit -> {:ok, granted}
            after
              5_000 -> flunk("grant was not released")
            end
          end)
        end)
      end)

    assert_receive {:grant_written, writer}, 5_000

    revoke =
      Task.async(fn ->
        unboxed(fn ->
          send(parent, :revoke_started)
          result = Sixnet.Overlay.Nodes.revoke(ctx.scope, ctx.node, "removed")
          send(parent, :revoke_finished)
          result
        end)
      end)

    assert_receive :revoke_started, 5_000
    refute_receive :revoke_finished, 100
    send(writer, :commit)
    assert {:ok, _} = Task.await(grant, 5_000)
    assert {:ok, %Node{status: :revoked}} = Task.await(revoke, 5_000)

    refute unboxed(fn ->
             Repo.exists?(
               from(g in NodeGrant, where: g.node_id == ^ctx.node.id and g.status == :active)
             )
           end)
  end

  @tag skip: "needs the node and head endpoints, which are not copied yet"
  test "self-revoke answers 503 on org growth without partial revocation, then retries", ctx do
    org = unboxed(fn -> organization_fixture() end)
    on_exit(fn -> unboxed(fn -> Repo.delete!(Repo.get!(Network, org.id)) end) end)
    {credential, hash} = Sixnet.Overlay.Credentials.mint()
    unboxed(fn -> assert {:ok, _} = Overlay.issue_node_credential(ctx.scope, ctx.node, hash) end)
    parent = self()

    grant =
      Task.async(fn ->
        unboxed(fn ->
          Sixnet.AfterCommit.transact(fn ->
            assert {:ok, granted} = Grants.ensure(ctx.scope, ctx.node, org)
            send(parent, {:self_grant_written, self()})

            receive do
              :commit -> {:ok, granted}
            after
              5_000 -> flunk("grant was not released")
            end
          end)
        end)
      end)

    assert_receive {:self_grant_written, writer}, 5_000

    request = fn ->
      conn = Phoenix.ConnTest.build_conn(:post, "/overlay/self/revoke")
      conn = %{conn | body_params: %{"node_id" => ctx.node.id, "credential" => credential}}
      SixnetWeb.NodeRevokeController.revoke(conn, %{})
    end

    revoke =
      Task.async(fn ->
        unboxed(fn ->
          send(parent, :self_revoke_started)
          response = request.()
          send(parent, :self_revoke_finished)
          response
        end)
      end)

    assert_receive :self_revoke_started
    refute_receive :self_revoke_finished, 100
    send(writer, :commit)
    assert {:ok, _} = Task.await(grant, 5_000)
    response = Task.await(revoke, 5_000)
    assert response.status == 503
    assert Jason.decode!(response.resp_body) == %{"error" => "revocation_unavailable"}

    unboxed(fn ->
      assert Repo.reload!(ctx.node).status == :active

      assert Repo.exists?(
               from(g in NodeGrant,
                 where:
                   g.node_id == ^ctx.node.id and g.organization_id == ^org.id and
                     g.status == :active
               )
             )

      assert request.().status == 200
      assert Repo.reload!(ctx.node).status == :revoked
    end)
  end

  test "revoke and a grant in another org leave no active grant and do not deadlock", ctx do
    %{scope: scope, node: node} = ctx

    # A grant in B may expand the revoke's seed. The revoke must release its
    # locks and retry, never acquire B underneath the node lock.
    {other, org_b} =
      unboxed(fn ->
        org_b = organization_fixture()
        _membership = organization_membership_fixture(org_b, person_of(scope), %{role: :admin})
        {:ok, _prefix} = Overlay.prefix(org_b)

        {in_network(scope, org_b), Repo.get!(Network, org_b.id)}
      end)

    on_exit(fn -> unboxed(fn -> Repo.delete!(Repo.get!(Network, org_b.id)) end) end)

    [revoke_result, grant_b_result] =
      [
        Task.async(fn ->
          unboxed(fn -> Overlay.revoke_node(scope, node, network_of(scope), "seized") end)
        end),
        Task.async(fn -> unboxed(fn -> Overlay.grant_address(other, node, org_b) end) end)
      ]
      |> Task.await_many(30_000)

    # Both complete: the B grant is refused or lands and is then cascaded.
    assert {:ok, %Node{status: :revoked}} = revoke_result

    assert match?({:ok, %NodeGrant{}}, grant_b_result) or
             grant_b_result == {:error, :node_not_active},
           "grant into B raced to an unexpected result: #{inspect(grant_b_result)}"

    assert unboxed(fn -> Repo.get!(Node, node.id).status end) == :revoked

    grants =
      unboxed(fn ->
        Repo.all(from(g in NodeGrant, where: g.node_id == ^node.id))
      end)

    assert Enum.all?(grants, &(&1.status == :inactive)),
           "a grant stranded active after revocation: #{inspect(grants)}"
  end

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)

  defp issued(scope) do
    {:ok, enrollment} =
      Overlay.mint_enrollment(scope, %{
        user_id: scope.id,
        nonce_hash: "sha256:#{unique()}"
      })

    {:ok, enrollment} =
      Overlay.issue_enrollment(
        scope,
        enrollment,
        "pk-#{unique()}",
        DateTime.add(DateTime.utc_now(), 600, :second)
      )

    enrollment
  end

  defp callback(%Enrollment{} = enrollment) do
    %{
      preauth_key_id: enrollment.preauth_key_id,
      node_key: "nodekey:#{unique()}",
      machine_key: "mkey:#{unique()}",
      head_node_id: "hn-#{unique()}"
    }
  end

  defp unique, do: System.unique_integer([:positive])
end
