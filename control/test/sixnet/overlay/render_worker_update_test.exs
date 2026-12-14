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
    end)

    scope = overlay_scope_fixture()
    gateway_fixture(scope)
    {node, _grant} = machine_node_fixture(scope)
    %{node: node}
  end

  test "a rendered document carries the shipped version, the floor, the manifest and the checksums",
       %{node: node} do
    assert :ok = perform_job(RenderWorker, %{node_id: node.id})
    %{rendered: rendered} = Store.latest_config(node.id)
    expected = :sha256 |> :crypto.hash("ELF-ish") |> Base.encode16(case: :lower)

    assert %{
             "update" => %{
               "latest_version" => "0.1.40",
               "min_version" => nil,
               "manifest_url" => url,
               "checksums" => %{"linux/amd64" => ^expected}
             }
           } = rendered

    assert String.ends_with?(url, "/downloads/connector/manifest")
  end
end
