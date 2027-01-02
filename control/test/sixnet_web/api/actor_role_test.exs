defmodule SixnetWeb.Api.ActorRoleTest do
  @moduledoc """
  `x-sixnet-actor-role`: what a tenant says the actor of a call may do.

  Every route is tried as an actor that reads, and what each answers is
  written down here: refused, narrowed, or the same as without the header.
  The routes are read from the router, so one added later fails here until
  somebody has said which it is. A call that is not a `GET` needs no saying:
  it is refused.
  """

  use SixnetWeb.ConnCase, async: true

  import Sixnet.OverlayFixtures
  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Repo
  alias SixnetWeb.Api.Reply

  @reads %{"x-sixnet-actor-role" => "read"}
  @manages %{"x-sixnet-actor-role" => "manage"}

  # What changes nothing though it is not a `GET`.
  @readings [
    {:post, "/nodes/:node_id/verify-credential"},
    {:post, "/nodes/:node_id/verify-released"},
    {:post, "/networks/:network_id/policy/validate"}
  ]

  # A `GET` that is more than a reading.
  @more_than_a_reading [{:get, "/networks/:network_id/services/:service_id/lease-request"}]

  # Fewer refusals, and none that may be allowed. Tried on their own below.
  @narrowed [
    {:get, "/networks/:network_id/refusals"},
    {:get, "/networks/:network_id/refusals/:refusal_id"}
  ]

  # Goes on until the caller leaves: `SixnetWeb.Api.LiveTrafficTest`.
  @stream {:get, "/networks/:network_id/traffic/live"}

  # The rest, and what each is asked.
  @same %{
    {:get, "/networks/:network_id"} => "",
    {:get, "/networks/:network_id/subjects/:subject_id/presence"} => "",
    {:get, "/networks/:network_id/nodes"} => "",
    {:get, "/networks/:network_id/waiting"} => "",
    {:get, "/networks/:network_id/removed"} => "",
    {:get, "/networks/:network_id/nodes/:node_id"} => "",
    {:get, "/networks/:network_id/nodes/:node_id/world"} => "",
    {:get, "/networks/:network_id/services"} => "",
    {:get, "/networks/:network_id/services/:service_id"} => "",
    {:get, "/networks/:network_id/site-runtime"} => "",
    {:get, "/networks/:network_id/reach"} => "",
    {:get, "/networks/:network_id/reach/:reach_id"} => "",
    {:get, "/networks/:network_id/exits"} => "",
    {:get, "/networks/:network_id/policy"} => "",
    {:get, "/networks/:network_id/links"} => "",
    {:get, "/networks/:network_id/map"} => "",
    {:get, "/networks/:network_id/health"} => "",
    {:get, "/networks/:network_id/traffic"} => "?machine=:node_id&window=1h",
    {:get, "/networks/:network_id/timeline"} => "?limit=200",
    {:get, "/networks/:network_id/check"} => "?from=:node_id&to=:to&port=8080",
    {:get, "/people/:person_id/absences"} => "",
    {:get, "/node-settings"} => "",
    {:get, "/nodes/:node_id"} => "",
    {:get, "/enrollments/:enrollment_id"} => "",
    {:get, "/resolve"} => "?address=:address",
    {:get, "/events"} => "",
    {:get, "/service-kinds"} => "",
    {:get, "/service-kinds/:name"} => ""
  }

  @routes for %{path: "/api/v1" <> path, verb: verb} <- SixnetWeb.Router.__routes__(),
              do: {verb, path}
  @changing for {verb, _path} = route <- @routes, verb != :get, route not in @readings, do: route
  @refused @changing ++ @more_than_a_reading

  setup do
    platform!()
    credential = credential!()
    network = network!(credential)
    place_gateway!(credential, network)
    person = member!(credential, network)
    [from, to] = for _ <- 1..2, do: machine_node!(credential, network)
    service = service!(credential, network, to, 8080)
    site = site_computer!(credential, network)
    call!(credential, :put, "/networks/#{network}/site-runtime", 200)
    call!(credential, :put, "/service-kinds/printer", 200, %{reach: "open"})
    slug = Repo.get!(Network, network!(credential)).slug

    %{"link" => %{"id" => link}} =
      call!(credential, :post, "/networks/#{network}/links", 201, %{consumer_slug: slug})

    %{"id" => reach} =
      call!(credential, :post, "/networks/#{network}/reach", 201, %{
        node_id: from,
        service_id: service,
        expires_at: in_an_hour()
      })

    %{
      credential: credential,
      network: network,
      ids: %{
        "network_id" => network,
        "person_id" => person,
        "subject_id" => Repo.get!(Node, from).machine_id,
        "computer_id" => site.computer,
        "node_id" => from,
        "to" => to,
        "address" => address!(network, to),
        "service_id" => service,
        "reach_id" => reach,
        "refusal_id" => refusal!(network, from, to, 9090),
        "enrollment_id" => site.enrollment.id,
        "link_id" => link,
        "port" => "7000",
        "name" => "printer"
      }
    }
  end

  defp refusal!(network, from, to, port) do
    [from, to] =
      for node <- [from, to] do
        NodeGrant
        |> Repo.get_by!(node_id: node, organization_id: network)
        |> Repo.preload(:organization)
      end

    reach_refusal_fixture(Repo.get!(Node, to.node_id), from, to, port: port).id
  end

  defp fill(template, ids), do: Regex.replace(~r/:(\w+)/, template, fn _, name -> ids[name] end)

  defp as(ctx, role), do: Map.merge(acting(ctx.ids["person_id"]), role)

  # The statements `fun` sent that write.
  defp writes(fun) do
    test = self()
    handler = {__MODULE__, make_ref()}

    :telemetry.attach(
      handler,
      [:sixnet, :repo, :query],
      fn _event, _measured, %{query: query}, _config ->
        if self() == test and query =~ ~r/\b(insert into|update "|delete from)/i,
          do: send(test, {:wrote, query})
      end,
      nil
    )

    result = fun.()
    :telemetry.detach(handler)
    {result, Process.info(self(), :messages) |> elem(1) |> Enum.filter(&match?({:wrote, _}, &1))}
  end

  test "every route is one of those tried here" do
    tried = @refused ++ @readings ++ @narrowed ++ [@stream] ++ Map.keys(@same)
    assert Enum.sort(tried) == Enum.sort(@routes)
  end

  describe "an actor that reads" do
    for {verb, path} = route <- @refused do
      test "is refused #{verb} #{path}, and nothing is written", ctx do
        {verb, path} = unquote(Macro.escape(route))
        headers = Map.put(as(ctx, @reads), "idempotency-key", "one")

        {conn, wrote} =
          writes(fn -> call(ctx.credential, verb, fill(path, ctx.ids), %{}, headers) end)

        assert {conn.status, conn.resp_body} == {403, ~s({"error":"read_only"})}
        assert wrote == []
      end
    end

    for {verb, path} = route <- Map.keys(@same) do
      test "is answered #{verb} #{path} as one that manages is", ctx do
        {verb, path} = route = unquote(Macro.escape(route))
        path = fill(path <> Map.fetch!(@same, route), ctx.ids)
        ask = &call(ctx.credential, verb, path, %{}, &1)

        [absent, manages, reads] =
          for role <- [%{}, @manages, @reads], do: steady(ask.(as(ctx, role)))

        assert {200, _body} = absent
        assert manages == absent
        assert reads == absent
      end
    end

    test "may ask whether a policy is one, and whether a credential is a node's", ctx do
      path = "/networks/#{ctx.network}/policy/validate"
      body = %{policy: ~s({"grants": []})}
      assert %{"valid" => true} = call!(ctx.credential, :post, path, 200, body, as(ctx, @reads))

      node = ctx.ids["node_id"]
      body = %{credential: node_credential!(node)}
      path = "/nodes/#{node}/verify-credential"
      assert %{"ok" => true} = call!(ctx.credential, :post, path, 200, body, as(ctx, @reads))

      call!(ctx.credential, :delete, "/nodes/#{node}", 200)
      path = "/nodes/#{node}/verify-released"

      assert %{"released" => true} =
               call!(ctx.credential, :post, path, 200, body, as(ctx, @reads))
    end

    test "is refused by the role and not by who it is", ctx do
      # With no actor named it is the tenant itself that reads.
      path = "/networks/#{ctx.network}"
      body = %{name: "Renamed", slug: Repo.get!(Network, ctx.network).slug}
      assert %{"error" => "read_only"} = call!(ctx.credential, :put, path, 403, body, @reads)
      assert %{"name" => "Network"} = call!(ctx.credential, :get, path, 200, %{}, @reads)

      for role <- [@manages, %{}] do
        assert %{"name" => "Renamed"} =
                 call!(ctx.credential, :put, path, 200, body, as(ctx, role))
      end
    end

    test "is not given the answer kept for a key", ctx do
      path = "/networks/#{ctx.network}/members/#{ctx.ids["person_id"]}"
      key = %{"idempotency-key" => "one"}
      call!(ctx.credential, :put, path, 200, %{}, Map.merge(as(ctx, %{}), key))

      assert %{"error" => "read_only"} =
               call!(ctx.credential, :put, path, 403, %{}, Map.merge(as(ctx, @reads), key))
    end
  end

  # An answer without what `health` measures afresh each time it is asked.
  defp steady(conn) do
    case json_response(conn, conn.status) do
      %{"head" => head} = body ->
        {conn.status, %{body | "head" => Map.drop(head, ~w(checked_at latency_ms))}}

      body ->
        {conn.status, body}
    end
  end

  describe "the refusals" do
    # A laptop of the person's, one of somebody else's, and a server.
    setup ctx do
      %{credential: credential, network: network, ids: %{"person_id" => ada}} = ctx
      bob = member!(credential, network)
      [laptop, other] = for owner <- [ada, bob], do: node!(network, %{user_id: owner})
      server = ctx.ids["node_id"]

      Map.merge(ctx, %{
        ada: ada,
        bob: bob,
        out: refusal!(network, laptop, server, 7001),
        in: refusal!(network, server, laptop, 7002),
        others: refusal!(network, other, server, 7003)
      })
    end

    defp listed(ctx, person, role) do
      path = "/networks/#{ctx.network}/refusals"
      headers = Map.merge(acting(person), role)

      for edge <- call!(ctx.credential, :get, path, 200, %{}, headers)["refusals"],
          into: %{},
          do: {edge["id"], edge["can_allow"]}
    end

    test "are those of the person's own devices, for a reader, and none is theirs to allow",
         ctx do
      assert listed(ctx, ctx.ada, @reads) == %{ctx.out => false, ctx.in => false}
      assert listed(ctx, ctx.bob, @reads) == %{ctx.others => false}

      page = fn person, id, status ->
        path = "/networks/#{ctx.network}/refusals/#{id}"
        call!(ctx.credential, :get, path, status, %{}, Map.merge(acting(person), @reads))
      end

      for id <- [ctx.out, ctx.in] do
        assert %{"id" => ^id, "can_allow" => false} = page.(ctx.ada, id, 200)
        assert page.(ctx.bob, id, 404) == %{"error" => "not_found"}
      end
    end

    test "are the same without the header as for an actor that manages", ctx do
      every = Map.new([ctx.out, ctx.in, ctx.others, ctx.ids["refusal_id"]], &{&1, true})

      for person <- [ctx.ada, ctx.bob], role <- [%{}, @manages] do
        assert listed(ctx, person, role) == every

        for {id, true} <- every do
          path = "/networks/#{ctx.network}/refusals/#{id}"
          headers = Map.merge(acting(person), role)
          assert %{"can_allow" => true} = call!(ctx.credential, :get, path, 200, %{}, headers)
        end
      end
    end

    test "need a person, whatever the role", ctx do
      path = "/networks/#{ctx.network}/refusals"

      for role <- [%{}, @manages, @reads] do
        assert call!(ctx.credential, :get, path, 422, %{}, role) ==
                 %{"error" => "person_required"}
      end
    end
  end

  describe "any other role" do
    test "is refused, on a reading too, and is not taken for `manage`", ctx do
      path = "/networks/#{ctx.network}"
      body = %{name: "Renamed", slug: Repo.get!(Network, ctx.network).slug}

      for word <- [
            "",
            "Read",
            "MANAGE",
            " read",
            "read,manage",
            "admin",
            "owner",
            "nil",
            "read\xFF"
          ] do
        headers = as(ctx, %{"x-sixnet-actor-role" => word})

        for {verb, body} <- [get: %{}, put: body] do
          assert call!(ctx.credential, verb, path, 422, body, headers) ==
                   %{"error" => "invalid_actor_role"}
        end
      end

      assert %{"name" => "Network"} = call!(ctx.credential, :get, path, 200)
    end

    test "is what two headers are, though they agree", ctx do
      for {one, other} <- [{"read", "manage"}, {"manage", "read"}, {"manage", "manage"}] do
        conn =
          build_conn()
          |> put_req_header("authorization", "Bearer " <> ctx.credential)
          |> prepend_req_headers([
            {"x-sixnet-actor-role", one},
            {"x-sixnet-actor-role", other}
          ])
          |> get("/api/v1/networks/#{ctx.network}")

        assert json_response(conn, 422) == %{"error" => "invalid_actor_role"}
      end
    end

    test "is not looked at before the credential", ctx do
      path = "/networks/#{ctx.network}"

      for word <- ["read", "admin"] do
        assert call!("nobody", :get, path, 401, %{}, %{"x-sixnet-actor-role" => word}) ==
                 %{"error" => "unauthorized"}
      end
    end

    # Every route is behind `TenantAuth`, which gives an actor one of the two
    # roles. This is what the gate does should one ever not be.
    test "changes nothing where a connection comes to the gate with it" do
      gate = fn verb, action, role ->
        build_conn(verb, "/")
        |> put_private(:phoenix_action, action)
        |> assign(:actor, Actor.new("user", id: "ada", role: role))
        |> Reply.run([unkeyed: [:look], manage: [:open]], &ran/1)
      end

      for role <- [nil, :read, :admin, "manage"] do
        for {verb, action} <- [post: :make, put: :make, delete: :make, get: :open] do
          conn = gate.(verb, action, role)
          assert {conn.status, conn.resp_body} == {403, ~s({"error":"read_only"})}, inspect(role)
          refute_received :ran
        end

        for {verb, action} <- [post: :look, get: :look] do
          assert gate.(verb, action, role).status == 200
          assert_received :ran
        end
      end

      for {verb, action} <- [post: :make, put: :make, delete: :make, get: :open] do
        assert gate.(verb, action, :manage).status == 200
        assert_received :ran
      end
    end

    test "is not guessed for a connection that has no actor: its action is not run" do
      for verb <- [:get, :post, :put, :delete] do
        conn = build_conn(verb, "/")
        assert_raise KeyError, ~r/:actor/, fn -> Reply.run(conn, [], &ran/1) end
      end

      refute_received :ran
    end

    defp ran(_conn) do
      send(self(), :ran)
      {200, %{}}
    end
  end
end
