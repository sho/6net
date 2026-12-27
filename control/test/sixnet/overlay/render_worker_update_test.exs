defmodule Sixnet.Overlay.RenderWorkerUpdateTest do
  use Sixnet.DataCase, async: false
  use Oban.Testing, repo: Sixnet.Repo

  import Sixnet.OverlayFixtures

  alias Sixnet.Overlay.Render.Store
  alias Sixnet.Overlay.RenderWorker

  setup do
    dir = Path.join(System.tmp_dir!(), "render-update-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "VERSION"), "0.1.40\n")
    File.write!(Path.join(dir, "connector-linux-amd64"), "ELF-ish")
    previous = Application.get_env(:sixnet, :node_release_dir)
    Application.put_env(:sixnet, :node_release_dir, dir)

    on_exit(fn ->
      Application.put_env(:sixnet, :node_release_dir, previous)
      File.rm_rf!(dir)
      Application.delete_env(:sixnet, :connector_latest_version)
      Application.delete_env(:sixnet, :connector_manifest_url)
    end)

    scope = overlay_scope_fixture()
    gateway_fixture(scope)
    {node, _grant} = machine_node_fixture(scope)
    %{node: node}
  end

  @manifest "https://github.com/sho/6net/releases/download/client/v0.1.40/manifest.json"

  test "a rendered document carries the version, the floor, the manifest address and the checksums",
       %{node: node} do
    Application.put_env(:sixnet, :connector_latest_version, "0.1.40")
    Application.put_env(:sixnet, :connector_manifest_url, @manifest)

    assert :ok = perform_job(RenderWorker, %{node_id: node.id})
    %{rendered: rendered} = Store.latest_config(node.id)
    expected = :sha256 |> :crypto.hash("ELF-ish") |> Base.encode16(case: :lower)

    assert %{
             "update" => %{
               "latest_version" => "0.1.40",
               "min_version" => nil,
               "manifest_url" => @manifest,
               "checksums" => %{"linux/amd64" => ^expected}
             }
           } = rendered
  end

  test "with no release named, a rendered document advertises no update", %{node: node} do
    assert :ok = perform_job(RenderWorker, %{node_id: node.id})
    %{rendered: rendered} = Store.latest_config(node.id)

    assert rendered["update"] == %{
             "latest_version" => nil,
             "min_version" => nil,
             "manifest_url" => nil,
             "checksums" => %{}
           }
  end
end
