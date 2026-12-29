defmodule SixnetWeb.Api.RunnerDoorTest do
  @moduledoc """
  A computer runner's door on a tenant's own server: the server advertises it
  in its heartbeat, the tenant approves it, and the gateway alone reaches it.
  """

  use SixnetWeb.ConnCase, async: true
  use Oban.Testing, repo: Sixnet.Repo

  import Ecto.Query
  import ExUnit.CaptureLog
  import Sixnet.OverlayFixtures
  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeConfigRevision
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.NodeServiceEvent
  alias Sixnet.Overlay.ReachGrant
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Overlay.RunnerDoorWorker
  alias Sixnet.Overlay.Services
  alias Sixnet.Repo

  @port 7470
  @door %{version: "0.4.1", services: [%{kind: "vmrunner", port: @port}]}

  setup do
    %{node: gateway} = platform!()
    credential = credential!()
    network = network!(credential)
    place_gateway!(credential, network)
    node = machine_node!(credential, network)

    %{
      credential: credential,
      network: network,
      base: "/networks/#{network}",
      node: node,
      node_credential: node_credential!(node),
      gateway: gateway.id
    }
  end

  defp advertise(ctx, body \\ @door), do: beat(ctx.network, ctx.node, ctx.node_credential, body)

  defp doors(ctx),
    do: call!(ctx.credential, :get, "#{ctx.base}/services?kind=vmrunner", 200)["services"]

  defp events, do: Repo.aggregate(NodeServiceEvent, :count)

  defp live_paths(service) do
    Repo.all(
      from(r in ReachGrant,
        where: r.service_id == ^service and r.status == :active,
        select: {r.grantee_node_id, r.basis}
      )
    )
  end

  defp config(node) do
    assert :ok = perform_job(RenderWorker, %{"node_id" => node})

    Repo.one!(
      from(c in NodeConfigRevision,
        where: c.node_id == ^node,
        order_by: [desc: c.revision],
        limit: 1,
        select: c.rendered
      )
    )
  end

  test "is advertised, listed, approved, reached by the gateway alone, and leased", ctx do
    assert advertise(ctx).status == 204
    %{node: node, gateway: gateway} = ctx

    assert [%{"id" => id, "node_id" => ^node, "port" => @port, "state" => "declared"}] =
             doors(ctx)

    service = "#{ctx.base}/services/#{id}"

    # It carries nothing until the tenant says so.
    assert live_paths(id) == []
    call!(ctx.credential, :get, "#{service}/lease-request", 409)
    refute Enum.any?(config(node)["services"], &Map.has_key?(&1, "forwardable"))

    assert %{"state" => "approved"} = call!(ctx.credential, :put, "#{service}/approval", 200)
    assert [%{"state" => "approved"}] = doors(ctx)
    assert live_paths(id) == [{gateway, :platform_default}]

    # Nobody else is given a path, however it is asked for.
    from = machine_node!(ctx.credential, ctx.network)
    path = %{node_id: from, service_id: id}

    for body <- [
          Map.put(path, :expires_at, in_an_hour()),
          Map.merge(path, %{basis: "machine_operator", basis_ref: UUIDv7.generate()})
        ] do
      assert call!(ctx.credential, :post, "#{ctx.base}/reach", 409, body) ==
               %{"error" => "gateway_only"}
    end

    assert live_paths(id) == [{gateway, :platform_default}]

    assert %{"node_service_id" => ^id, "bearer" => _} =
             call!(ctx.credential, :get, "#{service}/lease-request", 200)

    # The connector may hand it to its socket, and the gateway may dial it.
    assert [%{"forwardable" => true, "kind" => "vmrunner"}] = config(node)["services"]
    assert Enum.any?(config(gateway)["leasable"], &(&1["id"] == id))
  end

  test "is not declared by asking, before it is advertised or after", ctx do
    path = "#{ctx.base}/nodes/#{ctx.node}/services/#{@port}"
    refused = %{"error" => "kind_not_allowed"}

    for _before_and_after <- 1..2 do
      before = events()

      for asked <- [%{}, %{approve: true}, %{rekind: true, approve: true}] do
        body = Map.put(asked, :kind, "vmrunner")
        assert call!(ctx.credential, :put, path, 422, body) == refused
      end

      assert events() == before
      assert advertise(ctx).status == 204
    end

    assert [%{"state" => "declared"}] = doors(ctx)
  end

  test "is advertised again on every beat and recorded once", ctx do
    assert advertise(ctx).status == 204
    [%{"id" => id}] = doors(ctx)
    call!(ctx.credential, :put, "#{ctx.base}/services/#{id}/approval", 200)
    before = events()

    for _beat <- 1..3, do: assert(advertise(ctx).status == 204)
    assert events() == before
    assert [%{"id" => ^id, "state" => "approved"}] = doors(ctx)

    # Removed, it comes back waiting, for the tenant to decide about again.
    call!(ctx.credential, :delete, "#{ctx.base}/services/#{id}", 200)
    assert live_paths(id) == []
    assert advertise(ctx).status == 204
    assert [%{"id" => ^id, "state" => "declared"}] = doors(ctx)
    assert live_paths(id) == []
  end

  test "is not opened by allowing what was refused at it", ctx do
    assert advertise(ctx).status == 204
    [%{"id" => id}] = doors(ctx)
    person = member!(ctx.credential, ctx.network)
    from = machine_node!(ctx.credential, ctx.network)

    place = fn node ->
      NodeGrant
      |> Repo.get_by!(node_id: node, organization_id: ctx.network)
      |> Repo.preload(:organization)
    end

    node = Repo.get!(Node, ctx.node)
    refusal = reach_refusal_fixture(node, place.(from), place.(ctx.node), port: @port)
    path = "#{ctx.base}/refusals/#{refusal.id}/allow"

    for {kind, status, error} <- [
          {"api", 409, "kind_mismatch"},
          {"vmrunner", 422, "kind_not_allowed"}
        ] do
      body = %{reach: "this_machine", kind: kind, expires_at: in_an_hour()}

      assert call!(ctx.credential, :post, path, status, body, acting(person)) ==
               %{"error" => error}
    end

    assert [%{"id" => ^id, "state" => "declared"}] = doors(ctx)
    assert live_paths(id) == []
  end

  test "is refused from a person's device and from a computer's guest", ctx do
    person = member!(ctx.credential, ctx.network)
    laptop = node!(ctx.network, %{user_id: person})
    %{node: %{id: guest}} = site_computer!(ctx.credential, ctx.network)

    for node <- [laptop, guest] do
      conn = beat(ctx.network, node, node_credential!(node), @door)
      assert conn.status == 422

      assert %{"error" => "kind_refused", "detail" => %{"kind" => "vmrunner"}} =
               Jason.decode!(conn.resp_body)
    end

    assert doors(ctx) == []
  end

  test "is nothing to another tenant", ctx do
    assert advertise(ctx).status == 204
    [%{"id" => id}] = doors(ctx)
    stranger = credential!()
    own = network!(stranger)

    for base <- [ctx.base, "/networks/#{own}"] do
      for {verb, path} <- [get: "", put: "/approval", delete: "", get: "/lease-request"],
          do: call!(stranger, verb, "#{base}/services/#{id}#{path}", 404)
    end

    assert %{"services" => []} =
             call!(stranger, :get, "/networks/#{own}/services?kind=vmrunner", 200)

    assert [%{"state" => "declared"}] = doors(ctx)
  end

  test "is the node's one approved runner's door, whatever else the node holds", ctx do
    # Another kind's service on the same node, approved before the door is.
    other = "#{ctx.base}/nodes/#{ctx.node}/services/8080"

    assert %{"state" => "approved"} =
             call!(ctx.credential, :put, other, 200, %{kind: "api", approve: true})

    assert Overlay.runner_door(ctx.node) == {:error, :no_runner_door}

    assert advertise(ctx).status == 204
    [%{"id" => id}] = doors(ctx)
    assert Overlay.runner_door(ctx.node) == {:error, :no_runner_door}

    call!(ctx.credential, :put, "#{ctx.base}/services/#{id}/approval", 200)

    assert {:ok, %NodeService{id: ^id, kind: :vmrunner, status: :approved}} =
             Overlay.runner_door(ctx.node)

    # No other node's, and none once it is removed.
    assert Overlay.runner_door(machine_node!(ctx.credential, ctx.network)) ==
             {:error, :no_runner_door}

    call!(ctx.credential, :delete, "#{ctx.base}/services/#{id}", 200)
    assert Overlay.runner_door(ctx.node) == {:error, :no_runner_door}
  end

  test "waits for a person among the organisation's waiting runner doors, and no other kind does",
       ctx do
    organization = Repo.get!(Network, ctx.network)
    actor = Actor.system(:test, network_id: ctx.network)
    waiting = fn -> Services.waiting_runner_doors(ctx.network) end

    # A service of another kind that waits is not a runner's door.
    other = "#{ctx.base}/nodes/#{ctx.node}/services/8080"
    assert %{"state" => "declared"} = call!(ctx.credential, :put, other, 200, %{kind: "api"})
    assert waiting.() == %{}

    assert advertise(ctx).status == 204
    [%{"id" => id}] = doors(ctx)
    assert waiting.() == %{id => %{registered: true, removed: nil}}
    assert Overlay.waiting_runner_doors(actor, organization) == {:ok, waiting.()}

    # Another tenant's organisation has none of it.
    assert Services.waiting_runner_doors(network!(credential!())) == %{}

    # Approved, it waits no longer. Removed by a person and advertised again,
    # it waits after that removal.
    call!(ctx.credential, :put, "#{ctx.base}/services/#{id}/approval", 200)
    assert waiting.() == %{}

    person = member!(ctx.credential, ctx.network)
    call!(ctx.credential, :delete, "#{ctx.base}/services/#{id}", 200, nil, acting(person))
    assert waiting.() == %{}
    assert advertise(ctx).status == 204

    assert %{
             ^id => %{
               registered: true,
               removed: %{at: %DateTime{}, by: %{id: ^person}, agent: false}
             }
           } =
             waiting.()

    assert map_size(waiting.()) == 1
  end

  test "is the tenant's runner, which the platform's configuration says nothing of", ctx do
    assert advertise(ctx).status == 204
    [%{"id" => id}] = doors(ctx)

    log = capture_log(fn -> assert :ok = perform_job(RunnerDoorWorker, %{}) end)
    refute log =~ id
    assert %NodeService{status: :declared} = Repo.get!(NodeService, id)
  end
end
