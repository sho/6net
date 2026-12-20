defmodule Sixnet.Overlay.MembershipAdmissionConcurrencyTest do
  use ExUnit.Case, async: false

  import Sixnet.ActorHelpers

  import Ecto.Query
  import Sixnet.AccountsFixtures
  import Sixnet.Unboxed

  alias Ecto.Adapters.SQL.Sandbox
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.Nodes
  alias Sixnet.AfterCommit
  alias Sixnet.Repo

  setup do
    discard_commits_on_exit()

    {scope, other, node} =
      Sandbox.unboxed_run(Repo, fn ->
        scope = workos_user_org_scope_fixture()
        other = organization_fixture()
        {:ok, node} = enroll(scope)
        {scope, other, node}
      end)

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        Repo.delete_all(from(n in Node, where: n.user_id == ^scope.id))
        ids = [scope.network_id, other.id]
        Repo.delete_all(from(m in Sixnet.Subjects.Subject, where: m.organization_id in ^ids))
        Repo.delete_all(from(o in Network, where: o.id in ^ids))
      end)
    end)

    %{scope: scope, other: other, node: node}
  end

  for operation <- [:join, :enroll], first <- [:remove, :admit] do
    @tag operation: operation, first: first
    test "#{first} commits first when membership removal races #{operation}", ctx do
      parent = self()

      first =
        Task.async(fn ->
          Sandbox.unboxed_run(Repo, fn ->
            AfterCommit.transact(fn ->
              result = act(ctx.first, ctx)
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

      second =
        Task.async(fn ->
          Sandbox.unboxed_run(Repo, fn ->
            send(parent, :second_started)
            result = act(if(ctx.first == :remove, do: :admit, else: :remove), ctx)
            send(parent, :second_finished)
            result
          end)
        end)

      assert_receive :second_started, 5_000
      refute_receive :second_finished, 100
      send(writer, :commit)
      assert {:ok, _} = Task.await(first, 5_000)
      result = Task.await(second, 5_000)

      if ctx.first == :remove and ctx.operation == :enroll do
        assert {:error, :subject_not_in_organization} = result
      else
        assert {:ok, _} = result
      end

      assert_receive :second_finished

      Sandbox.unboxed_run(Repo, fn ->
        expected = if ctx.first == :admit and ctx.operation == :join, do: :active, else: :revoked
        assert Repo.get!(Node, ctx.node.id).status == expected

        if expected == :revoked do
          refute Repo.exists?(
                   from(n in Node,
                     where: n.user_id == ^ctx.scope.id and n.status != :revoked
                   )
                 )
        end
      end)
    end
  end

  test "two personal nodes are revoked without deadlock while a new-org grant races", ctx do
    {second, grant_scope} =
      Sandbox.unboxed_run(Repo, fn ->
        {:ok, second} = enroll(ctx.scope)
        organization_membership_fixture(ctx.other, person_of(ctx.scope), %{role: :owner})
        grant_scope = in_network(ctx.scope, ctx.other)
        {:ok, _} = Sixnet.Overlay.prefix(ctx.other)
        # This is an administrative grant, not another eligible membership.
        {:ok, _} = Sixnet.Overlay.end_membership(person_of(ctx.scope), ctx.other)
        {second, grant_scope}
      end)

    removing = Task.async(fn -> Sandbox.unboxed_run(Repo, fn -> act(:remove, ctx) end) end)

    granting =
      Task.async(fn ->
        Sandbox.unboxed_run(Repo, fn ->
          Sixnet.Overlay.Grants.grant(grant_scope, second, ctx.other)
        end)
      end)

    removal = Task.await(removing, 5_000)
    grant = Task.await(granting, 5_000)
    assert match?({:ok, _}, grant) or grant == {:error, :node_not_active}

    Sandbox.unboxed_run(Repo, fn ->
      case removal do
        {:ok, _} -> :ok
        {:error, {:revocation_orgs_changed, _}} -> assert {:ok, _} = act(:remove, ctx)
      end

      for node <- [ctx.node, second] do
        assert Repo.reload!(node).status == :revoked

        refute Repo.exists?(
                 from(g in NodeGrant, where: g.node_id == ^node.id and g.status == :active)
               )
      end
    end)
  end

  # The registration's deferred grant and the removal it may lose to, with the
  # first one's transaction held open until the second is waiting.
  for {first, second} <- [remove: :grant, grant: :remove] do
    test "no grant outlives the membership when #{first} commits first", ctx do
      {first, second} = {unquote(first), unquote(second)}
      test = self()

      Sandbox.unboxed_run(Repo, fn ->
        organization_membership_fixture(ctx.other, person_of(ctx.scope), %{role: :owner})
        {:ok, _prefix} = Sixnet.Overlay.prefix(ctx.other)
      end)

      holding =
        Task.async(fn ->
          Sandbox.unboxed_run(Repo, fn ->
            AfterCommit.transact(fn ->
              done = late(first, ctx)
              send(test, :written)
              receive do: (:commit -> {:ok, done})
            end)
          end)
        end)

      assert_receive :written, 5_000
      waiting = Task.async(fn -> Sandbox.unboxed_run(Repo, fn -> late(second, ctx) end) end)
      refute Task.yield(waiting, 200), "#{second} did not wait for #{first}"

      send(holding.pid, :commit)
      assert {:ok, _done} = Task.await(holding, 5_000)
      Task.await(waiting, 5_000)

      Sandbox.unboxed_run(Repo, fn ->
        assert Repo.get!(Node, ctx.node.id).status == :active
        assert is_nil(Sixnet.Subjects.live_membership(ctx.other.id, ctx.scope.id))

        refute Repo.exists?(
                 from(g in NodeGrant,
                   where:
                     g.node_id == ^ctx.node.id and g.organization_id == ^ctx.other.id and
                       g.status == :active
                 )
               )
      end)
    end
  end

  defp late(:remove, ctx) do
    {:ok, _ended} = Sixnet.Overlay.end_membership(person_of(ctx.scope), ctx.other)
  end

  defp late(:grant, ctx) do
    args = %{"node_id" => ctx.node.id, "organization_id" => ctx.other.id}
    :ok = Sixnet.Overlay.GrantWorker.perform(%Oban.Job{args: args})
  end

  # A reconciliation queued by a membership can be running when the person's
  # first device registers, and the registration's own is then folded into it.
  # It must not decide there is no device before the registration has finished.
  test "a reconciliation waits for the admission it runs beside", ctx do
    test = self()

    admitting =
      Task.async(fn ->
        Sandbox.unboxed_run(Repo, fn ->
          AfterCommit.transact(fn ->
            :ok = Sixnet.Overlay.lock_user_admission(ctx.scope.id)
            send(test, :admitting)
            receive do: (:commit -> {:ok, :admitted})
          end)
        end)
      end)

    assert_receive :admitting, 5_000
    queries = "reconcile-#{System.unique_integer([:positive])}"

    reconciling =
      Task.async(fn ->
        me = self()

        :telemetry.attach(
          queries,
          [:sixnet, :repo, :query],
          fn _event, _measurements, %{source: source}, _config ->
            if self() == me, do: send(test, {:read, source})
          end,
          nil
        )

        Sandbox.unboxed_run(Repo, fn ->
          Sixnet.Overlay.UserGrants.reconcile(ctx.scope.id)
        end)
      end)

    refute Task.yield(reconciling, 200)
    refute_received {:read, "node_claims"}

    send(admitting.pid, :commit)
    assert {:ok, :admitted} = Task.await(admitting, 5_000)
    assert {:ok, _outcome} = Task.await(reconciling, 5_000)
    assert_received {:read, "node_claims"}
    :telemetry.detach(queries)
  end

  defp act(:remove, ctx),
    do: Sixnet.Overlay.end_membership(person_of(ctx.scope), network_of(ctx.scope))

  defp act(:admit, %{operation: :join} = ctx),
    do: Sixnet.Overlay.add_membership(person_of(ctx.scope), ctx.other)

  defp act(:admit, %{operation: :enroll} = ctx), do: enroll(ctx.scope)

  defp enroll(scope) do
    Nodes.enroll(scope, %{
      user_id: scope.id,
      name: "membership-race",
      head_node_id: UUIDv7.generate()
    })
  end
end
