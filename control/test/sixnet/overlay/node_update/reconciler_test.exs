defmodule Sixnet.Overlay.NodeUpdate.ReconcilerTest do
  use Sixnet.DataCase, async: false
  use Oban.Testing, repo: Sixnet.Repo

  import ExUnit.CaptureLog
  import Sixnet.OverlayFixtures

  alias Sixnet.Overlay.NodeUpdate.Reconciler
  alias Sixnet.Overlay.RenderWorker

  setup do
    dir = Path.join(System.tmp_dir!(), "reconcile-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "VERSION"), "0.1.40\n")
    previous = Application.get_env(:sixnet, :node_release_dir)
    Application.put_env(:sixnet, :node_release_dir, dir)
    Application.put_env(:sixnet, :connector_latest_version, "0.1.40")

    on_exit(fn ->
      Application.put_env(:sixnet, :node_release_dir, previous)
      File.rm_rf!(dir)
      Application.delete_env(:sixnet, :connector_min_version)
      Application.delete_env(:sixnet, :connector_latest_version)
      Application.delete_env(:sixnet, :connector_manifest_url)
    end)

    scope = overlay_scope_fixture()
    gateway_fixture(scope)
    {node, _grant} = machine_node_fixture(scope)
    :ok = perform_job(RenderWorker, %{node_id: node.id})
    # The fixtures' own renders are still queued, and a queued render would
    # both fail the refute and coalesce the reconciler's into it.
    Repo.delete_all(Oban.Job)
    %{node: node, dir: dir}
  end

  test "a node rendered at the current version is left alone, and nothing is logged", %{
    node: node
  } do
    assert capture_log(fn -> assert {:ok, 0} = perform_job(Reconciler, %{}) end) == ""
    refute_enqueued(worker: RenderWorker, args: %{node_id: node.id})
  end

  test "a node rendered at an older version is enqueued for a render", %{node: node} do
    Application.put_env(:sixnet, :connector_latest_version, "0.1.41")
    assert {:ok, 1} = perform_job(Reconciler, %{})
    assert_enqueued(worker: RenderWorker, args: %{node_id: node.id})
  end

  test "a newly named manifest address is enqueued for a render", %{node: node} do
    Application.put_env(
      :sixnet,
      :connector_manifest_url,
      "https://releases.example/client/v0.1.40/manifest.json"
    )

    assert {:ok, 1} = perform_job(Reconciler, %{})
    assert_enqueued(worker: RenderWorker, args: %{node_id: node.id})
  end

  test "an update that is no longer advertised is enqueued for a render", %{node: node} do
    Application.delete_env(:sixnet, :connector_latest_version)
    assert {:ok, 1} = perform_job(Reconciler, %{})
    assert_enqueued(worker: RenderWorker, args: %{node_id: node.id})
  end

  test "a newly published floor is enqueued for a render", %{node: node} do
    :ok = Application.put_env(:sixnet, :connector_min_version, "0.1.40")

    assert {:ok, 1} = perform_job(Reconciler, %{})
    assert_enqueued(worker: RenderWorker, args: %{node_id: node.id})
  end

  test "a rebuilt binary at the same version is enqueued for a render", %{node: node, dir: dir} do
    File.write!(Path.join(dir, "connector-linux-amd64"), "ELF-ish")

    assert {:ok, 1} = perform_job(Reconciler, %{})
    assert_enqueued(worker: RenderWorker, args: %{node_id: node.id})
  end

  test "a floor above the latest version is logged as an error, and the pass still runs" do
    :ok = Application.put_env(:sixnet, :connector_min_version, "9.9.9")

    log = capture_log(fn -> assert {:ok, 0} = perform_job(Reconciler, %{}) end)

    assert log =~ "[error]"
    assert log =~ ~s("9.9.9")
    assert log =~ ~s("0.1.40")
  end
end
