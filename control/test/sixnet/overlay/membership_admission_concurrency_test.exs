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
