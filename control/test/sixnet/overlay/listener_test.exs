defmodule Sixnet.Overlay.ListenerTest do
  @moduledoc """
  The bound port the node-facing router is served on (master §0).

  One socket test and two decisions. The socket test is the only place in this
  slice where the router is reached the way a Connector reaches it — over TCP,
  through Bandit, with nothing mocked between the wire and
  `SixnetWeb.OverlayRouter` — so it is what says the pipeline is actually
  wired to a listener rather than only to a test's `call/2`.
  """

  use Sixnet.DataCase, async: false

  import Sixnet.OverlayFixtures

  alias Sixnet.Net
  alias Sixnet.Overlay.Listener
  alias Sixnet.Overlay.Render
  alias Sixnet.Overlay.Render.Store

  describe "the socket" do
    setup do
      scope = overlay_scope_fixture()
      {node, grant, credential} = credentialled_node_fixture(scope)

      {:ok, revision} =
        Store.put_config(Repo, node.id, Render.renderer_version(), %{
          "renderer_version" => 1,
          "capver_floor" => 1
        })

      pid = start_supervised!({Listener, port: 0, ip: {127, 0, 0, 1}})
      {:ok, port} = Listener.listening_port(pid)

      %{
        port: port,
        credential: credential,
        address: grant_address_string(grant),
        revision: revision
      }
    end

    test "serves a real config pull over TCP", ctx do
      # The sandbox owns this connection and Bandit's acceptor process is not
      # this one, so the router's own reads have to be allowed through.
      Ecto.Adapters.SQL.Sandbox.mode(Repo, {:shared, self()})

      {:ok, response} =
        Req.new(
          url: "http://127.0.0.1:#{ctx.port}/overlay/self/config",
          params: [timeout_ms: 0],
          headers: [
            {"x-overlay-peer", ctx.address},
            {"x-node-capver", "2"},
            {"authorization", "Bearer " <> ctx.credential}
          ],
          retry: false
        )
        |> then(
          &Net.request(%Net.Policy{allowed_urls: ["http://127.0.0.1:#{ctx.port}"]}, nil, &1)
        )

      assert response.status == 200
      assert response.body == ctx.revision.rendered
    end

    test "and refuses a caller the gateway could not attribute", ctx do
      Ecto.Adapters.SQL.Sandbox.mode(Repo, {:shared, self()})

      {:ok, response} =
        Req.new(
          url: "http://127.0.0.1:#{ctx.port}/overlay/self/config",
          headers: [{"x-node-capver", "2"}],
          retry: false
        )
        |> then(
          &Net.request(%Net.Policy{allowed_urls: ["http://127.0.0.1:#{ctx.port}"]}, nil, &1)
        )

      assert response.status == 401
      assert response.body["error"] == "no_overlay_peer"
    end
  end

  describe "child_spec/1" do
    test "starting it while :overlay is disabled is a wiring mistake" do
      assert_raise RuntimeError, ~r/not enabled/, fn -> Listener.child_spec([]) end
    end

    test "an explicit port is a caller saying 'start regardless'" do
      spec = Listener.child_spec(port: 0)

      assert %{id: Sixnet.Overlay.Listener, type: :supervisor} = spec
      assert {Bandit, :start_link, [opts]} = spec.start
      assert opts[:plug] == SixnetWeb.OverlayRouter
      assert opts[:port] == 0
    end

    # The ceiling on connected nodes is acceptors × connections, not
    # ThousandIsland's own defaults left implicit — this is what says the
    # child spec actually hands them to Bandit rather than only to config.
    test "the connection ceiling is explicit, not ThousandIsland's own default" do
      spec = Listener.child_spec(port: 0, num_acceptors: 7, num_connections: 42)

      assert {Bandit, :start_link, [opts]} = spec.start
      assert opts[:thousand_island_options] == [num_acceptors: 7, num_connections: 42]
    end

    test "the ceiling still has a number when config says nothing about it" do
      spec = Listener.child_spec(port: 0)

      assert {Bandit, :start_link, [opts]} = spec.start
      assert opts[:thousand_island_options] == [num_acceptors: 100, num_connections: 16_384]
    end
  end

  describe "bind_ip/1" do
    test "loopback unless a deployment says otherwise" do
      assert Listener.bind_ip([]) == {127, 0, 0, 1}
      assert Listener.bind_ip(ip: "0.0.0.0") == {0, 0, 0, 0}
      assert Listener.bind_ip(ip: "10.0.0.4") == {10, 0, 0, 4}
      assert Listener.bind_ip(ip: {10, 0, 0, 4}) == {10, 0, 0, 4}
    end

    test "an address that is not one raises rather than binding somewhere else" do
      assert_raise RuntimeError, ~r/not an address/, fn -> Listener.bind_ip(ip: "the office") end
    end
  end
end
