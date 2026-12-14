defmodule Sixnet.Overlay.RuntimeRevocationConcurrencyTest do
  use ExUnit.Case, async: false

  import Ecto.Query
  import Sixnet.AccountsFixtures
  import Sixnet.OverlayFixtures
  import Sixnet.Unboxed

  alias Ecto.Adapters.SQL.Sandbox
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Change
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeEvent
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.Revocation
  alias Sixnet.Overlay.RuntimeRevocationWorker
  alias Sixnet.AfterCommit
  alias Sixnet.Repo
  alias Sixnet.Subjects.Subject

  setup do
    discard_commits_on_exit()

    {scope, run, node} =
      unboxed(fn ->
        scope = overlay_scope_fixture()
        run = case_runtime_fixture(scope)
        node = node_for_runtime_fixture(scope, run)
        {scope, run, node}
      end)

    on_exit(fn ->
      unboxed(fn ->
        Repo.delete_all(from(n in Node, where: n.id == ^node.id))
        Repo.delete_all(from(r in Subject, where: r.id == ^run.id))
        Repo.delete_all(from(o in Network, where: o.id == ^scope.network_id))
      end)
    end)

    %{scope: scope, run: run, node: node}
  end

  # Every immediate attempt sees the node's org set grow under it, so all three
  # give up; the request still answers with the job it committed first, and that
  # job finishes the revocation.
  @tag :capture_log
  test "a request survives three expanding org sets and its durable job finishes revocation",
       ctx do
    organizations = unboxed(fn -> Enum.map(1..3, fn _ -> organization_fixture() end) end)

    on_exit(fn ->
      unboxed(fn ->
        ids = Enum.map(organizations, & &1.id)
        Repo.delete_all(from(o in Network, where: o.id in ^ids))
      end)
    end)

    parent = self()
    handler = {__MODULE__, make_ref()}
    probe = {__MODULE__, :seed_reads}

    :ok =
      :telemetry.attach(
        handler,
        [:sixnet, :repo, :query],
        fn _, _, metadata, _ ->
          if Process.get(probe) != nil and
               String.starts_with?(metadata.query, "SELECT DISTINCT") and
               String.contains?(metadata.query, ~s(FROM "node_grants")) do
            count = Process.get(probe) + 1
            Process.put(probe, count)

            if count in [1, 3, 5] do
              send(parent, {:seed_read, self(), count})

              receive do
                :grant_committed -> :ok
              after
                5_000 -> flunk("grant did not expand the captured seed")
              end
            end
          end
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    requesting =
      Task.async(fn ->
        unboxed(fn ->
          Process.put(probe, 0)
          result = Overlay.request_runtime_revocation(ctx.run)
          send(parent, {:seed_reads, Process.get(probe)})
          result
        end)
      end)

    for {org, count} <- Enum.zip(organizations, [1, 3, 5]) do
      assert_receive {:seed_read, writer, ^count}, 5_000
      assert {:ok, _} = unboxed(fn -> Grants.ensure(ctx.scope, ctx.node, org) end)
      send(writer, :grant_committed)
    end

    assert {:ok, %Oban.Job{}} = Task.await(requesting, 5_000)
    assert_receive {:seed_reads, 6}

    unboxed(fn ->
      assert Repo.reload!(ctx.node).status == :active
      worker = "Sixnet.Overlay.RuntimeRevocationWorker"

      assert [%Oban.Job{} = job] =
               Repo.all(
                 from(j in Oban.Job,
                   where: j.worker == ^worker and j.args["runtime_id"] == ^ctx.run.id
                 )
               )

      assert :ok = RuntimeRevocationWorker.perform(job)
      assert Repo.reload!(ctx.node).status == :revoked

      refute Repo.exists?(
               from(g in NodeGrant, where: g.node_id == ^ctx.node.id and g.status == :active)
             )
    end)
  end

  for first <- [:synchronous, :job] do
    @tag first: first
    test "#{first} revocation commits while the other runtime path waits", ctx do
      parent = self()

      first =
        Task.async(fn ->
          unboxed(fn ->
            AfterCommit.transact(fn ->
              assert :ok = revoke(ctx.first, ctx.run)
              send(parent, {:revoked_uncommitted, self()})

              receive do
                :commit -> {:ok, :committed}
              after
                5_000 -> flunk("first revocation was not released")
              end
            end)
          end)
        end)

      assert_receive {:revoked_uncommitted, writer}, 5_000
      other = if ctx.first == :job, do: :synchronous, else: :job

      second =
        Task.async(fn ->
          unboxed(fn ->
            send(parent, :second_started)
            result = revoke(other, ctx.run)
            send(parent, :second_finished)
            result
          end)
        end)

      assert_receive :second_started, 5_000
      refute_receive :second_finished, 100
      send(writer, :commit)
      assert {:ok, :committed} = Task.await(first, 5_000)
      assert :ok = Task.await(second, 5_000)

      unboxed(fn ->
        assert Repo.reload!(ctx.node).status == :revoked

        assert Repo.aggregate(
                 from(e in NodeEvent, where: e.node_id == ^ctx.node.id and e.kind == "revoked"),
                 :count
               ) == 1

        assert Repo.aggregate(
                 from(c in Change, where: c.node_id == ^ctx.node.id and c.kind == "removed"),
                 :count
               ) == 1

        refute Repo.exists?(
                 from(g in NodeGrant, where: g.node_id == ^ctx.node.id and g.status == :active)
               )
      end)
    end
  end

  defp revoke(:synchronous, run) do
    assert {:ok, _} = Revocation.revoke_runtime(run)
    :ok
  end

  defp revoke(:job, run) do
    RuntimeRevocationWorker.perform(%Oban.Job{
      args: %{"runtime_id" => run.id},
      attempt: 1,
      max_attempts: 5
    })
  end

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)
end
