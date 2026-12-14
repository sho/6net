defmodule Sixnet.Overlay.Head.ClientTest do
  @moduledoc """
  The Sixnet → head channel (master §2.3's last row): the three things a
  World cannot express, plus a liveness probe.

  Every assertion below is against the fork's own generated surface
  (`gen/openapiv2/headscale/v1/headscale.swagger.json`), because a route or a
  field name this gets wrong fails as a 404 or a silently-ignored default at
  the one moment a machine is trying to join.
  """

  use ExUnit.Case, async: true

  alias Sixnet.Net
  alias Sixnet.Overlay.Head.Client

  # The base URL, the bearer and the stub's NAME all come from `config/test.exs`
  # and are never put into application env here. That env is global while
  # `Req.Test`'s ownership is per process, so a setup that installed a name of
  # its own could have it overwritten by a concurrently-running file between
  # the write and the request — which surfaces as "cannot find mock/stub … in
  # process" in whichever file lost the race. One fixed name, stubbed per test,
  # is owned by the test process and cannot collide.

  defp body_of(conn) do
    {:ok, body, conn} = Plug.Conn.read_body(conn)
    {Jason.decode!(body), conn}
  end

  describe "create_preauth_key/1" do
    test "POSTs a non-reusable, ten-minute key for the head's user" do
      Req.Test.stub(Client, fn conn ->
        assert conn.method == "POST"
        assert conn.request_path == "/api/v1/preauthkey"
        assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer hs-key"]

        {body, conn} = body_of(conn)

        # `reusable: false` is what makes one pre-auth key admit one machine,
        # and the expiry is the window a stolen key is worth stealing for.
        assert body["reusable"] == false
        assert body["user"] == "1"

        assert {:ok, expiry, _offset} = DateTime.from_iso8601(body["expiration"])
        assert_in_delta DateTime.diff(expiry, DateTime.utc_now()), 600, 5

        Req.Test.json(conn, %{"preAuthKey" => %{"id" => "7", "key" => "hskey-auth-secret"}})
      end)

      assert {:ok, %{id: "7", key: "hskey-auth-secret", expiration: nil}} =
               Client.create_preauth_key(ephemeral: true)
    end

    test "`ephemeral: true` is sent when the caller asks for it" do
      Req.Test.stub(Client, fn conn ->
        {body, conn} = body_of(conn)

        # `ephemeral` says nothing about this key's own life — the expiry above
        # is what ends that. It marks every NODE that joins with the key as
        # ephemeral, and the head's garbage collector then DELETES such a node
        # once it has been offline longer than `ephemeral.inactivity_timeout`.
        # True is for a case runtime, whose node the head is meant to forget.
        assert body["ephemeral"] == true

        Req.Test.json(conn, %{"preAuthKey" => %{"id" => "13", "key" => "hskey-auth-case"}})
      end)

      assert {:ok, %{id: "13"}} = Client.create_preauth_key(ephemeral: true)
    end

    test "`ephemeral: false` is sent when the caller asks for it" do
      Req.Test.stub(Client, fn conn ->
        {body, conn} = body_of(conn)

        # False is for a machine or a user: the node keeps its identity on the
        # head across an outage of any length, and an offline gateway is a
        # gateway that comes back rather than one the head has deleted.
        assert body["ephemeral"] == false

        Req.Test.json(conn, %{"preAuthKey" => %{"id" => "14", "key" => "hskey-auth-machine"}})
      end)

      assert {:ok, %{id: "14"}} = Client.create_preauth_key(ephemeral: false)
    end

    test "a caller that does not say which kind of node it is minting for is refused" do
      # No default, deliberately. A silent `ephemeral: true` is how the head
      # came to delete a gateway that had merely been offline for half an hour.
      Req.Test.stub(Client, fn conn -> Req.Test.json(conn, %{}) end)

      assert_raise KeyError, fn -> Client.create_preauth_key() end
      assert_raise KeyError, fn -> Client.create_preauth_key(ttl_seconds: 60) end
    end

    test "a caller may shorten the window, and nothing else about the key" do
      Req.Test.stub(Client, fn conn ->
        {body, conn} = body_of(conn)

        assert {:ok, expiry, _offset} = DateTime.from_iso8601(body["expiration"])
        assert_in_delta DateTime.diff(expiry, DateTime.utc_now()), 60, 5
        assert body["ephemeral"] == true
        assert body["reusable"] == false

        Req.Test.json(conn, %{"preAuthKey" => %{"id" => "8", "key" => "hskey-auth-short"}})
      end)

      assert {:ok, %{id: "8"}} = Client.create_preauth_key(ephemeral: true, ttl_seconds: 60)
    end

    test "a caller may name the instant instead of the window" do
      expires_at = DateTime.add(DateTime.utc_now(), 137, :second)

      Req.Test.stub(Client, fn conn ->
        {body, conn} = body_of(conn)

        # The same instant, not a window recomputed from a second clock read:
        # what the caller writes down and what the head is told are one value.
        assert body["expiration"] == DateTime.to_iso8601(expires_at)

        Req.Test.json(conn, %{"preAuthKey" => %{"id" => "9", "key" => "hskey-auth-instant"}})
      end)

      assert {:ok, %{id: "9"}} =
               Client.create_preauth_key(ephemeral: true, expires_at: expires_at)
    end

    test "the head's own expiry comes back when it names one" do
      head_expiry = DateTime.add(DateTime.utc_now(), 60, :second)

      Req.Test.stub(Client, fn conn ->
        Req.Test.json(conn, %{
          "preAuthKey" => %{
            "id" => "10",
            "key" => "hskey-auth-expiring",
            "expiration" => DateTime.to_iso8601(head_expiry)
          }
        })
      end)

      assert {:ok, %{expiration: expiration}} = Client.create_preauth_key(ephemeral: true)
      assert DateTime.compare(expiration, head_expiry) == :eq
    end

    test "an expiry the head spelled in a way we cannot read is no expiry at all" do
      Req.Test.stub(Client, fn conn ->
        Req.Test.json(conn, %{
          "preAuthKey" => %{"id" => "11", "key" => "hskey-auth-x", "expiration" => "soon"}
        })
      end)

      assert {:ok, %{expiration: nil}} = Client.create_preauth_key(ephemeral: true)
    end

    test "a 200 that carries no key is a refusal, not a success" do
      Req.Test.stub(Client, fn conn -> Req.Test.json(conn, %{}) end)

      assert {:error, {:head, 200, {:unexpected_body, []}}} =
               Client.create_preauth_key(ephemeral: true)
    end

    test "a 2xx we cannot read gives up its shape and never its contents" do
      Req.Test.stub(Client, fn conn ->
        Req.Test.json(conn, %{
          "preAuthKey" => %{"id" => "12", "secret" => "hskey-auth-leaked"},
          "warning" => "hskey-auth-leaked"
        })
      end)

      assert {:error, {:head, 200, {:unexpected_body, keys}}} =
               Client.create_preauth_key(ephemeral: true)

      # One level of key NAMES, which is what an operator needs to see that the
      # head renamed `key` to `secret`. Nothing that could be a key itself.
      assert keys == ["preAuthKey.id", "preAuthKey.secret", "warning"]
      refute inspect(keys) =~ "hskey-auth-leaked"
    end

    test "the head's own refusal comes back with its status and body" do
      Req.Test.stub(Client, fn conn ->
        conn
        |> Plug.Conn.put_status(403)
        |> Req.Test.json(%{"message" => "unauthorized"})
      end)

      assert {:error, {:head, 403, %{"message" => "unauthorized"}}} =
               Client.create_preauth_key(ephemeral: true)
    end

    test "a head that never answered is unreachable" do
      Req.Test.stub(Client, fn conn -> Req.Test.transport_error(conn, :econnrefused) end)

      assert {:error, :head_unreachable} = Client.create_preauth_key(ephemeral: true)
    end
  end

  describe "delete_preauth_key/1" do
    test "DELETEs by id, which the fork takes as a query parameter" do
      Req.Test.stub(Client, fn conn ->
        assert conn.method == "DELETE"
        assert conn.request_path == "/api/v1/preauthkey"
        assert conn.query_string == "id=7"
        assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer hs-key"]

        Req.Test.json(conn, %{})
      end)

      assert :ok = Client.delete_preauth_key("7")
    end

    test "a key the head has already forgotten is the state the caller wanted" do
      Req.Test.stub(Client, fn conn ->
        conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{"message" => "not found"})
      end)

      assert :ok = Client.delete_preauth_key("7")
    end
  end

  describe "delete_node/1" do
    test "DELETEs the node by head node id" do
      Req.Test.stub(Client, fn conn ->
        assert conn.method == "DELETE"
        assert conn.request_path == "/api/v1/node/3"

        Req.Test.json(conn, %{})
      end)

      assert :ok = Client.delete_node("3")
    end

    test "a node the head has already forgotten is the state the caller wanted" do
      Req.Test.stub(Client, fn conn ->
        conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{"message" => "not found"})
      end)

      assert :ok = Client.delete_node("3")
    end

    test "anything else is the head's refusal, verbatim" do
      Req.Test.stub(Client, fn conn ->
        conn |> Plug.Conn.put_status(500) |> Req.Test.json(%{"message" => "boom"})
      end)

      assert {:error, {:head, 500, %{"message" => "boom"}}} = Client.delete_node("3")
    end

    # `Sixnet.Overlay.Revocation` deletes the node on the head best-effort and
    # synchronously on the stop path, so it hands `delete_node/2` a short bound
    # (5 s) rather than the 30 s default — a slow-but-reachable head must not hold
    # a stop past master §4's SLA. Like `ping/1`'s bound this is not observable
    # through `Req.Test`, so this asserts only that the caller may set it.
    test "a caller may tighten the bound on the wait" do
      Req.Test.stub(Client, fn conn -> Req.Test.json(conn, %{}) end)

      assert :ok = Client.delete_node("3", receive_timeout: 5_000)
    end
  end

  describe "node/2" do
    test "GETs the node by head node id" do
      Req.Test.stub(Client, fn conn ->
        assert conn.method == "GET"
        assert conn.request_path == "/api/v1/node/3"
        assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer hs-key"]

        Req.Test.json(conn, %{"node" => %{"id" => "3"}})
      end)

      assert {:ok, :present} = Client.node("3")
    end

    # The reader that makes a revocation observable: the live-fire scenario
    # polls this until the head has forgotten the node it was told to delete.
    test "a node the head has forgotten is absent, not a refusal" do
      Req.Test.stub(Client, fn conn ->
        conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{"message" => "not found"})
      end)

      assert {:ok, :absent} = Client.node("3")
    end

    test "anything else is the head's refusal, verbatim" do
      Req.Test.stub(Client, fn conn ->
        conn |> Plug.Conn.put_status(500) |> Req.Test.json(%{"message" => "boom"})
      end)

      assert {:error, {:head, 500, %{"message" => "boom"}}} = Client.node("3")
    end

    test "an unreachable head is unreachable, not an absent node" do
      Req.Test.stub(Client, fn conn -> Req.Test.transport_error(conn, :econnrefused) end)

      assert {:error, :head_unreachable} = Client.node("3")
    end

    test "a caller may tighten the bound on the wait" do
      Req.Test.stub(Client, fn conn -> Req.Test.json(conn, %{"node" => %{"id" => "3"}}) end)

      assert {:ok, :present} = Client.node("3", receive_timeout: 250)
    end
  end

  describe "the policy pin" do
    # The client can only ever build a URL under the configured base, so this
    # asserts the pin's own meaning rather than a path through the client: the
    # policy it hands `Sixnet.Net.request/3` admits that base and refuses
    # every other host, which is what stands in for the https rule a
    # `Net.Credential` would have enforced.
    test "the head's bearer cannot be spent anywhere but the configured base" do
      base_url = Application.get_env(:sixnet, Sixnet.Overlay.Head)[:base_url]
      policy = %Net.Policy{allowed_urls: [base_url]}

      assert {:ok, %Req.Response{}} =
               Net.request(
                 policy,
                 nil,
                 Req.new(
                   url: base_url <> "/api/v1/health",
                   plug: fn conn -> Req.Test.json(conn, %{}) end
                 )
               )

      assert {:error, %Net.RefusedError{}} =
               Net.request(
                 policy,
                 nil,
                 Req.new(
                   url: "http://elsewhere.test/api/v1/health",
                   plug: fn conn -> Req.Test.json(conn, %{}) end
                 )
               )
    end
  end

  describe "ping/0" do
    test "GETs the authenticated health route" do
      Req.Test.stub(Client, fn conn ->
        assert conn.method == "GET"
        assert conn.request_path == "/api/v1/health"
        assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer hs-key"]

        Req.Test.json(conn, %{"databaseConnectivity" => true})
      end)

      assert :ok = Client.ping()
    end

    # Req waits for a response forever by default, and two of these calls are
    # made with the head's own registration transaction open behind them. The
    # bound is not observable through `Req.Test` — the stub never reaches a
    # socket — so this asserts only that a caller may set it.
    test "a caller may tighten the bound on the wait" do
      Req.Test.stub(Client, fn conn -> Req.Test.json(conn, %{}) end)

      assert :ok = Client.ping(receive_timeout: 250)
    end

    test "an unreachable head is unreachable, not a refusal" do
      Req.Test.stub(Client, fn conn -> Req.Test.transport_error(conn, :econnrefused) end)

      assert {:error, :head_unreachable} = Client.ping()
    end
  end
end
