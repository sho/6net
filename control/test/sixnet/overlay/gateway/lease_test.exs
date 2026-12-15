defmodule Sixnet.Overlay.Gateway.LeaseTest do
  @moduledoc """
  The app's one way onto the overlay (design §5): ask the gateway for a lease,
  dial what it hands back.

  Every assertion below is the wire contract the Go lease API is written
  against — the route, the body, the bearer, and one named refusal per status —
  so a rename on either side fails here rather than as a probe that quietly
  reports every node unreachable.

  `async: false`: one test removes the configured lease URL and others name
  what wakes a runtime, and both settings are installation-wide.
  """

  use Sixnet.DataCase, async: false

  import ExUnit.CaptureLog
  import Sixnet.OverlayFixtures

  alias Sixnet.Net
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Gateway
  alias Sixnet.Overlay.Gateway.Lease
  alias Sixnet.Overlay.Gateway.LeaseToken

  # The lease URL and the stub's NAME both come from `config/test.exs` and are
  # never written here, for the reason `Sixnet.Overlay.Head.ClientTest`
  # gives: the env is global while `Req.Test`'s ownership is per process, so a
  # name installed by a test is a name a neighbour can overwrite between the
  # write and the request.

  # A literal id and no fixture for the wire-contract tests: what the client
  # does with a service id is put it on the wire, and the gateway resolves it in
  # its own config document, so a real `node_services` row would prove nothing
  # those assertions claim. The one read the client now does — resolving the
  # node behind a service to wake a paused case sprite before dialling — is
  # best-effort: a literal id names no row, so the wake is a no-op and the wire
  # contract stands unchanged. The `describe "wake before dial"` block is the
  # one that gives the client a real service to resolve.
  @node_service_id "0198e0a1-1c2d-7a3b-9c4d-5e6f7a8b9c0d"
  @other_service_id "0198e0a1-1c2d-7a3b-9c4d-5e6f7a8b9c0e"

  defp body_of(conn) do
    {:ok, body, conn} = Plug.Conn.read_body(conn)
    {Jason.decode!(body), conn}
  end

  defp bearer(conn) do
    ["Bearer " <> token] = Plug.Conn.get_req_header(conn, "authorization")
    token
  end

  # The second and the service a bearer names, read off the wire rather than
  # off the clock and the call.
  defp payload_of(token) do
    [payload_base64, _mac] = String.split(token, ".", parts: 2)
    {:ok, payload} = Base.url_decode64(payload_base64, padding: false)
    ["lease", unix_ts, service_id] = String.split(payload, ":", parts: 3)
    {unix_ts, ""} = Integer.parse(unix_ts)
    %{minted_at: unix_ts, node_service_id: service_id}
  end

  defp refusing(status, body) do
    Req.Test.stub(Lease, fn conn ->
      conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)
    end)
  end

  describe "acquire/1" do
    test "POSTs the service id to /lease and returns the one-connection endpoint" do
      Req.Test.stub(Lease, fn conn ->
        assert conn.method == "POST"
        assert conn.request_path == "/lease"

        {body, conn} = body_of(conn)
        assert body == %{"node_service_id" => @node_service_id}

        Req.Test.json(conn, %{host: "172.18.0.9", port: 41_000, expires_in: 10})
      end)

      assert {:ok, %{host: "172.18.0.9", port: 41_000, expires_in: 10}} =
               Lease.acquire(@node_service_id)
    end

    test "the bearer is one this deployment minted, this second, for this service" do
      Req.Test.stub(Lease, fn conn ->
        token = bearer(conn)

        assert {:ok, :lease} = LeaseToken.verify(token, @node_service_id)

        # The bearer names the service the body names, and buys no other: the
        # client mints with the id it is about to send, which is the half of
        # the binding this side owns. The gateway owns the comparison.
        {body, conn} = body_of(conn)
        assert %{minted_at: minted_at, node_service_id: service_id} = payload_of(token)
        assert service_id == body["node_service_id"]
        assert {:error, :invalid_bearer} = LeaseToken.verify(token, @other_service_id)
        assert_in_delta minted_at, System.system_time(:second), 2

        Req.Test.json(conn, %{host: "172.18.0.9", port: 41_000, expires_in: 10})
      end)

      # Twice, because the bearer is minted per call and not once at boot: a
      # cached one would still verify on the first call and be a minute stale by
      # the hundredth. (Two calls inside one second mint the same BYTES — the
      # payload is the second — so sameness is not the thing to assert.)
      assert {:ok, _first} = Lease.acquire(@node_service_id)
      assert {:ok, _second} = Lease.acquire(@node_service_id)
    end

    test "a 403 is a service the gateway may not reach" do
      refusing(403, %{"error" => "not reachable"})

      assert {:error, :not_reachable} = Lease.acquire(@node_service_id)
    end

    test "a 404 is a service the gateway does not know" do
      refusing(404, %{"error" => "unknown service"})

      assert {:error, :unknown_service} = Lease.acquire(@node_service_id)
    end

    test "a 401 is the two containers disagreeing about the ingress secret" do
      refusing(401, %{"error" => "unauthorized"})

      assert {:error, :unauthorized} = Lease.acquire(@node_service_id)
    end

    test "a 503 is a gateway that does not hold a config document yet" do
      refusing(503, %{"error" => "no config document"})

      assert {:error, :gateway_not_ready} = Lease.acquire(@node_service_id)
    end

    test "a 429 is a gateway at capacity with all 64 lease slots in use" do
      refusing(429, %{"error" => "at capacity"})

      assert {:error, :gateway_at_capacity} = Lease.acquire(@node_service_id)
    end

    test "a 500 is a gateway that could not bind its lease listener" do
      refusing(500, %{"error" => "bind failed"})

      assert {:error, :gateway_error} = Lease.acquire(@node_service_id)
    end

    test "any other status is carried with its code rather than collapsed" do
      refusing(502, %{"error" => "boom"})

      assert {:error, {:gateway, 502}} = Lease.acquire(@node_service_id)
    end

    test "a 200 that does not name a host and a port is not a lease" do
      Req.Test.stub(Lease, fn conn -> Req.Test.json(conn, %{"host" => "172.18.0.9"}) end)

      assert {:error, :unreadable_lease} = Lease.acquire(@node_service_id)
    end

    test "a gateway that never answered is unavailable, and never raises" do
      Req.Test.stub(Lease, fn conn -> Req.Test.transport_error(conn, :econnrefused) end)

      assert {:error, :gateway_unavailable} = Lease.acquire(@node_service_id)
    end

    test "a deployment with no gateway lease URL has no lease, not a crash" do
      configured = Application.get_env(:sixnet, Gateway, [])
      on_exit(fn -> Application.put_env(:sixnet, Gateway, configured) end)

      Application.put_env(:sixnet, Gateway, Keyword.delete(configured, :lease_url))

      assert {:error, :gateway_not_configured} = Lease.acquire(@node_service_id)
    end

    test "a non-UUID node_service_id is refused, not raised on" do
      # Repo.get! would raise Ecto.Query.CastError on a non-UUID rather than
      # answering a refusal, so validate the id first.
      assert {:error, :invalid_node_service_id} = Lease.acquire("not-a-uuid")
      assert {:error, :invalid_node_service_id} = Lease.acquire("")
      assert {:error, :invalid_node_service_id} = Lease.acquire(nil)
    end
  end

  describe "the policy pin" do
    # The client can only ever build a URL under the configured lease base, so
    # this asserts the pin's own meaning rather than a path through the client:
    # the policy it hands `Sixnet.Net.request/3` admits that base and
    # refuses every other host. The one-net-door ratchet is what asserts the
    # request goes through the door at all.
    test "the lease bearer cannot be spent anywhere but the configured gateway" do
      lease_url = Application.get_env(:sixnet, Gateway)[:lease_url]
      policy = %Net.Policy{allowed_urls: [lease_url]}

      assert {:ok, %Req.Response{}} =
               Net.request(
                 policy,
                 nil,
                 Req.new(
                   url: lease_url <> "/lease",
                   plug: fn conn -> Req.Test.json(conn, %{}) end
                 )
               )

      assert {:error, %Net.RefusedError{}} =
               Net.request(
                 policy,
                 nil,
                 Req.new(
                   url: "http://elsewhere.test/lease",
                   plug: fn conn -> Req.Test.json(conn, %{}) end
                 )
               )
    end
  end

  describe "wake before dial" do
    # A case node's sandbox pauses ~90 s after its last activity and overlay
    # traffic does not wake it (spike finding, §16), so `acquire/1` touches the
    # runtime over the exec channel before the dial. Today's only caller is the
    # platform Probe, which leases gateway nodes (no `case_runtime_id`) — so in
    # practice this is a no-op until inbound/preview leasing of case nodes
    # arrives, and both shapes are proved here.
    #
    # The network does not know how a runtime is woken; the application names a
    # function in `:wake_runtime`. Here it tells the test it was called.
    defp wake_with(answer) do
      configured = Application.get_env(:sixnet, Overlay, [])
      on_exit(fn -> Application.put_env(:sixnet, Overlay, configured) end)

      Application.put_env(
        :sixnet,
        Overlay,
        Keyword.put(configured, :wake_runtime, {__MODULE__, :wake, [self(), answer]})
      )
    end

    def wake(name, test, answer) do
      send(test, {:woken, name})
      answer
    end

    defp lease_ok(conn),
      do: Req.Test.json(conn, %{host: "172.18.0.9", port: 41_000, expires_in: 10})

    defp service_for(node, scope) do
      {:ok, service} =
        Overlay.declare_service(scope, node, %{
          organization_id: scope.network_id,
          kind: :api,
          port: 443
        })

      service
    end

    test "a case-node service wakes its sprite before the lease is issued" do
      scope = overlay_scope_fixture()
      run = case_runtime_fixture(scope, %{sprite_name: "sprite-wake-me"})
      node = node_for_runtime_fixture(scope, run)
      service = service_for(node, scope)

      wake_with(:ok)

      # It is awake by the time the gateway is asked, and it is this runtime.
      Req.Test.stub(Lease, fn conn ->
        assert_received {:woken, "sprite-wake-me"}
        lease_ok(conn)
      end)

      assert {:ok, %{host: "172.18.0.9"}} = Lease.acquire(service.id)
    end

    test "a non-case-node service is not woken" do
      scope = overlay_scope_fixture()
      {node, _grant} = machine_node_fixture(scope)
      service = service_for(node, scope)

      wake_with(:ok)
      Req.Test.stub(Lease, &lease_ok/1)

      assert {:ok, %{host: "172.18.0.9"}} = Lease.acquire(service.id)
      refute_received {:woken, _name}
    end

    test "a wake that fails is logged and the lease proceeds anyway" do
      scope = overlay_scope_fixture()
      run = case_runtime_fixture(scope, %{sprite_name: "sprite-gone"})
      node = node_for_runtime_fixture(scope, run)
      service = service_for(node, scope)

      wake_with({:error, :not_found})
      Req.Test.stub(Lease, &lease_ok/1)

      log =
        capture_log(fn ->
          assert {:ok, %{host: "172.18.0.9"}} = Lease.acquire(service.id)
        end)

      assert_received {:woken, "sprite-gone"}
      assert log =~ "wake"
    end
  end
end
