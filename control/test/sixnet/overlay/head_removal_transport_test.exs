defmodule Sixnet.Overlay.HeadRemovalTransportTest do
  # The real adapter needs a plug-free head configuration; application env is
  # global, so this file runs after async tests and restores that configuration.
  use Sixnet.DataCase, async: false
  use Oban.Testing, repo: Sixnet.Repo

  import Sixnet.OverlayFixtures

  alias Sixnet.Overlay.Head
  alias Sixnet.Overlay.Head.Client
  alias Sixnet.Overlay.HeadRemovalWorker
  alias Sixnet.Overlay.Nodes

  test "real Finch returns an unreachable head instead of raising on cleanup options" do
    scope = overlay_scope_fixture()
    {node, _grant} = machine_node_fixture(scope)
    assert {:ok, node} = Nodes.revoke(scope, node, "transport regression")

    bypass = Bypass.open()
    Bypass.down(bypass)
    previous = Application.fetch_env!(:sixnet, Head)
    on_exit(fn -> Application.put_env(:sixnet, Head, previous) end)

    Application.put_env(:sixnet, Head,
      base_url: "http://127.0.0.1:#{bypass.port}",
      api_key: "transport-test-only"
    )

    assert {:error, :head_unreachable} = perform_job(HeadRemovalWorker, %{node_id: node.id})

    assert {:error, :head_unreachable} =
             Client.delete_node(node.head_node_id,
               receive_timeout: 1_000,
               pool_timeout: 1_000,
               connect_options: [timeout: 1_000]
             )
  end
end
