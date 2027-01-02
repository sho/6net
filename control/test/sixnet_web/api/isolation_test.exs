defmodule SixnetWeb.Api.IsolationTest do
  @moduledoc """
  One tenant and another's records, on every control API route.

  The routes are read from the router, so one added later is tested here
  before anybody remembers to.
  """

  use SixnetWeb.ConnCase, async: true

  import Sixnet.OverlayFixtures
  import SixnetWeb.ApiHelpers

  alias Sixnet.Events.Event
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Repo

  # Every one that names a record in its path. `GET /events` and
  # `GET /node-settings` name none and `GET /resolve` an address: they are
  # `SixnetWeb.Api.EventsTest`'s, `SixnetWeb.Api.NodeSettingsTest`'s and
  # `SixnetWeb.Api.NodeLookupTest`'s. `GET /service-kinds` names none either,
  # and a `PUT` of a kind's name defines the caller's own kind of that name,
  # whoever else has one: both are `SixnetWeb.Api.ServiceKindsTest`'s. Reading
  # and retiring a kind by its name are here.
  @routes for %{path: "/api/v1" <> path, verb: verb} <- SixnetWeb.Router.__routes__(),
              path not in ["/events", "/node-settings", "/resolve", "/service-kinds"],
              {verb, path} != {:put, "/service-kinds/:name"},
              do: {verb, path}

  # Enough for each route to get past its own checks to the record.
  @body %{
    name: "taken",
    slug: "taken",
    kind: "api",
    label: "taken",
    reach: "this_machine",
    hosts: ["taken.example.com"],
    policy: "{}",
    tags: [],
    consumer_slug: "taken",
    token: "6nl_taken"
  }

  setup do
    platform!()
    owner = credential!()
    network = network!(owner)
    place_gateway!(owner, network)
    person = member!(owner, network)
    machine = machine!(owner, network)
    node = node!(network, %{machine_id: machine})
    from = machine_node!(owner, network)
    service = service!(owner, network, node, 8443, "egress")
    site = site_computer!(owner, network)

    %{"id" => reach} =
      call!(owner, :post, "/networks/#{network}/reach", 201, %{
        node_id: from,
        service_id: service,
        expires_at: in_an_hour()
      })

    place = fn node ->
      NodeGrant
      |> Repo.get_by!(node_id: node, organization_id: network)
      |> Repo.preload(:organization)
    end

    refusal = reach_refusal_fixture(Repo.get!(Node, node), place.(from), place.(node))

    peer_network = network!(owner)
    peer_slug = Repo.get!(Sixnet.Overlay.Network, peer_network).slug

    %{"link" => %{"id" => link_id}} =
      call!(owner, :post, "/networks/#{network}/links", 201, %{consumer_slug: peer_slug})

    call!(owner, :put, "/service-kinds/printer", 200, %{reach: "open"})

    # It asks for approval, with a person's device that waits and one that was
    # taken out: there is a setting to leave as it is, and two lists to keep.
    call!(owner, :put, "/networks/#{network}/device-approval", 200)
    enrol = "/networks/#{network}/members/#{person}/enrollments"
    %{"enrollment" => material} = call!(owner, :post, enrol, 201, %{label: "laptop"})
    %{id: laptop} = register!(material)
    phone = node!(network, %{user_id: person})
    out = "/networks/#{network}/nodes/#{phone}/place"
    call!(owner, :delete, out, 200, %{enrollment_id: nil}, acting(person))

    assert %{"waiting" => [%{"node_id" => ^laptop}]} =
             call!(owner, :get, "/networks/#{network}/waiting", 200)

    assert %{"removed" => [%{"node_id" => ^phone}]} =
             call!(owner, :get, "/networks/#{network}/removed", 200)

    stranger = credential!()
    own_network = network!(stranger)
    place_gateway!(stranger, own_network)

    %{
      owner: owner,
      stranger: stranger,
      own_network: own_network,
      own_person: member!(stranger, own_network),
      own_node: machine_node!(stranger, own_network),
      ids: %{
        "network_id" => network,
        "person_id" => person,
        "subject_id" => machine,
        "computer_id" => site.computer,
        "node_id" => node,
        "service_id" => service,
        "reach_id" => reach,
        "refusal_id" => refusal.id,
        "enrollment_id" => site.enrollment.id,
        "link_id" => link_id,
        "port" => "9000",
        "name" => "printer"
      }
    }
  end

  defp fill(template, ids), do: Regex.replace(~r/:(\w+)/, template, fn _, name -> ids[name] end)

  defp body(route, ids) do
    body =
      Map.merge(@body, %{
        node_id: ids["node_id"],
        service_id: ids["service_id"],
        expires_at: in_an_hour()
      })

    if route == "/networks/:network_id/subjects/:subject_id",
      do: %{body | kind: "machine"},
      else: body
  end

  # Everything the owner can read of its network, and what the feed holds.
  defp seen_by_owner(ctx) do
    reads =
      for path <- ["" | ~w(/nodes /waiting /removed /services /reach /exits /map)] do
        call!(ctx.owner, :get, "/networks/#{ctx.ids["network_id"]}#{path}", 200)
      end

    {reads, call!(ctx.owner, :get, "/service-kinds", 200), Repo.aggregate(Event, :count)}
  end

  test "the routes are all here" do
    assert length(@routes) == 74

    assert Enum.all?(@routes, fn {_verb, path} ->
             path =~ ~r/\A\/(networks|people|nodes|enrollments|service-kinds)\/:/
           end)
  end

  test "another tenant's network answers as one that does not exist", ctx do
    before = seen_by_owner(ctx)

    for {verb, route} <- @routes do
      conn =
        call(
          ctx.stranger,
          verb,
          fill(route, ctx.ids),
          body(route, ctx.ids),
          acting(ctx.own_person)
        )

      assert {verb, route, conn.status, conn.resp_body} ==
               {verb, route, 404, ~s({"error":"not_found"})}
    end

    assert seen_by_owner(ctx) == before
  end

  test "another tenant's record is not in the caller's own network either", ctx do
    before = seen_by_owner(ctx)
    ids = %{ctx.ids | "network_id" => ctx.own_network}

    for {verb, route} <- @routes, route =~ ~r/network_id\/.*:/ do
      conn = call(ctx.stranger, verb, fill(route, ids), body(route, ids), acting(ctx.own_person))

      assert {verb, route, conn.status, conn.resp_body} ==
               {verb, route, 404, ~s({"error":"not_found"})}
    end

    assert seen_by_owner(ctx) == before
  end

  test "nor can one be named in a body or a query", ctx do
    base = "/networks/#{ctx.own_network}"
    %{"node_id" => node, "service_id" => service} = ctx.ids
    own_service = service!(ctx.stranger, ctx.own_network, ctx.own_node, 8080)
    before = seen_by_owner(ctx)

    for {node, service} <- [{node, own_service}, {ctx.own_node, service}, {node, service}] do
      body = %{node_id: node, service_id: service, expires_at: in_an_hour()}
      call!(ctx.stranger, :post, "#{base}/reach", 404, body)
    end

    # The same as for an id that is nobody's.
    for id <- [service, UUIDv7.generate()] do
      assert %{"error" => "service_not_selectable"} =
               call!(ctx.stranger, :put, "#{base}/exit", 409, %{service_id: id})
    end

    for id <- [node, UUIDv7.generate()] do
      query = URI.encode_query(%{from: ctx.own_node, to: id, port: 8443})

      assert %{"allowed" => false, "reason" => "not_in_network"} ==
               call!(ctx.stranger, :get, "#{base}/check?#{query}", 200)

      for query <- ["machine=#{id}", "machine=#{ctx.own_node}&peer=#{id}"],
          do: call!(ctx.stranger, :get, "#{base}/traffic?#{query}&window=1h&top=5", 404)
    end

    assert seen_by_owner(ctx) == before
  end
end
