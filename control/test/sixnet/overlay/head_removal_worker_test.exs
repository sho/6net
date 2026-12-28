defmodule Sixnet.Overlay.HeadRemovalWorkerTest do
  use Sixnet.DataCase, async: true
  use Oban.Testing, repo: Sixnet.Repo

  import Sixnet.OverlayFixtures
  import ExUnit.CaptureLog
  alias Sixnet.Overlay.Change
  alias Sixnet.Overlay.Head.Client
  alias Sixnet.Overlay.HeadRemovalWorker

  test "a raised head error retries without undoing removal, and 404 completes it" do
    scope = overlay_scope_fixture()
    {node, _grant} = machine_node_fixture(scope)
    machine = Repo.get!(Sixnet.Subjects.Subject, node.machine_id)
    Req.Test.stub(Client, fn _conn -> raise "head fixture failed" end)

    assert {:ok, _} = Sixnet.Overlay.remove_machine(scope, machine)
    [job] = all_enqueued(worker: HeadRemovalWorker, args: %{node_id: node.id})
    removal = Repo.one!(from(c in Change, where: c.node_id == ^node.id and c.kind == "removed"))

    capture_log(fn ->
      assert %{failure: 1} = Oban.drain_queue(queue: :overlay, with_safety: true)
    end)

    failed = Repo.get!(Oban.Job, job.id)
    assert failed.state == "retryable"
    assert failed.attempt == 1
    assert Repo.reload!(node).status == :revoked
    assert Repo.reload!(removal) == removal

    Req.Test.stub(Client, fn conn -> Plug.Conn.send_resp(conn, 404, "{}") end)

    assert %{failure: 0} =
             Oban.drain_queue(queue: :overlay, with_scheduled: true, with_safety: false)

    assert Repo.get!(Oban.Job, job.id).state == "completed"
  end

  test "a live node is never deleted and pending jobs are unique per node" do
    scope = overlay_scope_fixture()
    {node, _grant} = machine_node_fixture(scope)
    Req.Test.stub(Client, fn _ -> flunk("live node must not be deleted") end)
    assert {:ok, first} = HeadRemovalWorker.enqueue(node.id)
    assert {:ok, second} = HeadRemovalWorker.enqueue(node.id)
    assert first.id == second.id
    assert :ok = perform_job(HeadRemovalWorker, %{node_id: node.id})
  end

  test "owner rollback discards the cleanup promise and revocation" do
    scope = overlay_scope_fixture()
    {node, _grant} = machine_node_fixture(scope)
    machine = Repo.get!(Sixnet.Subjects.Subject, node.machine_id)

    assert {:error, :owner_failed} =
             Sixnet.AfterCommit.transact(fn ->
               assert {:ok, _} = Sixnet.Overlay.remove_machine(scope, machine)
               assert_enqueued(worker: HeadRemovalWorker, args: %{node_id: node.id})
               {:error, :owner_failed}
             end)

    refute_enqueued(worker: HeadRemovalWorker, args: %{node_id: node.id})
    assert Repo.reload!(node).status == :active
    refute Repo.reload!(machine).removed_at
  end
end
