defmodule Sixnet.Overlay.Gateway.ProbeWorkerTest do
  @moduledoc """
  The job that runs the probe, and the pass that finds the work for it.

  Two shapes, one worker. A job naming a `node_service_id` measures that one
  service and writes the reading onto the node's presence row; a job with no
  args is the cron pass, and queues one of the first kind per service
  `Sixnet.Overlay.Gateway.Probe.due/1` says is owed.

  What is asserted hardest is what the probe must NOT do: append. Reachability
  is a measurement and measurements are presence, never a ledger (design §3),
  so a pass that ran leaves `node_events` exactly as it found it.
  """

  use Sixnet.DataCase, async: true
  use Oban.Testing, repo: Sixnet.Repo

  import Sixnet.OverlayFixtures

  alias Sixnet.Overlay
  alias Sixnet.Overlay.Gateway.Lease
  alias Sixnet.Overlay.Gateway.ProbeWorker
  alias Sixnet.Overlay.NodeEvent
  alias Sixnet.Overlay.NodePresence
  alias Sixnet.Overlay.NodeServiceEvent

  setup do
    scope = overlay_scope_fixture()
    gateway_fixture(scope)
    {node, _grant} = user_node_fixture(scope)

    {:ok, service} =
      Overlay.declare_service(scope, node, %{
        organization_id: scope.network_id,
        kind: :api,
        port: 443,
        destination: nil
      })

    {:ok, service} = Overlay.approve_service(scope, service, "the node's own listener")

    %{scope: scope, node: node, service: service}
  end

  defp leasing_a_socket_that_accepts do
    {:ok, socket} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false])
    {:ok, port} = :inet.port(socket)
    on_exit(fn -> :gen_tcp.close(socket) end)

    Req.Test.stub(Lease, fn conn ->
      Req.Test.json(conn, %{host: "127.0.0.1", port: port, expires_in: 10})
    end)
  end

  defp refusing_the_lease do
    Req.Test.stub(Lease, fn conn ->
      conn |> Plug.Conn.put_status(403) |> Req.Test.json(%{"error" => "not reachable"})
    end)
  end

  defp presence_of(node), do: Repo.get_by!(NodePresence, node_id: node.id)

  defp heartbeat(node) do
    {:ok, presence} = Overlay.record_presence(node, %{version: "0.1.0", addresses: []})
    presence
  end

  describe "one service" do
    test "a node that answers is recorded reachable", ctx do
      heartbeat(ctx.node)
      leasing_a_socket_that_accepts()

      assert :ok = perform_job(ProbeWorker, %{"node_service_id" => ctx.service.id})

      presence = presence_of(ctx.node)
      assert presence.last_probe_ok == true
      refute is_nil(presence.last_probe_at)
    end

    test "a node the gateway would not lease is recorded unreachable", ctx do
      heartbeat(ctx.node)
      refusing_the_lease()

      assert :ok = perform_job(ProbeWorker, %{"node_service_id" => ctx.service.id})

      assert presence_of(ctx.node).last_probe_ok == false
    end

    test "a refusal is recorded, never raised past the worker", ctx do
      heartbeat(ctx.node)
      Req.Test.stub(Lease, fn conn -> Req.Test.transport_error(conn, :econnrefused) end)

      assert :ok = perform_job(ProbeWorker, %{"node_service_id" => ctx.service.id})

      assert presence_of(ctx.node).last_probe_ok == false
    end

    test "a node that has never spoken has no presence row, and that is not a failure", ctx do
      refusing_the_lease()

      assert :ok = perform_job(ProbeWorker, %{"node_service_id" => ctx.service.id})

      refute Repo.get_by(NodePresence, node_id: ctx.node.id)
    end

    test "a probe writes presence and appends nothing", ctx do
      heartbeat(ctx.node)
      leasing_a_socket_that_accepts()

      node_events = Repo.aggregate(NodeEvent, :count)
      service_events = Repo.aggregate(NodeServiceEvent, :count)

      assert :ok = perform_job(ProbeWorker, %{"node_service_id" => ctx.service.id})

      assert Repo.aggregate(NodeEvent, :count) == node_events
      assert Repo.aggregate(NodeServiceEvent, :count) == service_events
    end

    test "the heartbeat's own columns are left alone", ctx do
      before = heartbeat(ctx.node)
      leasing_a_socket_that_accepts()

      assert :ok = perform_job(ProbeWorker, %{"node_service_id" => ctx.service.id})

      presence = presence_of(ctx.node)
      assert presence.last_seen_at == before.last_seen_at
      assert presence.version == before.version
    end
  end

  describe "the pass" do
    test "queues one probe per service that is due", ctx do
      assert :ok = perform_job(ProbeWorker, %{})

      assert_enqueued(worker: ProbeWorker, args: %{node_service_id: ctx.service.id})
    end

    test "a fleet with nothing due queues nothing", ctx do
      {:ok, _service} = Overlay.remove_service(ctx.scope, ctx.service, "gone")

      assert :ok = perform_job(ProbeWorker, %{})

      refute_enqueued(worker: ProbeWorker, args: %{node_service_id: ctx.service.id})
    end
  end
end
