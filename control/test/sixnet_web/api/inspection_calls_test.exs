defmodule SixnetWeb.Api.InspectionCallsTest do
  @moduledoc "What a tenant reads about its networks, and what of the gateway it does not."

  use SixnetWeb.ConnCase, async: true
  use Oban.Testing, repo: Sixnet.Repo

  import Sixnet.OverlayFixtures
  import SixnetWeb.ApiHelpers

  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodePresence
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Repo

  setup do
    gateway = platform!()
    credential = credential!()
    network = network!(credential)
    place_gateway!(credential, network)
    node = machine_node!(credential, network)

    %{
      credential: credential,
      network: network,
      base: "/networks/#{network}",
      gateway: gateway.node,
      node: node
    }
  end

  defp read(ctx, path, status \\ 200), do: call!(ctx.credential, :get, ctx.base <> path, status)

  test "one node", ctx do
    node = ctx.node
    assert %{"node_id" => ^node, "status" => "active"} = read(ctx, "/nodes/#{node}")
    assert read(ctx, "/nodes")["nodes"] |> Enum.any?(&(&1["node_id"] == node))
    read(ctx, "/nodes/#{UUIDv7.generate()}", 404)
    read(ctx, "/nodes/x", 404)
  end

  test "a node's documents, by revision, and never the gateway's", ctx do
    path = "/nodes/#{ctx.node}/world"
    assert %{"world" => nil, "config" => nil} = read(ctx, path)

    assert :ok = perform_job(RenderWorker, %{"node_id" => ctx.node})
    service!(ctx.credential, ctx.network, ctx.node, 8080)
    assert :ok = perform_job(RenderWorker, %{"node_id" => ctx.node})

    assert %{"world" => %{"revision" => latest}, "config" => %{"rendered" => config}} =
             read(ctx, path)

    assert [%{"port" => 8080}] = config["services"]
    assert latest > 1
    assert %{"world" => %{"revision" => 1}} = read(ctx, path <> "?revision=1")
    read(ctx, path <> "?revision=#{latest + 1}", 404)
    for revision <- ["0", "x", "99999999999"], do: read(ctx, path <> "?revision=#{revision}", 422)

    # It is in the network and has documents, which name every other network.
    assert :ok = perform_job(RenderWorker, %{"node_id" => ctx.gateway.id})
    read(ctx, "/nodes/#{ctx.gateway.id}", 200)
    read(ctx, "/nodes/#{ctx.gateway.id}/world", 404)
  end

  test "the map, without the gateway's own host", ctx do
    addresses = %{
      local_addresses: [%{interface: "eth0", address: "192.168.1.7", subnet: "192.168.1.0/24"}],
      network_report_version: 1
    }

    for id <- [ctx.gateway.id, ctx.node], do: presence_fixture(Repo.get!(Node, id), addresses)

    %{"machines" => machines, "connections" => connections} = read(ctx, "/map")
    by_id = Map.new(machines, &{&1["node_id"], &1})

    assert %{"state" => "reported", "addresses" => [%{"address" => "192.168.1.7"}]} =
             by_id[ctx.node]["local_network"]

    assert by_id[ctx.gateway.id]["role"] == "gateway"
    assert by_id[ctx.gateway.id]["local_network"] == nil
    assert Enum.any?(connections, &(&1["source"] == ctx.node))
  end

  test "health, without what counts other tenants", ctx do
    # Both are below the floor and have settings to fetch; one is the tenant's.
    for id <- [ctx.gateway.id, ctx.node] do
      presence_fixture(Repo.get!(Node, id), %{capver: 0})
      assert :ok = perform_job(RenderWorker, %{"node_id" => id})
    end

    # Last heard from before those were rendered.
    Repo.update_all(NodePresence, set: [last_seen_at: ~U[2026-01-01 00:00:00.000000Z]])
    health = read(ctx, "/health")

    assert %{"head" => %{"reachable" => reachable}, "stalled_enrollments" => 0} = health
    assert is_boolean(reachable)
    assert health["fan_out"] |> Map.keys() |> Enum.sort() == ["lag", "served_at"]
    assert Enum.map(health["below_capver_floor"], & &1["node_id"]) == [ctx.node]
    assert Enum.map(health["stale_config_revisions"], & &1["node_id"]) == [ctx.node]
  end

  test "traffic", ctx do
    assert %{"machine" => machine, "window" => "1h"} =
             read(ctx, "/traffic?machine=#{ctx.node}&window=1h&top=5")

    assert machine == ctx.node

    for {query, error} <- [
          {"window=1h&top=5", "machine_required"},
          {"machine=#{ctx.node}&window=nope&top=5", "invalid_window"},
          {"machine=#{ctx.node}&window=1h&top=0", "invalid_top"}
        ] do
      assert %{"error" => ^error} = read(ctx, "/traffic?" <> query, 422)
    end
  end

  test "whether one node may reach another, and why not", ctx do
    other = machine_node!(ctx.credential, ctx.network)
    check = &read(ctx, "/check?" <> URI.encode_query(%{from: other, to: ctx.node, port: &1}))

    assert %{"allowed" => false, "reason" => "no_grant"} = check.(8080)
    service = service!(ctx.credential, ctx.network, ctx.node, 8080)

    %{"id" => reach} =
      call!(ctx.credential, :post, ctx.base <> "/reach", 201, %{
        node_id: other,
        service_id: service,
        expires_at: in_an_hour()
      })

    assert %{
             "allowed" => true,
             "reach_grant_id" => ^reach,
             "basis" => "explicit",
             "service" => %{"id" => ^service}
           } = check.(8080)

    assert %{"allowed" => false, "reason" => "port_not_declared"} = check.(9090)

    for query <- ["", "from=#{other}&to=#{ctx.node}", "from=#{other}&to=#{ctx.node}&port=0"],
        do: read(ctx, "/check?" <> query, 422)
  end

  test "nothing may reach anything in a closed network, and the answer says that it is closed",
       ctx do
    other = machine_node!(ctx.credential, ctx.network)
    service = service!(ctx.credential, ctx.network, ctx.node, 8080)

    %{"id" => reach} =
      call!(ctx.credential, :post, ctx.base <> "/reach", 201, %{
        node_id: other,
        service_id: service,
        expires_at: in_an_hour()
      })

    check = &read(ctx, "/check?" <> URI.encode_query(%{from: other, to: ctx.node, port: &1}))

    # The paths the control API renders for the node the service is on.
    paths = fn ->
      assert :ok = perform_job(RenderWorker, %{"node_id" => ctx.node})
      read(ctx, "/nodes/#{ctx.node}/world")["world"]["rendered"]["filters"]
    end

    assert %{"allowed" => true, "reach_grant_id" => ^reach} = check.(8080)
    assert [_path | _] = paths.()

    call!(ctx.credential, :put, ctx.base <> "/closure", 200)
    assert paths.() == []
    assert check.(8080) == %{"allowed" => false, "reason" => "network_closed"}
    # Whatever it would have answered between two of the network's nodes.
    assert check.(9090) == %{"allowed" => false, "reason" => "network_closed"}

    # What it answered of a request it cannot read, or of an address that is
    # not the network's, it still answers.
    read(ctx, "/check?from=#{other}&to=#{ctx.node}&port=0", 422)
    read(ctx, "/check?from=#{other}&to=#{ctx.node}&port=8080&proto=nope", 422)

    assert %{"allowed" => false, "reason" => "not_in_network"} =
             read(ctx, "/check?from=#{other}&to=#{UUIDv7.generate()}&port=8080")

    call!(ctx.credential, :delete, ctx.base <> "/closure", 200)
    assert %{"allowed" => true, "reach_grant_id" => ^reach} = check.(8080)
    assert %{"allowed" => false, "reason" => "port_not_declared"} = check.(9090)
    assert [_path | _] = paths.()
  end
end
