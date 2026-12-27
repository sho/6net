defmodule SixnetWeb.Overlay.DerpControllerTest do
  @moduledoc """
  The plane's three routes, through the router and both plugs: what each
  status means on the wire, and that every 200 is a record the relay can
  verify with the key it holds.
  """

  # Writes the application env and resets named limiter processes.
  use SixnetWeb.ConnCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog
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
    SixnetWeb.OverlayDerpRefusalRateLimiter.reset()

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

  # As the relay sends it: a JSON body, read from its bytes.
  defp authorize(conn, body, path \\ "/overlay/derp/authorize") do
    conn
    |> put_req_header("content-type", "application/json")
    |> post(path, Jason.encode!(body))
  end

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

  describe "two relays, each with its own credential and region" do
    @other_secret String.duplicate("t", 48)

    # `derp-1` serves 900, the region the map names. `derp-2` serves 901, which
    # no map names: a relay being rehearsed, or one nodes have been sent away
    # from.
    setup %{conn: conn} do
      overlay = Application.get_env(:sixnet, Sixnet.Overlay)

      Application.put_env(
        :sixnet,
        Sixnet.Overlay,
        Keyword.merge(overlay,
          derp_secrets: %{"derp-1" => @secret, "derp-2" => @other_secret},
          derp_relay_regions: "derp-1=900;derp-2=901"
        )
      )

      %{first: conn, second: as_relay(conn, "derp-2", @other_secret)}
    end

    defp as_relay(conn, instance, secret) do
      conn
      |> put_req_header("x-derp-instance", instance)
      |> put_req_header("authorization", "Bearer " <> secret)
    end

    # The region and expiry a signed lease carries.
    defp lease(conn) do
      <<"DXAL", 1::16, 11::16, "sixnet-test", _key::binary-size(32), rest::binary>> =
        conn |> response(200) |> verified()

      <<region::32, _policy::64, _quota::64, _issued::64, expires::64, _limits::binary>> =
        Enum.reduce(1..4, rest, fn _field, <<size::16, _text::binary-size(size), rest::binary>> ->
          rest
        end)

      %{region: region, expires_at_ms: expires}
    end

    defp revoked(scope) do
      {node, bytes} = enrolled(scope)
      {:ok, _node} = Nodes.rotate_key(scope, node, text(bytes), text(key_bytes()))
      bytes
    end

    defp every_route(conn, region) do
      [
        authorize(conn, %{node_key: Base.encode16(key_bytes()), region_id: region}),
        get(conn, ~p"/overlay/derp/revocations?cursor=&wait_ms=0&region_id=#{region}"),
        get(conn, ~p"/overlay/derp/reconcile?region_id=#{region}")
      ]
    end

    test "a lease is for the region of the relay that asked", ctx do
      {_node, bytes} = enrolled(ctx.scope)
      body = %{node_key: Base.encode16(bytes)}

      assert lease(authorize(ctx.first, body)).region == 900
      assert lease(authorize(ctx.second, body)).region == 901
    end

    test "a relay the map does not name is served on every route", ctx do
      refute 901 in Enum.map(Overlay.DerpRegions.advertised(), & &1.id)
      start = tail()
      {_node, live} = enrolled(ctx.scope)
      closed = revoked(ctx.scope)

      assert lease(authorize(ctx.second, %{node_key: Base.encode16(live)})).region == 901

      assert <<"DXRV", _::binary>> =
               ctx.second
               |> get(~p"/overlay/derp/revocations?cursor=#{start}&wait_ms=0")
               |> response(200)
               |> verified()

      assert [<<"DXRV", 1::16, 11::16, "sixnet-test", ^closed::binary-size(32), _::binary>>] =
               ctx.second
               |> get(~p"/overlay/derp/reconcile?cursor=#{start}")
               |> response(200)
               |> records()
               |> Enum.map(&verified/1)
    end

    test "a relay the map has dropped is served until its credential is removed", ctx do
      overlay = Application.get_env(:sixnet, Sixnet.Overlay)

      only_901 =
        Jason.encode!([
          %{id: 901, code: "new", name: "New", host: "relay-b.example", preferred: true}
        ])

      Application.put_env(:sixnet, Sixnet.Overlay, Keyword.put(overlay, :derp_regions, only_901))
      {_node, bytes} = enrolled(ctx.scope)
      body = %{node_key: Base.encode16(bytes)}

      assert lease(authorize(ctx.first, body)).region == 900

      Application.put_env(
        :sixnet,
        Sixnet.Overlay,
        Keyword.merge(overlay,
          derp_regions: only_901,
          derp_secrets: %{"derp-2" => @other_secret},
          derp_relay_regions: "derp-2=901"
        )
      )

      capture_log(fn ->
        assert json_response(authorize(ctx.first, body), 401) == %{"error" => "unauthorized"}
      end)

      assert lease(authorize(ctx.second, body)).region == 901
    end

    test "a call that names the relay's own region is answered", ctx do
      {_node, bytes} = enrolled(ctx.scope)

      for region <- [901, "901"] do
        body = %{node_key: Base.encode16(bytes), region_id: region}
        assert lease(authorize(ctx.second, body)).region == 901
      end

      assert ctx.second |> get(~p"/overlay/derp/reconcile?region_id=901") |> response(200)
    end

    test "a call that names another region is 403 on every route, and logged", ctx do
      {_node, bytes} = enrolled(ctx.scope)

      log =
        capture_log(fn ->
          for {conn, region} <- [{ctx.first, 901}, {ctx.second, 900}, {ctx.second, "nine"}],
              answer <- every_route(conn, region) do
            assert json_response(answer, 403) == %{"error" => "wrong_region"}
          end

          # Its own key, and still no lease for a region that is not its own.
          answer = authorize(ctx.first, %{node_key: Base.encode16(bytes), region_id: 901})
          assert json_response(answer, 403) == %{"error" => "wrong_region"}
        end)

      assert log =~ "relay instance derp-1 serves region 900 and named another"
    end

    # What is refused is what was sent. Of two values the parsers keep one,
    # and a call must not pass by which one that is.
    test "a call that names its own region and another is 403, in either order", ctx do
      {_node, bytes} = enrolled(ctx.scope)
      key = Base.encode16(bytes)
      json = put_req_header(ctx.first, "content-type", "application/json")

      capture_log(fn ->
        conflicting = [
          get(ctx.first, "/overlay/derp/reconcile?region_id=901&region_id=900"),
          get(ctx.first, "/overlay/derp/reconcile?region_id=900&region_id=901"),
          get(ctx.first, "/overlay/derp/revocations?wait_ms=0&region_id=901&region_id=900"),
          get(ctx.first, "/overlay/derp/revocations?wait_ms=0&region_id=900&region_id=901"),
          authorize(
            ctx.first,
            %{node_key: key},
            "/overlay/derp/authorize?region_id=901&region_id=900"
          ),
          # The query says one region and the body the other.
          authorize(
            ctx.first,
            %{node_key: key, region_id: 900},
            "/overlay/derp/authorize?region_id=901"
          ),
          authorize(
            ctx.first,
            %{node_key: key, region_id: 901},
            "/overlay/derp/authorize?region_id=900"
          ),
          # One JSON object with the key twice.
          post(
            json,
            "/overlay/derp/authorize",
            ~s({"node_key":"#{key}","region_id":901,"region_id":900})
          ),
          post(
            json,
            "/overlay/derp/authorize",
            ~s({"node_key":"#{key}","region_id":900,"region_id":901})
          ),
          # And a form body with it twice.
          ctx.first
          |> put_req_header("content-type", "application/x-www-form-urlencoded")
          |> post("/overlay/derp/authorize", "node_key=#{key}&region_id=901&region_id=900")
        ]

        for answer <- conflicting do
          assert json_response(answer, 403) == %{"error" => "wrong_region"}
        end
      end)
    end

    test "a region named twice, or as a list or an object, is 403 even if it is its own", ctx do
      {_node, bytes} = enrolled(ctx.scope)
      key = Base.encode16(bytes)
      json = put_req_header(ctx.first, "content-type", "application/json")

      capture_log(fn ->
        repeated = [
          get(ctx.first, "/overlay/derp/reconcile?region_id=900&region_id=900"),
          get(ctx.first, "/overlay/derp/reconcile?region_id[]=900"),
          get(ctx.first, "/overlay/derp/revocations?wait_ms=0&region_id[a]=900"),
          post(
            json,
            "/overlay/derp/authorize",
            ~s({"node_key":"#{key}","region_id":900,"region_id":900})
          ),
          post(json, "/overlay/derp/authorize", ~s({"node_key":"#{key}","region_id":[900]})),
          post(json, "/overlay/derp/authorize", ~s({"node_key":"#{key}","region_id":{"id":900}})),
          post(json, "/overlay/derp/authorize", ~s({"node_key":"#{key}","region_id":900.0})),
          post(json, "/overlay/derp/authorize", ~s({"node_key":"#{key}","region_id":null}))
        ]

        for answer <- repeated do
          assert json_response(answer, 403) == %{"error" => "wrong_region"}
        end
      end)

      # Once in the query and once in the body, both its own, is answered.
      once =
        authorize(
          ctx.first,
          %{node_key: key, region_id: 900},
          "/overlay/derp/authorize?region_id=900"
        )

      assert lease(once).region == 900
    end

    # What cannot be read cannot be checked for a region, so it is not taken.
    test "a body that is not JSON or a form is 415, whatever it says", ctx do
      {_node, bytes} = enrolled(ctx.scope)
      key = Base.encode16(bytes)
      path = "/overlay/derp/authorize?node_key=#{key}"

      for type <- ["text/plain", "text/json", "application/octet-stream"],
          body <- [~s({"region_id":901}), ~s({"region_id":900}), "x"] do
        answer = ctx.first |> put_req_header("content-type", type) |> post(path, body)
        assert json_response(answer, 415) == %{"error" => "unsupported_body"}
      end

      # With no body at all, the same call is answered.
      for type <- ["text/plain", "application/json"] do
        answer = ctx.first |> put_req_header("content-type", type) |> post(path, "")
        assert lease(answer).region == 900
      end
    end

    # Through the real multipart parser: a field with an empty filename is one
    # it reads into the parameters, and no bytes of it reach the region check.
    test "a multipart body is 415, whichever region its field names", ctx do
      {_node, bytes} = enrolled(ctx.scope)
      key = Base.encode16(bytes)

      for region <- [901, 900], disposition <- [~s(; filename=""), ""] do
        body =
          "--relay\r\n" <>
            ~s(content-disposition: form-data; name="node_key"\r\n\r\n#{key}\r\n) <>
            "--relay\r\n" <>
            ~s(content-disposition: form-data; name="region_id"#{disposition}\r\n\r\n) <>
            "#{region}\r\n--relay--\r\n"

        answer =
          ctx.first
          |> put_req_header("content-type", "multipart/form-data; boundary=relay")
          |> post("/overlay/derp/authorize", body)

        assert json_response(answer, 415) == %{"error" => "unsupported_body"}
      end
    end

    test "a body on a GET is 415 on both, and none is answered as before", ctx do
      for path <- ["/overlay/derp/reconcile", "/overlay/derp/revocations?wait_ms=0"],
          type <- ["application/json", "text/plain"],
          region <- [901, 900] do
        answer =
          ctx.first
          |> put_req_header("content-type", type)
          |> get(path, ~s({"region_id":#{region}}))

        assert json_response(answer, 415) == %{"error" => "unsupported_body"}
      end

      json = put_req_header(ctx.first, "content-type", "application/json")
      assert json |> get("/overlay/derp/reconcile") |> response(200)
      assert json |> get("/overlay/derp/revocations?wait_ms=0") |> response(204)
    end

    # The router decodes a path's segments before it matches them, so this is
    # the authorize route, and its body is read as that route's is.
    test "a route spelled with an encoded letter is the same route", ctx do
      {_node, bytes} = enrolled(ctx.scope)
      key = Base.encode16(bytes)

      own = authorize(ctx.first, %{node_key: key, region_id: 900}, "/overlay/%64erp/authorize")
      assert lease(own).region == 900

      capture_log(fn ->
        other =
          authorize(ctx.first, %{node_key: key, region_id: 901}, "/overlay/%64erp/authorize")

        assert json_response(other, 403) == %{"error" => "wrong_region"}
      end)
    end

    # A relay bound to the wrong region is logged from a bucket of its own:
    # it stops being logged, and a stranger's refusals are neither used up by
    # it nor use it up.
    test "wrong-region refusals are logged from each relay's own bucket", ctx do
      limiter = SixnetWeb.OverlayDerpRefusalRateLimiter
      previous = Application.get_env(:sixnet, limiter)
      on_exit(fn -> Application.put_env(:sixnet, limiter, previous) end)

      Application.put_env(:sixnet, limiter,
        capacity: 2,
        refill_window_ms: 60_000,
        clock: fn -> 0 end
      )

      limiter.reset()

      wrong = fn conn, region -> get(conn, "/overlay/derp/reconcile?region_id=#{region}") end
      refused = "overlay derp plane refused a call"

      log =
        capture_log(fn ->
          for _call <- 1..5 do
            assert json_response(wrong.(ctx.first, 901), 403) == %{"error" => "wrong_region"}
          end
        end)

      assert length(String.split(log, "relay instance derp-1 serves region 900")) - 1 == 2

      # The other relay's bucket is its own.
      assert capture_log(fn -> wrong.(ctx.second, 900) end) =~
               "relay instance derp-2 serves region 901"

      # And a stranger is still answered 401, and logged, twice, then 429.
      stranger = as_relay(ctx.first, "derp-1", "not the secret")

      log =
        capture_log(fn ->
          for _call <- 1..2 do
            assert json_response(wrong.(stranger, 900), 401) == %{"error" => "unauthorized"}
          end

          assert json_response(wrong.(stranger, 900), 429) == %{"error" => "rate_limited"}
        end)

      assert length(String.split(log, refused)) - 1 == 2

      # Which leaves the relay's own bucket as it was: still 403, still unlogged.
      assert capture_log(fn ->
               assert json_response(wrong.(ctx.first, 901), 403) == %{"error" => "wrong_region"}
             end) == ""
    end

    test "one relay's credential under the other's name is 401 on every route", ctx do
      capture_log(fn ->
        for conn <- [
              as_relay(ctx.first, "derp-2", @secret),
              as_relay(ctx.first, "derp-1", @other_secret),
              as_relay(ctx.first, "derp-3", @secret)
            ],
            region <- [900, 901],
            answer <- every_route(conn, region) do
          assert json_response(answer, 401) == %{"error" => "unauthorized"}
        end
      end)
    end

    test "a revocation reaches both relays, by the stream and by reconcile", ctx do
      start = tail()
      closed = revoked(ctx.scope)

      for conn <- [ctx.first, ctx.second] do
        streamed = get(conn, ~p"/overlay/derp/revocations?cursor=#{start}&wait_ms=0")

        assert <<"DXRV", 1::16, 11::16, "sixnet-test", ^closed::binary-size(32), _::binary>> =
                 streamed |> response(200) |> verified()

        assert cursor(streamed) == Integer.to_string(tail())

        assert [record] =
                 conn
                 |> get(~p"/overlay/derp/reconcile?cursor=#{start}")
                 |> response(200)
                 |> records()

        assert <<"DXRV", 1::16, 11::16, "sixnet-test", ^closed::binary-size(32), _::binary>> =
                 verified(record)

        # And the closed key itself is a revocation at each, never a lease.
        assert <<"DXRV", _::binary>> =
                 conn
                 |> authorize(%{node_key: Base.encode16(closed)})
                 |> response(200)
                 |> verified()
      end
    end

    test "a renewal is a fresh lease for the same region", ctx do
      {_node, bytes} = enrolled(ctx.scope)
      body = %{node_key: Base.encode16(bytes), region_id: 901}

      first = lease(authorize(ctx.second, Map.put(body, :renewal, false)))
      Process.sleep(2)
      renewed = lease(authorize(ctx.second, Map.put(body, :renewal, true)))

      assert renewed.region == 901
      assert renewed.expires_at_ms > first.expires_at_ms
    end

    test "a key nobody holds is 404 at both, and a revoked node's is a revocation", ctx do
      {node, bytes} = enrolled(ctx.scope)
      {:ok, _revoked} = Nodes.revoke(ctx.scope, node, "gone")

      for conn <- [ctx.first, ctx.second] do
        unknown = authorize(conn, %{node_key: Base.encode16(key_bytes())})
        assert json_response(unknown, 404) == %{"error" => "unknown_node"}

        assert <<"DXRV", _::binary>> =
                 conn
                 |> authorize(%{node_key: Base.encode16(bytes)})
                 |> response(200)
                 |> verified()
      end
    end

    # Closing a network takes what it carries, not its nodes' leases
    # (`DerpAdmission`): the same answer as before, at either relay.
    test "a node of a closed network is answered as it was with one relay", ctx do
      {_node, bytes} = enrolled(ctx.scope)
      body = %{node_key: Base.encode16(bytes)}
      before = for conn <- [ctx.first, ctx.second], do: authorize(conn, body).status

      {:ok, _closed} = Overlay.Roster.close_network(network_of(ctx.scope))

      assert before == [200, 200]
      assert lease(authorize(ctx.first, body)).region == 900
      assert lease(authorize(ctx.second, body)).region == 901
    end
  end

  defp records(<<>>), do: []

  defp records(<<size::16, record::binary-size(size), rest::binary>>),
    do: [record | records(rest)]
end
