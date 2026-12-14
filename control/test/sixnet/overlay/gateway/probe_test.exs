defmodule Sixnet.Overlay.Gateway.ProbeTest do
  @moduledoc """
  The one Phase-1 caller of a lease, and the reason the lease path is exercised
  rather than theoretical.

  Two halves are proved here. `probe/2` is the measurement: lease, dial, time
  it, and answer with a reading whatever happened — a refusal from the gateway
  and a socket that would not open are both readings, and neither is an
  exception. `due/1` is the scope: which services a pass is about, and in what
  order.

  The dials are at real sockets on loopback. A `Req.Test` stub stands in for
  the gateway because the lease is HTTP, but nothing about "did this endpoint
  accept a connection" can be honestly stubbed, so it is not.
  """

  use Sixnet.DataCase, async: true

  import Sixnet.OverlayFixtures

  alias Sixnet.Overlay
  alias Sixnet.Overlay.Gateway.Lease
  alias Sixnet.Overlay.Gateway.Probe
  alias Sixnet.Overlay.NodePresence
  alias Sixnet.Overlay.NodeService

  # A service id the gateway would resolve in its own config document. A
  # literal is honest for `probe/2`: it puts an id on the wire and dials what
  # comes back, and never reads a row.
  @node_service_id "0198e0a1-1c2d-7a3b-9c4d-5e6f7a8b9c0d"

  # RFC 5737 TEST-NET-1: routable nowhere, so a dial at it either hangs until
  # the budget expires or is refused by the local stack immediately. Both are
  # the same claim — the call comes back inside the budget it was given.
  @blackhole "192.0.2.1"

  defp service(id \\ @node_service_id), do: %NodeService{id: id}

  defp leasing(host, port) do
    Req.Test.stub(Lease, fn conn ->
      Req.Test.json(conn, %{host: host, port: port, expires_in: 10})
    end)
  end

  defp refusing(status) do
    Req.Test.stub(Lease, fn conn ->
      conn |> Plug.Conn.put_status(status) |> Req.Test.json(%{"error" => "no"})
    end)
  end

  # A socket that will accept, for the length of this test.
  defp listening do
    {:ok, socket} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false])
    {:ok, port} = :inet.port(socket)
    on_exit(fn -> :gen_tcp.close(socket) end)
    port
  end

  # A socket that accepts but then closes immediately without responding — this
  # is what the gateway's lease listener does when the onward overlay dial
  # fails, and the probe must detect it.
  defp accepting_but_closing do
    {:ok, socket} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false])
    {:ok, port} = :inet.port(socket)

    # Accept and immediately close in a background task
    Task.start(fn ->
      case :gen_tcp.accept(socket, 5_000) do
        {:ok, client} -> :gen_tcp.close(client)
        _ -> :ok
      end
    end)

    on_exit(fn -> :gen_tcp.close(socket) end)
    port
  end

  # A port nothing is listening on: bound, read, and given back.
  defp closed do
    {:ok, socket} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false])
    {:ok, port} = :inet.port(socket)
    :ok = :gen_tcp.close(socket)
    port
  end

  defp api_service(scope, node, port) do
    {:ok, service} =
      Overlay.declare_service(scope, node, %{
        organization_id: scope.network_id,
        kind: :api,
        port: port,
        destination: nil
      })

    service
  end

  defp approved_api_service(scope, node, port) do
    {:ok, service} = Overlay.approve_service(scope, api_service(scope, node, port), "ok")
    service
  end

  # A presence row, and the moment the mothership last measured that node —
  # `nil` for one it has never probed.
  defp presence(node, probed_at) do
    {:ok, _presence} = Overlay.record_presence(node, %{version: "0.1.0", addresses: []})

    if probed_at do
      Repo.update_all(
        from(presence in NodePresence, where: presence.node_id == ^node.id),
        set: [last_probe_at: probed_at, last_probe_ok: true]
      )
    end
  end

  describe "probe/2" do
    test "a leased endpoint that accepts is reachable, and the dial is timed" do
      leasing("127.0.0.1", listening())

      assert %{reachable: true, latency_ms: latency_ms} = Probe.probe(service())
      assert latency_ms >= 0
    end

    test "a socket that accepts but immediately closes is unreachable" do
      # The gateway's lease listener closes the socket if the onward overlay dial
      # fails. A successful TCP connect only proves the gateway BOUND its listener,
      # not that the far node answered — so the probe does a recv after connecting,
      # and an immediate close is detected as :closed rather than reachable.
      leasing("127.0.0.1", accepting_but_closing())

      assert %{reachable: false, reason: :closed} = Probe.probe(service())
    end

    test "a leased endpoint nothing is listening on is unreachable, with the socket's reason" do
      leasing("127.0.0.1", closed())

      assert %{reachable: false, reason: :econnrefused} = Probe.probe(service())
    end

    test "a lease the gateway refused is a reading, not a raise" do
      refusing(403)

      assert %{reachable: false, reason: :not_reachable} = Probe.probe(service())
    end

    test "a gateway holding no config document yet is a reading too" do
      refusing(503)

      assert %{reachable: false, reason: :gateway_not_ready} = Probe.probe(service())
    end

    test "a gateway that never answered is a reading and never raises" do
      Req.Test.stub(Lease, fn conn -> Req.Test.transport_error(conn, :econnrefused) end)

      assert %{reachable: false, reason: :gateway_unavailable} = Probe.probe(service())
    end

    test "the dial is bounded by the budget it was given" do
      leasing(@blackhole, 41_000)

      started = System.monotonic_time(:millisecond)
      assert %{reachable: false} = Probe.probe(service(), timeout_ms: 50)

      assert System.monotonic_time(:millisecond) - started < 1_000
    end
  end

  describe "due/1" do
    setup do
      stub_head!()

      scope = overlay_scope_fixture()
      gateway_fixture(scope)
      {node, _grant} = user_node_fixture(scope)

      %{scope: scope, node: node}
    end

    test "an approved api listener on an active node is due", ctx do
      service = approved_api_service(ctx.scope, ctx.node, 443)

      assert [%NodeService{id: id}] = Probe.due(10)
      assert id == service.id
    end

    test "a listener nobody has approved is not due", ctx do
      api_service(ctx.scope, ctx.node, 443)

      assert [] = Probe.due(10)
    end

    test "a withdrawn listener is not due", ctx do
      service = approved_api_service(ctx.scope, ctx.node, 443)
      {:ok, _service} = Overlay.remove_service(ctx.scope, service, "gone")

      assert [] = Probe.due(10)
    end

    test "a revoked node's listener is not due", ctx do
      approved_api_service(ctx.scope, ctx.node, 443)
      {:ok, _node} = Overlay.revoke_node(ctx.scope, ctx.node, network_of(ctx.scope), "stolen")

      assert [] = Probe.due(10)
    end

    test "the gateway's own listener is not what is being probed" do
      # `gateway_fixture/1` in setup approved a `gateway` service. The probe
      # measures whether a NODE answers over the overlay, and the node it
      # reaches every other one through is not a reading about the fleet.
      assert [] = Probe.due(10)
    end

    test "the node probed longest ago comes first, and one never probed before that", ctx do
      {second, _grant} = user_node_fixture(ctx.scope)
      {third, _grant} = user_node_fixture(ctx.scope)

      first_service = approved_api_service(ctx.scope, ctx.node, 443)
      second_service = approved_api_service(ctx.scope, second, 443)
      never_service = approved_api_service(ctx.scope, third, 443)

      presence(ctx.node, ~U[2026-08-29 10:00:00.000000Z])
      presence(second, ~U[2026-08-29 09:00:00.000000Z])
      presence(third, nil)

      assert [never_service.id, second_service.id, first_service.id] ==
               Enum.map(Probe.due(10), & &1.id)
    end

    test "a pass is bounded by the limit it is given", ctx do
      approved_api_service(ctx.scope, ctx.node, 443)
      {second, _grant} = user_node_fixture(ctx.scope)
      approved_api_service(ctx.scope, second, 443)

      assert length(Probe.due(1)) == 1
    end
  end
end
