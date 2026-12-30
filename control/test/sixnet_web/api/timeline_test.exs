defmodule SixnetWeb.Api.TimelineTest do
  @moduledoc "What happened in a network, and one refused connection, as its tenant reads them."

  use SixnetWeb.ConnCase, async: true

  import Sixnet.OverlayFixtures
  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Credentials
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaims
  alias Sixnet.Overlay.NodeEvent
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.Nodes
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
      actor = Actor.system(:test, network_id: ctx.network)
      network = Repo.get!(Sixnet.Overlay.Network, ctx.network)

      for _device <- 1..9 do
        path = "#{ctx.base}/subjects/#{machine!(ctx.credential, ctx.network)}/enrollments"
        %{"enrollment" => material} = call!(ctx.credential, :post, path, 201)
        node = Repo.get!(Node, register!(material).id)
        {:ok, _place} = Overlay.grant_address(actor, node, network)
      end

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

    test "says which device each event is about, and what it is called", ctx do
      person = member!(ctx.credential, ctx.network)
      laptop = node!(ctx.network, %{user_id: person})
      for node <- [laptop, ctx.node], do: node_credential!(node)
      service = service!(ctx.credential, ctx.network, laptop, 8080)

      %{"id" => path} =
        call!(ctx.credential, :post, "#{ctx.base}/reach", 201, %{
          node_id: ctx.node,
          service_id: service,
          expires_at: in_an_hour()
        })

      call!(ctx.credential, :put, "#{ctx.base}/exit/allowed-hosts", 200, %{hosts: ["example.com"]})

      call!(ctx.credential, :put, "#{ctx.base}/policy", 200, %{policy: "{}"})

      named = fn ->
        %{"nodes" => nodes} = call!(ctx.credential, :get, "#{ctx.base}/nodes", 200)
        Map.new(nodes, &{&1["node_id"], &1["name"]})
      end

      names = named.()

      place = fn node ->
        Repo.get_by!(NodeGrant, node_id: node, organization_id: ctx.network).id
      end

      expected = %{
        {"node", laptop} => laptop,
        {"node", ctx.node} => ctx.node,
        {"node_grant", place.(laptop)} => laptop,
        {"node_grant", place.(ctx.node)} => ctx.node,
        {"node_grant", place.(ctx.gateway.id)} => ctx.gateway.id,
        {"node_service", service} => laptop,
        # The device it leads to, and not the one it is from.
        {"reach_grant", path} => laptop
      }

      told = fn ->
        for %{"subject" => subject} <- read(ctx, "limit=200")["events"], into: %{} do
          assert Enum.sort(Map.keys(subject)) == ~w(id kind name node_id)
          {{subject["kind"], subject["id"]}, {subject["node_id"], subject["name"]}}
        end
      end

      subjects = told.()

      for {subject, node} <- expected do
        assert subjects[subject] == {node, Map.fetch!(names, node)}, inspect(subject)
      end

      assert subjects[{"organization", ctx.network}] == {nil, "Network"}

      # Still so of a device the tenant has let go of since.
      call!(ctx.credential, :delete, "/nodes/#{laptop}", 200)
      refute Map.has_key?(named.(), laptop)
      subjects = told.()

      for {subject, ^laptop} <- expected do
        assert subjects[subject] == {laptop, Map.fetch!(names, laptop)}, inspect(subject)
      end
    end

    test "names an enrolment by its label until a device has joined with it", ctx do
      person = member!(ctx.credential, ctx.network)
      path = "#{ctx.base}/members/#{person}/enrollments"

      %{"enrollment" => for_person} =
        call!(ctx.credential, :post, path, 201, %{label: "Ada's laptop"})

      box = machine!(ctx.credential, ctx.network)
      path = "#{ctx.base}/subjects/#{box}/enrollments"
      %{"enrollment" => for_box} = call!(ctx.credential, :post, path, 201)

      # No call of this API enrols a runtime.
      runtime = UUIDv7.generate()
      body = %{kind: "runtime", label: "run one"}
      call!(ctx.credential, :put, "#{ctx.base}/subjects/#{runtime}", 200, body)
      actor = Actor.system(:test, network_id: ctx.network)
      %{id: run} = enrollment_fixture(actor, case_runtime_id: runtime, state: :issued)
      for_run = %{"enrollment_id" => run}

      told = fn material ->
        for %{"subject" => %{"kind" => "enrollment"} = subject} <-
              read(ctx, "limit=200")["events"],
            subject["id"] == material["enrollment_id"],
            uniq: true,
            do: {subject["node_id"], subject["name"]}
      end

      assert told.(for_person) == [{nil, "Ada's laptop"}]
      assert told.(for_box) == [{nil, "box"}]
      assert told.(for_run) == [{nil, "run one"}]

      %{id: laptop} = register!(for_person)
      name = NodeClaims.names_in([laptop], ctx.network)[laptop]
      assert told.(for_person) == [{laptop, name}]
      assert told.(for_box) == [{nil, "box"}]
    end

    # Each tenant has a name of its own for a device they both have.
    test "gives a device the name this tenant has for it", ctx do
      other = credential!()
      theirs = network!(other)
      person = member!(ctx.credential, ctx.network)
      laptop = node!(ctx.network, %{user_id: person})

      # Another tenant's person has it too, and a place for it there.
      place_gateway!(other, theirs)
      actor = Actor.system(:test, network_id: theirs)
      attrs = %{user_id: member!(other, theirs), name: "their word for it"}
      {:ok, node} = Nodes.claim(actor, Repo.get!(Node, laptop), attrs)

      {:ok, _place} =
        Overlay.grant_address(actor, node, Repo.get!(Sixnet.Overlay.Network, theirs))

      ours = NodeClaims.names_in([laptop], ctx.network)[laptop]
      refute ours == "their word for it"

      for {credential, network, name} <- [
            {ctx.credential, ctx.network, ours},
            {other, theirs, "their word for it"}
          ] do
        %{"events" => events} = call!(credential, :get, "/networks/#{network}/timeline", 200)
        about = for %{"subject" => %{"node_id" => ^laptop} = subject} <- events, do: subject
        assert Enum.any?(about, &(&1["kind"] == "node_grant"))
        assert Enum.uniq_by(about, & &1["name"]) |> Enum.map(& &1["name"]) == [name]
      end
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
