defmodule SixnetWeb.Overlay.DerpControllerTest do
  @moduledoc """
  The plane's three routes, through the router and both plugs: what each
  status means on the wire, and that every 200 is a record the relay can
  verify with the key it holds.
  """

  # Writes the application env and resets named limiter processes.
  use SixnetWeb.ConnCase, async: false

  import Ecto.Query
  import Sixnet.OverlayFixtures

  alias Sixnet.Overlay
  alias Sixnet.Overlay.DerpRevocation
  alias Sixnet.Overlay.Nodes
  alias Sixnet.Repo
  alias SixnetWeb.OverlayDerpRateLimiter

  @secret String.duplicate("s", 48)
  # DERPEX `ContractTest`'s seed, which `config/test.exs` signs with.
  @public_key elem(:crypto.generate_key(:eddsa, :ed25519, :binary.copy(<<0x10>>, 32)), 0)

  setup %{conn: conn} do
    stub_head!()
    overlay = Application.get_env(:sixnet, Sixnet.Overlay)
    on_exit(fn -> Application.put_env(:sixnet, Sixnet.Overlay, overlay) end)

    Application.put_env(
      :sixnet,
      Sixnet.Overlay,
      Keyword.put(overlay, :derp_secrets, %{"derp-1" => @secret})
    )

    OverlayDerpRateLimiter.reset()

    conn =
      conn
      |> put_req_header("x-derp-instance", "derp-1")
      |> put_req_header("authorization", "Bearer " <> @secret)

    %{conn: conn, scope: overlay_scope_fixture()}
  end

  defp key_bytes, do: :crypto.strong_rand_bytes(32)
  defp text(bytes), do: "nodekey:" <> Base.encode16(bytes, case: :lower)

  defp enrolled(scope) do
    bytes = key_bytes()

    {:ok, node} =
      Overlay.enroll_node(scope, %{
        name: "n-#{System.unique_integer([:positive])}",
        user_id: scope.id,
        head_node_id: "hn-#{System.unique_integer([:positive])}",
        node_key: text(bytes)
      })

    {node, bytes}
  end

  defp tail, do: Repo.one(from(r in DerpRevocation, select: coalesce(max(r.seq), 0)))

  defp authorize(conn, body), do: post(conn, ~p"/overlay/derp/authorize", body)

  # The record's payload, once its signature checks out under the relay's key.
  defp verified(signed) do
    size = byte_size(signed) - 64
    <<payload::binary-size(^size), signature::binary-size(64)>> = signed
    assert :crypto.verify(:eddsa, :none, payload, signature, [@public_key, :ed25519])
    payload
  end

  defp cursor(conn), do: conn |> get_resp_header("x-derp-cursor") |> List.first()

  describe "POST /overlay/derp/authorize" do
    test "an active node's key is a signed lease for that key", %{conn: conn, scope: scope} do
      {_node, bytes} = enrolled(scope)

      conn = authorize(conn, %{node_key: Base.encode16(bytes, case: :lower), renewal: false})

      assert get_resp_header(conn, "content-type") == ["application/octet-stream"]

      assert <<"DXAL", 1::16, 11::16, "sixnet-test", ^bytes::binary-size(32), _rest::binary>> =
               conn |> response(200) |> verified()
    end

    test "a closed key is a signed revocation", %{conn: conn, scope: scope} do
      {node, bytes} = enrolled(scope)
      {:ok, _node} = Nodes.rotate_key(scope, node, text(bytes), text(key_bytes()))

      conn = authorize(conn, %{node_key: Base.encode16(bytes, case: :upper)})

      assert <<"DXRV", 1::16, 11::16, "sixnet-test", ^bytes::binary-size(32), _rest::binary>> =
               conn |> response(200) |> verified()
    end

    test "a key nobody holds is 404, never a revocation", %{conn: conn} do
      conn = authorize(conn, %{node_key: Base.encode16(key_bytes())})
      assert json_response(conn, 404) == %{"error" => "unknown_node"}
    end

    test "a body with no 32-byte key is 422", %{conn: conn} do
      for body <- [
            %{},
            %{node_key: "abc"},
            %{node_key: Base.encode16(<<1, 2, 3>>)},
            %{node_key: 7}
          ] do
        assert json_response(authorize(conn, body), 422) == %{"error" => "invalid_request"}
      end
    end
  end

  describe "GET /overlay/derp/revocations" do
    test "answers the next live revocation and its seq as the cursor",
         %{conn: conn, scope: scope} do
      start = tail()
      {node, bytes} = enrolled(scope)
      {:ok, _node} = Nodes.rotate_key(scope, node, text(bytes), text(key_bytes()))
      row = Repo.get_by!(DerpRevocation, node_key: text(bytes))

      conn = get(conn, ~p"/overlay/derp/revocations?cursor=#{start}&wait_ms=0")

      assert <<"DXRV", _::binary>> = conn |> response(200) |> verified()
      assert cursor(conn) == Integer.to_string(row.seq)
    end

    test "an empty cursor starts at the beginning of the window, not the tail",
         %{conn: conn, scope: scope} do
      {node, bytes} = enrolled(scope)
      {:ok, _node} = Nodes.rotate_key(scope, node, text(bytes), text(key_bytes()))

      conn = get(conn, ~p"/overlay/derp/revocations?cursor=&wait_ms=0")

      assert response(conn, 200)
      assert String.to_integer(cursor(conn)) <= tail()
    end

    test "is 204 with the cursor at the deadline", %{conn: conn} do
      start = tail()
      conn = get(conn, ~p"/overlay/derp/revocations?cursor=#{start}&wait_ms=0")
      assert response(conn, 204) == ""
      assert cursor(conn) == Integer.to_string(start)
    end

    test "is 409 for a cursor the table does not hold", %{conn: conn} do
      conn = get(conn, ~p"/overlay/derp/revocations?cursor=#{tail() + 1}&wait_ms=0")
      assert json_response(conn, 409) == %{"error" => "cursor_not_held"}
    end

    test "is 422 for a cursor or wait that does not parse", %{conn: conn} do
      for query <- ["cursor=-1", "cursor=x", "cursor=1&wait_ms=-5", "cursor=99999999999999999999"] do
        conn = get(conn, "/overlay/derp/revocations?" <> query)
        assert json_response(conn, 422) == %{"error" => "invalid_request"}
      end
    end
  end

  describe "GET /overlay/derp/reconcile" do
    test "a page is length-prefixed records and the cursor after them; an empty one ends",
         %{conn: conn, scope: scope} do
      start = tail()

      keys =
        for _n <- 1..2 do
          {node, bytes} = enrolled(scope)
          {:ok, _node} = Nodes.rotate_key(scope, node, text(bytes), text(key_bytes()))
          bytes
        end

      page = get(conn, ~p"/overlay/derp/reconcile?cursor=#{start}")
      assert cursor(page) == Integer.to_string(tail())

      assert keys ==
               page
               |> response(200)
               |> records()
               |> Enum.map(fn record ->
                 <<"DXRV", 1::16, 11::16, "sixnet-test", key::binary-size(32), _::binary>> =
                   verified(record)

                 key
               end)

      last = get(conn, ~p"/overlay/derp/reconcile?cursor=#{cursor(page)}")
      assert response(last, 200) == ""
      assert cursor(last) == nil
    end

    test "is 409 for a cursor the table does not hold", %{conn: conn} do
      conn = get(conn, ~p"/overlay/derp/reconcile?cursor=#{tail() + 1}")
      assert json_response(conn, 409) == %{"error" => "cursor_not_held"}
    end
  end

  defp records(<<>>), do: []

  defp records(<<size::16, record::binary-size(size), rest::binary>>),
    do: [record | records(rest)]
end
