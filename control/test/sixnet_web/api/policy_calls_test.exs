defmodule SixnetWeb.Api.PolicyCallsTest do
  @moduledoc "Services, reach, refusals and the exit, over the control API."

  use SixnetWeb.ConnCase, async: true

  import Sixnet.OverlayFixtures
  import SixnetWeb.ApiHelpers

  alias Sixnet.Overlay.Gateway.LeaseToken
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeServiceEvent
  alias Sixnet.Overlay.ReachGrant
  alias Sixnet.Repo

  setup do
    gateway = platform!()
    credential = credential!()
    network = network!(credential)
    %{credential: credential, network: network, gateway: gateway, base: "/networks/#{network}"}
  end

  defp declare(ctx, node, port, body, status \\ 200) do
    call!(ctx.credential, :put, "#{ctx.base}/nodes/#{node}/services/#{port}", status, body)
  end

  describe "services" do
    setup ctx, do: %{node: machine_node!(ctx.credential, ctx.network)}

    test "declare, approve, list and remove", ctx do
      node = ctx.node

      assert %{
               "id" => id,
               "node_id" => ^node,
               "kind" => "db",
               "port" => 5432,
               "destination" => "10.0.0.5:5432",
               "state" => "declared",
               "approved_at" => nil
             } = declare(ctx, node, 5432, %{kind: "db", destination: "10.0.0.5:5432"})

      assert %{"id" => ^id, "state" => "approved", "approved_at" => at} =
               call!(ctx.credential, :put, "#{ctx.base}/services/#{id}/approval", 200)

      assert is_binary(at)
      other = service!(ctx.credential, ctx.network, node, 8080)

      listed = fn query ->
        ctx.credential
        |> call!(:get, "#{ctx.base}/services?#{query}", 200)
        |> Map.fetch!("services")
        |> Enum.map(& &1["id"])
        |> Enum.sort()
      end

      assert listed.("") == Enum.sort([id, other])
      assert listed.("kind=db") == [id]
      assert listed.("state=approved&node_id=#{node}") == Enum.sort([id, other])
      assert listed.("state=removed") == []
      assert listed.("kind=nonsense") == []

      assert %{"id" => ^id, "state" => "removed"} =
               call!(ctx.credential, :delete, "#{ctx.base}/services/#{id}", 200)

      assert listed.("state=removed") == [id]

      assert %{"state" => "removed"} =
               call!(ctx.credential, :get, "#{ctx.base}/services/#{id}", 200)
    end

    test "asking again for what is already so records nothing", ctx do
      id = service!(ctx.credential, ctx.network, ctx.node, 8080)
      events = fn -> Repo.aggregate(NodeServiceEvent, :count) end
      before = events.()

      assert %{"id" => ^id, "state" => "approved"} = declare(ctx, ctx.node, 8080, %{kind: "api"})

      assert %{"state" => "approved"} =
               call!(ctx.credential, :put, "#{ctx.base}/services/#{id}/approval", 200)

      assert events.() == before

      call!(ctx.credential, :delete, "#{ctx.base}/services/#{id}", 200)
      removed = events.()
      call!(ctx.credential, :delete, "#{ctx.base}/services/#{id}", 200)
      assert events.() == removed
    end

    test "a removed service is declared again on its port, and waits for approval again", ctx do
      id = service!(ctx.credential, ctx.network, ctx.node, 8080)
      call!(ctx.credential, :delete, "#{ctx.base}/services/#{id}", 200)

      assert %{"error" => "service_removed"} =
               call!(ctx.credential, :put, "#{ctx.base}/services/#{id}/approval", 409)

      assert %{"id" => ^id, "state" => "declared"} =
               declare(ctx, ctx.node, 8080, %{kind: "api"})
    end

    test "a port in use is never repurposed", ctx do
      declare(ctx, ctx.node, 5432, %{kind: "db", destination: "10.0.0.5:5432"})

      for body <- [%{kind: "api"}, %{kind: "db"}, %{kind: "db", destination: "10.0.0.6:5432"}] do
        assert %{"error" => "port_taken", "kind" => "db", "destination" => "10.0.0.5:5432"} =
                 declare(ctx, ctx.node, 5432, body, 409)
      end
    end

    test "what cannot be declared is refused", ctx do
      for {port, body} <- [
            {0, %{kind: "api"}},
            {65_536, %{kind: "api"}},
            {"http", %{kind: "api"}},
            {80, %{}},
            {80, %{kind: "nonsense"}},
            {80, %{kind: 7}},
            {80, %{kind: "api", destination: "10.0.0.5:80"}},
            {80, %{kind: "db", destination: "no-port"}},
            {80, %{kind: "db", destination: ["10.0.0.5:80"]}}
          ] do
        assert %{"error" => "invalid"} = declare(ctx, ctx.node, port, body, 422)
      end

      # The platform's own kinds, on a tenant's machine.
      for kind <- ["gateway", "vmrunner", "site_runtime"] do
        assert %{"error" => "kind_not_allowed"} = declare(ctx, ctx.node, 80, %{kind: kind}, 422)
      end

      call!(ctx.credential, :delete, "#{ctx.base}/nodes/#{ctx.node}", 200)

      assert %{"error" => "node_not_active"} =
               declare(ctx, ctx.node, 80, %{kind: "api"}, 409)
    end

    test "the gateway's service can be seen and not touched", ctx do
      place_gateway!(ctx.credential, ctx.network)

      assert %{"services" => [%{"id" => id}]} =
               call!(ctx.credential, :get, "#{ctx.base}/services?kind=gateway", 200)

      call!(ctx.credential, :get, "#{ctx.base}/services/#{id}", 200)
      call!(ctx.credential, :delete, "#{ctx.base}/services/#{id}", 404)
      call!(ctx.credential, :put, "#{ctx.base}/services/#{id}/approval", 404)
      call!(ctx.credential, :get, "#{ctx.base}/services/#{id}/lease-request", 404)
      declare(ctx, ctx.gateway.node.id, 9999, %{kind: "api"}, 404)

      assert %{"services" => [%{"state" => "approved"}]} =
               call!(ctx.credential, :get, "#{ctx.base}/services?kind=gateway", 200)
    end
  end

  describe "a lease request" do
    setup ctx do
      place_gateway!(ctx.credential, ctx.network)
      node = machine_node!(ctx.credential, ctx.network)
      %{node: node}
    end

    test "carries a bearer the gateway takes for this service alone", ctx do
      id = service!(ctx.credential, ctx.network, ctx.node, 8080)
      other = service!(ctx.credential, ctx.network, ctx.node, 8081)

      conn = call(ctx.credential, :get, "#{ctx.base}/services/#{id}/lease-request")

      assert %{
               "url" => "http://gateway.test/lease",
               "bearer" => bearer,
               "node_service_id" => ^id,
               "expires_in" => 60
             } = json_response(conn, 200)

      assert get_resp_header(conn, "cache-control") == ["no-store"]
      assert {:ok, :lease} = LeaseToken.verify(bearer, id)
      assert {:error, :invalid_bearer} = LeaseToken.verify(bearer, other)
    end

    test "is refused for a service the gateway has no live path to", ctx do
      path = &"#{ctx.base}/services/#{&1}/lease-request"
      %{"id" => id} = declare(ctx, ctx.node, 8080, %{kind: "api"})
      assert %{"error" => "not_leasable"} = call!(ctx.credential, :get, path.(id), 409)

      call!(ctx.credential, :put, "#{ctx.base}/services/#{id}/approval", 200)
      call!(ctx.credential, :get, path.(id), 200)

      call!(ctx.credential, :put, "#{ctx.base}/closure", 200)
      assert %{"error" => "network_closed"} = call!(ctx.credential, :get, path.(id), 409)
      call!(ctx.credential, :delete, "#{ctx.base}/closure", 200)

      call!(ctx.credential, :delete, "#{ctx.base}/services/#{id}", 200)
      assert %{"error" => "not_leasable"} = call!(ctx.credential, :get, path.(id), 409)
    end
  end

  describe "reach" do
    setup ctx do
      from = machine_node!(ctx.credential, ctx.network)
      to = machine_node!(ctx.credential, ctx.network)
      %{from: from, to: to, service: service!(ctx.credential, ctx.network, to, 8080)}
    end

    defp grant(ctx, status, overrides \\ %{}) do
      body =
        Map.merge(
          %{node_id: ctx.from, service_id: ctx.service, expires_at: in_an_hour()},
          overrides
        )

      call!(ctx.credential, :post, "#{ctx.base}/reach", status, body)
    end

    defp allowed?(ctx) do
      query = URI.encode_query(%{from: ctx.from, to: ctx.to, port: 8080})
      call!(ctx.credential, :get, "#{ctx.base}/check?#{query}", 200)["allowed"]
    end

    test "grant, list, revoke, and grant again", ctx do
      %{from: from, service: service} = ctx
      refute allowed?(ctx)

      assert %{
               "id" => id,
               "status" => "active",
               "basis" => "explicit",
               "grantee" => %{"node_id" => ^from},
               "service" => %{"id" => ^service, "port" => 8080}
             } = grant(ctx, 201)

      assert allowed?(ctx)

      assert %{"reach" => [%{"id" => ^id}]} =
               call!(ctx.credential, :get, "#{ctx.base}/reach?node_id=#{from}&status=active", 200)

      assert %{"reach" => []} =
               call!(ctx.credential, :get, "#{ctx.base}/reach?status=revoked", 200)

      assert %{"id" => ^id} = call!(ctx.credential, :get, "#{ctx.base}/reach/#{id}", 200)

      assert %{"status" => "revoked"} =
               call!(ctx.credential, :delete, "#{ctx.base}/reach/#{id}", 200)

      refute allowed?(ctx)

      # Revoking again, or expiring what is revoked, leaves it as it ended.
      assert %{"status" => "revoked"} =
               call!(ctx.credential, :delete, "#{ctx.base}/reach/#{id}", 200)

      assert %{"status" => "revoked"} =
               call!(ctx.credential, :put, "#{ctx.base}/reach/#{id}/expiry", 200)

      assert %{"id" => ^id, "status" => "active"} = grant(ctx, 201)
      assert allowed?(ctx)

      assert %{"status" => "expired"} =
               call!(ctx.credential, :put, "#{ctx.base}/reach/#{id}/expiry", 200)

      refute allowed?(ctx)
    end

    test "a path that already lasts as long is left, and a shorter one is extended", ctx do
      %{"id" => id, "expires_at" => first} = grant(ctx, 201)

      sooner = DateTime.utc_now() |> DateTime.add(60) |> DateTime.to_iso8601()
      assert %{"id" => ^id, "expires_at" => ^first} = grant(ctx, 200, %{expires_at: sooner})

      later = DateTime.utc_now() |> DateTime.add(7200) |> DateTime.to_iso8601()
      assert %{"id" => ^id, "expires_at" => extended} = grant(ctx, 201, %{expires_at: later})
      assert extended > first
    end

    test "what cannot be granted is refused", ctx do
      assert %{"error" => "expiry_required"} = grant(ctx, 422, %{expires_at: nil})

      for at <- ["tomorrow", 5, "2020-01-01T00:00:00Z"],
          do: assert(%{"error" => "invalid"} = grant(ctx, 422, %{expires_at: at}))

      grant(ctx, 404, %{node_id: UUIDv7.generate()})
      grant(ctx, 404, %{node_id: "x"})
      grant(ctx, 404, %{service_id: UUIDv7.generate()})

      # A service of another of the tenant's networks is not in this one.
      elsewhere = network!(ctx.credential)
      node = machine_node!(ctx.credential, elsewhere)
      grant(ctx, 404, %{service_id: service!(ctx.credential, elsewhere, node, 8080)})

      call!(ctx.credential, :delete, "#{ctx.base}/services/#{ctx.service}", 200)
      assert %{"error" => "service_removed"} = grant(ctx, 409)
    end

    test "the gateway's own paths cannot be ended", ctx do
      place_gateway!(ctx.credential, ctx.network)
      machine_node!(ctx.credential, ctx.network)

      assert %{"reach" => [%{"id" => id} | _]} =
               call!(ctx.credential, :get, "#{ctx.base}/reach?basis=platform_default", 200)

      assert %{"error" => "platform_path"} =
               call!(ctx.credential, :delete, "#{ctx.base}/reach/#{id}", 409)

      assert %{"error" => "platform_path"} =
               call!(ctx.credential, :put, "#{ctx.base}/reach/#{id}/expiry", 409)

      assert Repo.get!(ReachGrant, id).status == :active
    end
  end

  describe "refusals" do
    setup ctx do
      person = member!(ctx.credential, ctx.network)
      from = machine_node!(ctx.credential, ctx.network)
      to = machine_node!(ctx.credential, ctx.network)

      place = fn node ->
        NodeGrant
        |> Repo.get_by!(node_id: node, organization_id: ctx.network)
        |> Repo.preload(:organization)
      end

      refusal = reach_refusal_fixture(Repo.get!(Node, to), place.(from), place.(to))
      %{person: person, from: from, to: to, refusal: refusal.id}
    end

    defp refusals(ctx, person) do
      call!(ctx.credential, :get, "#{ctx.base}/refusals", 200, %{}, acting(person))["refusals"]
    end

    test "are listed, muted and unmuted for one person", ctx do
      %{person: person, refusal: id, from: from, to: to} = ctx
      other = member!(ctx.credential, ctx.network)

      assert [
               %{
                 "id" => ^id,
                 "source_node_id" => ^from,
                 "destination_node_id" => ^to,
                 "port" => 8080,
                 "reason" => "no_grant"
               }
             ] = refusals(ctx, person)

      mute = "#{ctx.base}/refusals/#{id}/mute"
      for _twice <- 1..2, do: call!(ctx.credential, :put, mute, 200, %{}, acting(person))
      assert refusals(ctx, person) == []
      assert [%{"id" => ^id}] = refusals(ctx, other)

      call!(ctx.credential, :delete, mute, 200, %{}, acting(person))
      assert [%{"id" => ^id}] = refusals(ctx, person)
    end

    test "allowing one opens the path it names", ctx do
      path = "#{ctx.base}/refusals/#{ctx.refusal}/allow"
      as_person = acting(ctx.person)
      body = %{reach: "this_machine", kind: "api", expires_at: in_an_hour()}

      assert %{"error" => "expiry_required"} =
               call!(ctx.credential, :post, path, 422, Map.delete(body, :expires_at), as_person)

      assert %{"error" => "not_same_owner"} =
               call!(
                 ctx.credential,
                 :post,
                 path,
                 409,
                 %{body | reach: "all_my_machines"},
                 as_person
               )

      assert %{"error" => "kind_not_allowed"} =
               call!(ctx.credential, :post, path, 422, %{body | kind: "db"}, as_person)

      assert %{"error" => "invalid"} =
               call!(ctx.credential, :post, path, 422, %{body | reach: "everyone"}, as_person)

      assert %{"opened" => "now", "service" => %{"state" => "approved", "port" => 8080}} =
               call!(ctx.credential, :post, path, 200, body, as_person)

      assert allowed?(ctx)
      assert refusals(ctx, ctx.person) == []
    end

    # A later release may turn a service into a kind of its own. The path an
    # Allow opened stands as a row, and reaches nothing: nobody reaches a kind
    # with no row. So the edge is listed again, its page says the port is
    # shut and offers nothing, and an Allow is refused with a word the route
    # already answers.
    test "into a port that holds a kind this release has no row for: listed, shut, and no Allow",
         ctx do
      path = "#{ctx.base}/refusals/#{ctx.refusal}"
      as_person = acting(ctx.person)
      body = %{reach: "this_machine", kind: "api", expires_at: in_an_hour()}

      assert %{"opened" => "now", "service" => %{"id" => service}} =
               call!(ctx.credential, :post, "#{path}/allow", 200, body, as_person)

      assert refusals(ctx, ctx.person) == []

      assert %{"open" => %{"until" => _at}, "kinds" => ["api"]} =
               call!(ctx.credential, :get, path, 200, %{}, as_person)

      declared = %{
        "node_id" => ctx.to,
        "organization_id" => ctx.network,
        "kind" => "printer",
        "port" => 8080,
        "destination" => nil,
        "desk_machine_id" => nil
      }

      {:ok, _appended, %{kind: "printer", status: :approved}} =
        Sixnet.Ledger.append_now_projected(
          Repo,
          NodeServiceEvent.ledger_spec(),
          service,
          Sixnet.Actor.system(:test, network_id: ctx.network),
          [%{kind: "declared", payload: declared}, %{kind: "approved", payload: %{}}],
          organization_id: ctx.network
        )

      refute allowed?(ctx)

      id = ctx.refusal
      assert [%{"id" => ^id, "can_allow" => false}] = refusals(ctx, ctx.person)

      assert %{
               "open" => nil,
               "kinds" => [],
               "proposed_kind" => nil,
               "can_allow" => false,
               "service" => %{"kind" => "printer", "state" => "approved"}
             } = call!(ctx.credential, :get, path, 200, %{}, as_person)

      assert %{"error" => "not_allowable"} =
               call!(ctx.credential, :post, "#{path}/allow", 409, body, as_person)

      refute allowed?(ctx)
    end

    test "need a person of this tenant as the actor", ctx do
      elsewhere = credential!()
      stranger = member!(elsewhere, network!(elsewhere))
      path = "#{ctx.base}/refusals"

      for headers <- [
            %{},
            acting("not-a-uuid"),
            acting(UUIDv7.generate()),
            acting(stranger),
            %{acting(ctx.person) | "x-sixnet-actor-kind" => "agent"}
          ] do
        for {method, path} <- [
              {:get, path},
              {:post, "#{path}/#{ctx.refusal}/allow"},
              {:put, "#{path}/#{ctx.refusal}/mute"},
              {:delete, "#{path}/#{ctx.refusal}/mute"}
            ] do
          assert %{"error" => "person_required"} =
                   call!(ctx.credential, method, path, 422, %{}, headers)
        end
      end
    end
  end

  describe "the exit" do
    test "is selected, given its hosts, and cleared", ctx do
      node = machine_node!(ctx.credential, ctx.network)
      id = service!(ctx.credential, ctx.network, node, 8443, "egress")

      assert %{
               "selected_service_id" => nil,
               "allowed_hosts" => [],
               "exits" => [%{"service_id" => ^id, "state" => "approved", "selected" => false}]
             } = call!(ctx.credential, :get, "#{ctx.base}/exits", 200)

      assert %{"selected_service_id" => ^id} =
               call!(ctx.credential, :put, "#{ctx.base}/exit", 200, %{service_id: id})

      hosts = %{hosts: ["API.example.com", "*.example.org", "api.example.com"]}

      assert %{"allowed_hosts" => ["api.example.com", "*.example.org"]} =
               call!(ctx.credential, :put, "#{ctx.base}/exit/allowed-hosts", 200, hosts)

      assert %{"selected_service_id" => ^id, "exits" => [%{"selected" => true}]} =
               call!(ctx.credential, :get, "#{ctx.base}/exits", 200)

      assert %{"selected_service_id" => nil, "allowed_hosts" => [_, _]} =
               call!(ctx.credential, :delete, "#{ctx.base}/exit", 200)
    end

    test "must be an approved exit in this network", ctx do
      node = machine_node!(ctx.credential, ctx.network)
      %{"id" => waiting} = declare(ctx, node, 8443, %{kind: "egress"})
      api = service!(ctx.credential, ctx.network, node, 8080)

      for id <- [waiting, api, UUIDv7.generate()] do
        assert %{"error" => "service_not_selectable"} =
                 call!(ctx.credential, :put, "#{ctx.base}/exit", 409, %{service_id: id})
      end

      # Clearing has its own call, so a body with no exit clears nothing.
      for body <- [%{}, %{service_id: nil}, %{service_id: 5}] do
        assert %{"error" => "invalid"} =
                 call!(ctx.credential, :put, "#{ctx.base}/exit", 422, body)
      end
    end

    test "a host that is no pattern fails the whole list", ctx do
      path = "#{ctx.base}/exit/allowed-hosts"
      call!(ctx.credential, :put, path, 200, %{hosts: ["a.example.com"]})

      assert %{"error" => "invalid_host"} =
               call!(ctx.credential, :put, path, 422, %{hosts: ["b.example.com", "https://x/y"]})

      for hosts <- [nil, "b.example.com", [1], %{}] do
        assert %{"error" => "invalid"} = call!(ctx.credential, :put, path, 422, %{hosts: hosts})
      end

      assert %{"allowed_hosts" => ["a.example.com"]} =
               call!(ctx.credential, :get, "#{ctx.base}/exits", 200)
    end
  end
end
