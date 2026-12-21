defmodule SixnetWeb.Plugs.OverlayNodeAuthTest do
  @moduledoc """
  The node credential and the `node_capver`, on top of an address that has
  already been resolved (master §2.1, §2.8).

  The claim worth proving is the one master §2.8 makes: the credential and the
  attributed address have to agree. A perfectly valid credential belonging to
  ANOTHER node is refused, which is what makes a leaked credential worth
  nothing off the overlay — off-net there is no attributed address at all.
  """

  use Sixnet.DataCase, async: true

  import Plug.Conn
  import Plug.Test
  import Sixnet.OverlayFixtures

  alias Sixnet.Overlay
  alias Sixnet.Overlay.Capver
  alias SixnetWeb.Plugs.OverlayNodeAuth

  setup do
    scope = overlay_scope_fixture()
    {node, _grant, credential} = credentialled_node_fixture(scope)

    %{scope: scope, node: node, credential: credential}
  end

  # What `SixnetWeb.Plugs.OverlayIngress` left behind, and nothing else:
  # this plug reads the node off the conn rather than out of the request.
  defp call(node, headers) do
    Enum.reduce(headers, conn(:get, "/overlay/self/config"), fn {name, value}, conn ->
      put_req_header(conn, name, value)
    end)
    |> assign(:overlay_node, node)
    |> OverlayNodeAuth.call(OverlayNodeAuth.init([]))
  end

  defp authed(node, credential, capver \\ "2") do
    call(node, [{"authorization", "Bearer #{credential}"}, {"x-node-capver", capver}])
  end

  defp error(conn), do: Jason.decode!(conn.resp_body)["error"]

  describe "the credential" do
    test "the right one for the resolved node passes", ctx do
      conn = authed(ctx.node, ctx.credential)

      refute conn.halted
      assert conn.assigns.node_capver == 2
    end

    test "a credential belonging to ANOTHER node is refused", ctx do
      {_other, _grant, other_credential} = credentialled_node_fixture(ctx.scope)

      # Valid, live, and issued by us — and useless here, because the address
      # this request came from resolved to a different node.
      conn = authed(ctx.node, other_credential)

      assert conn.halted
      assert conn.status == 401
      assert error(conn) == "bad_credential"
    end

    test "a credential that is nearly right is not right", ctx do
      conn = authed(ctx.node, ctx.credential <> "x")

      assert conn.halted
      assert conn.status == 401
      assert error(conn) == "bad_credential"
    end

    test "a node that has never been issued one admits nothing", ctx do
      {node, _grant} = user_node_fixture(ctx.scope)

      conn = authed(node, ctx.credential)

      assert conn.halted
      assert error(conn) == "bad_credential"
    end

    test "a revoked node is refused, and told so", ctx do
      stub_head!()

      {:ok, revoked} =
        Overlay.revoke_node(ctx.scope, ctx.node, network_of(ctx.scope), "the laptop was seized")

      conn = authed(revoked, ctx.credential)

      assert conn.halted
      assert conn.status == 401
      assert error(conn) == "node_revoked"
    end

    test "a missing or malformed bearer is refused", ctx do
      for headers <- [
            [{"x-node-capver", "2"}],
            [{"authorization", ctx.credential}, {"x-node-capver", "2"}],
            [{"authorization", "Bearer "}, {"x-node-capver", "2"}],
            [{"authorization", "Basic #{ctx.credential}"}, {"x-node-capver", "2"}]
          ] do
        conn = call(ctx.node, headers)

        assert conn.halted
        assert conn.status == 401
        assert error(conn) == "no_credential"
      end
    end

    test "the credential is checked before the capver", ctx do
      # A node holding the wrong credential learns nothing about which versions
      # this deploy speaks.
      conn = authed(ctx.node, "not-the-credential", "0")

      assert error(conn) == "bad_credential"
    end
  end

  describe "the capver" do
    test "a missing header is refused rather than defaulted", ctx do
      conn = call(ctx.node, [{"authorization", "Bearer #{ctx.credential}"}])

      assert conn.halted
      assert conn.status == 400
      assert error(conn) == "capver_required"
    end

    test "one this deploy cannot read is told apart from one that is absent", ctx do
      for declared <- ["one", "1.5", "", "-1"] do
        conn = authed(ctx.node, ctx.credential, declared)

        assert conn.halted
        assert conn.status == 400
        assert error(conn) == "capver_malformed"
      end
    end

    test "below the floor is a 426, carrying the floor", ctx do
      conn = authed(ctx.node, ctx.credential, "0")

      assert conn.halted
      assert conn.status == 426

      # The one refusal the node can do something about, so it is told what to
      # do about it.
      body = Jason.decode!(conn.resp_body)
      assert body["error"] == "capver_below_floor"
      assert body["floor"] == Capver.floor()
    end

    test "above the floor passes and is recorded on the conn", ctx do
      conn = authed(ctx.node, ctx.credential, "2")

      refute conn.halted
      assert conn.assigns.node_capver == 2
    end
  end

  test "a pipeline that skipped the ingress plug is a wiring mistake, not a refusal", ctx do
    assert_raise KeyError, fn ->
      conn(:get, "/overlay/self/config")
      |> put_req_header("authorization", "Bearer #{ctx.credential}")
      |> put_req_header("x-node-capver", "2")
      |> OverlayNodeAuth.call(OverlayNodeAuth.init([]))
    end
  end
end
