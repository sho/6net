defmodule SixnetWeb.Api.TimelineTest do
  @moduledoc "What happened in a network, and one refused connection, as its tenant reads them."

  use SixnetWeb.ConnCase, async: true

  import Sixnet.OverlayFixtures
  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Credentials
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeEvent
  alias Sixnet.Overlay.NodeGrant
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
      node: node,
      gateway: gateway.node
    }
  end

  defp read(ctx, query \\ "", status \\ 200),
    do: call!(ctx.credential, :get, "#{ctx.base}/timeline?#{query}", status)

  describe "the timeline" do
    test "is what happened, newest first, a page at a time", ctx do
      person = member!(ctx.credential, ctx.network)

      for port <- 8001..8004 do
        path = "#{ctx.base}/nodes/#{ctx.node}/services/#{port}"
        headers = Map.put(acting(person), "x-sixnet-actor-display", "Ada")
        call!(ctx.credential, :put, path, 200, %{kind: "api"}, headers)
      end

      %{"events" => all} = read(ctx, "limit=200")
      times = Enum.map(all, & &1["at"])
      assert times == Enum.sort(times, :desc)

      assert %{
               "ledger" => "node_service_events",
               "type" => "declared",
               "subject" => %{"kind" => "node_service", "id" => _},
               "actor" => %{"kind" => "user", "display" => "Ada"}
             } = hd(all)

      for event <- all do
        assert Enum.sort(Map.keys(event)) ==
                 ~w(actor at causation_id correlation_id event_id ledger subject type)
      end

      %{"events" => first} = read(ctx, "limit=2")
      assert first == Enum.take(all, 2)
      before = List.last(first)["at"]
      %{"events" => next} = read(ctx, URI.encode_query(limit: 2, before: before))
      assert next == all |> Enum.drop(2) |> Enum.take(2)

      %{"events" => of_node} = read(ctx, "limit=200&node_id=#{ctx.node}")
      assert length(of_node) < length(all)
      assert of_node -- all == []
    end

    # A node's first two events are written at one instant. Which of two
    # such events comes first is not left to the database, or two reads of
    # the same events could tell them in two orders.
    test "tells the events of one instant in one order, the later written first", ctx do
      for _more <- 1..8, do: machine_node!(ctx.credential, ctx.network)
      %{"events" => all} = read(ctx, "limit=200")

      together =
        all
        |> Enum.filter(&(&1["ledger"] == "node_events"))
        |> Enum.chunk_by(&{&1["at"], &1["subject"]["id"]})
        |> Enum.filter(&match?([_, _ | _], &1))

      assert length(together) >= 9

      for events <- together do
        written = Enum.map(events, &Repo.get!(NodeEvent, &1["event_id"]).seq)
        assert written == Enum.sort(written, :desc), inspect(Enum.map(events, & &1["type"]))
      end
    end

    test "answers fifty when it is not told how many", ctx do
      for port <- 9001..9030, do: service!(ctx.credential, ctx.network, ctx.node, port)
      assert length(read(ctx)["events"]) == 50
    end

    test "refuses what it cannot read", ctx do
      for query <- ~w(limit=0 limit=201 limit=x limit=-1 limit[]=1 before=x before= before[]=1),
          do: assert(read(ctx, query, 422) == %{"error" => "invalid"})

      for id <- [ctx.gateway.id, UUIDv7.generate(), "x"], do: read(ctx, "node_id=#{id}", 404)
    end

    test "never tells what an operator did to the gateway", ctx do
      operator = Actor.new("admin", id: UUIDv7.generate(), display: "Operator", role: :manage)
      {_credential, hash} = Credentials.mint()
      gateway = Repo.get!(Node, ctx.gateway.id)
      {:ok, _node} = Overlay.issue_node_credential(operator, gateway, hash)

      network = Repo.get!(Sixnet.Overlay.Network, ctx.network)
      assert Enum.any?(Overlay.timeline(network, limit: 200), &(&1.actor.display == "Operator"))

      %{"events" => events} = read(ctx, "limit=200")
      refute Jason.encode!(events) =~ "Operator"
      refute Enum.any?(events, &(&1["subject"]["id"] == gateway.id))
      # Its address here is this network's own news.
      assert Enum.any?(events, &(&1["ledger"] == "node_grant_events"))
    end

    test "is of this network and of nobody else's", ctx do
      stranger = credential!()
      other = network!(stranger)
      place_gateway!(stranger, other)
      theirs = machine_node!(stranger, other)
      service = service!(stranger, other, theirs, 8080)

      second = network!(ctx.credential)
      mine = machine_node!(ctx.credential, second)

      text = Jason.encode!(read(ctx, "limit=200"))
      for id <- [theirs, service, other, second, mine], do: refute(text =~ id)
      call!(stranger, :get, "#{ctx.base}/timeline", 404)
    end
  end

  describe "one refusal" do
    setup ctx do
      [from, to] = for _ <- 1..2, do: machine_node!(ctx.credential, ctx.network)

      place = fn node ->
        NodeGrant
        |> Repo.get_by!(node_id: node, organization_id: ctx.network)
        |> Repo.preload(:organization)
      end

      refusal =
        reach_refusal_fixture(Repo.get!(Node, to), place.(from), place.(to), port: 9090, count: 3)

      Map.merge(ctx, %{
        from: from,
        to: to,
        place: place,
        refusal: refusal.id,
        person: member!(ctx.credential, ctx.network)
      })
    end

    defp refusal(ctx, status \\ 200, id \\ nil) do
      path = "#{ctx.base}/refusals/#{id || ctx.refusal}"
      call!(ctx.credential, :get, path, status, %{}, acting(ctx.person))
    end

    test "is the list's own entry, with what allowing it needs", ctx do
      %{"refusals" => [listed]} =
        call!(ctx.credential, :get, "#{ctx.base}/refusals", 200, %{}, acting(ctx.person))

      page = refusal(ctx)
      assert Map.take(page, Map.keys(listed)) == listed
      assert %{"source_node_id" => from, "destination_node_id" => to, "count" => 3} = page
      assert {from, to} == {ctx.from, ctx.to}

      assert Map.drop(page, Map.keys(listed)) == %{
               "same_owner" => false,
               "owner" => nil,
               "service" => nil,
               "withdrawn" => nil,
               "kinds" => page["kinds"],
               "proposed_kind" => "api",
               "open" => nil
             }

      assert "api" in page["kinds"]
    end

    test "says what listens there, what did, and what has opened it since", ctx do
      path = "#{ctx.base}/nodes/#{ctx.to}/services/9090"
      %{"id" => service} = call!(ctx.credential, :put, path, 200, %{kind: "api"})

      assert %{"service" => %{"kind" => "api", "state" => "declared"}, "open" => nil} =
               refusal(ctx)

      body = %{kind: "api", reach: "this_machine", expires_at: in_an_hour()}
      allow = "#{ctx.base}/refusals/#{ctx.refusal}/allow"
      call!(ctx.credential, :post, allow, 200, body, acting(ctx.person))

      assert %{"service" => %{"state" => "approved"}, "open" => %{"until" => until}} =
               refusal(ctx)

      assert {:ok, _at, 0} = DateTime.from_iso8601(until)

      call!(ctx.credential, :delete, "#{ctx.base}/services/#{service}", 200)

      assert %{"service" => nil, "withdrawn" => %{"kind" => "api"}, "kinds" => ["api"]} =
               refusal(ctx)
    end

    test "names the person whose machine it is", ctx do
      owner = member!(ctx.credential, ctx.network)
      laptop = node!(ctx.network, %{user_id: owner})
      place = ctx.place
      reporter = Repo.get!(Node, laptop)
      %{id: id} = reach_refusal_fixture(reporter, place.(ctx.from), place.(laptop), port: 9191)

      assert %{"owner" => %{"id" => ^owner, "name" => "Person"}, "same_owner" => false} =
               refusal(ctx, 200, id)
    end

    test "needs a person, and is not found elsewhere", ctx do
      path = "#{ctx.base}/refusals/#{ctx.refusal}"
      assert call!(ctx.credential, :get, path, 422) == %{"error" => "person_required"}

      for id <- [UUIDv7.generate(), "x"], do: refusal(ctx, 404, id)
      second = network!(ctx.credential)
      refusal(%{ctx | base: "/networks/#{second}"}, 404)

      stranger = credential!()
      person = member!(stranger, network!(stranger))
      call!(stranger, :get, path, 404, %{}, acting(person))

      call!(ctx.credential, :delete, "/nodes/#{ctx.to}", 200)
      assert refusal(ctx, 409) == %{"error" => "machine_gone"}
    end
  end
end
