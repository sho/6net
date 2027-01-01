defmodule SixnetWeb.Api.KeyedRoutesTest do
  @moduledoc """
  Every control API call that changes something, made with an `Idempotency-Key`.

  Each one is really run: a call can be wired for a key and still not work
  inside the transaction its key is kept in. The routes are read from the
  router, so one added later fails here until it is tried too.
  """

  use SixnetWeb.ConnCase, async: true

  import Sixnet.OverlayFixtures
  import SixnetWeb.ApiHelpers

  alias Sixnet.Events.Event
  alias Sixnet.Idempotency.Key
  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Repo

  # Checking a credential or dry-run validating a policy changes nothing and
  # takes no key.
  @unkeyed [
    "/nodes/:node_id/verify-credential",
    "/nodes/:node_id/verify-released",
    "/networks/:network_id/policy/validate"
  ]

  @routes for %{path: "/api/v1" <> path, verb: verb} <- SixnetWeb.Router.__routes__(),
              verb != :get and path not in @unkeyed,
              do: {verb, path}

  setup do
    platform!()
    credential = credential!()
    network = network!(credential)
    place_gateway!(credential, network)
    partner = network!(credential)
    partner_slug = Repo.get!(Sixnet.Overlay.Network, partner).slug
    person = member!(credential, network)
    machine = machine!(credential, network)
    from = node!(network, %{machine_id: machine})
    to = machine_node!(credential, network)
    service = service!(credential, network, to, 8080)
    exit = service!(credential, network, to, 8443, "egress")
    site = site_computer!(credential, network)
    call!(credential, :put, "/service-kinds/printer", 200, %{reach: "open"})

    %{"link" => %{"id" => link_id}, "token" => link_token} =
      call!(credential, :post, "/networks/#{partner}/links", 201, %{
        consumer_slug: Repo.get!(Sixnet.Overlay.Network, network).slug
      })

    %{"id" => reach} =
      call!(credential, :post, "/networks/#{network}/reach", 201, %{
        node_id: from,
        service_id: service,
        expires_at: in_an_hour()
      })

    place = fn node ->
      NodeGrant
      |> Repo.get_by!(node_id: node, organization_id: network)
      |> Repo.preload(:organization)
    end

    refusal = reach_refusal_fixture(Repo.get!(Node, to), place.(from), place.(to), port: 9090)

    %{
      credential: credential,
      network: network,
      exit: exit,
      from: from,
      laptop: node!(network, %{user_id: person}),
      partner_slug: partner_slug,
      link_token: link_token,
      computer_machine: site.machine,
      computer_node: site.node.id,
      ids: %{
        "network_id" => network,
        "person_id" => person,
        "subject_id" => machine,
        "computer_id" => site.computer,
        "node_id" => from,
        "service_id" => service,
        "reach_id" => reach,
        "refusal_id" => refusal.id,
        "enrollment_id" => site.enrollment.id,
        "link_id" => link_id,
        "port" => "7000",
        # A kind there is, to retire. The one defined under a key is new.
        "name" => "printer"
      }
    }
  end

  # The body of each call, its first answer, and what the same call answers
  # when it is sent again as a new decision, under another key.
  defp calls(ctx) do
    %{"network_id" => network} = ctx.ids
    slug = Repo.get!(Sixnet.Overlay.Network, network).slug
    grant = %{node_id: ctx.from, service_id: ctx.exit, expires_at: in_an_hour()}
    allow = %{kind: "api", reach: "this_machine", expires_at: in_an_hour()}

    %{
      {:put, "/networks/:network_id"} => {%{name: "Renamed", slug: slug}, 200, 200},
      {:put, "/networks/:network_id/closure"} => {%{}, 200, 200},
      {:delete, "/networks/:network_id/closure"} => {%{}, 200, 200},
      {:put, "/networks/:network_id/device-approval"} => {%{}, 200, 200},
      {:delete, "/networks/:network_id/device-approval"} => {%{}, 200, 200},
      {:put, "/people/:person_id"} => {%{label: "Renamed"}, 200, 200},
      {:delete, "/people/:person_id"} => {%{}, 200, 200},
      {:put, "/networks/:network_id/members/:person_id"} => {%{}, 200, 200},
      {:delete, "/networks/:network_id/members/:person_id"} => {%{}, 200, 404},
      {:put, "/networks/:network_id/subjects/:subject_id"} =>
        {%{kind: "machine", label: "renamed"}, 200, 200},
      {:delete, "/networks/:network_id/subjects/:subject_id"} => {%{}, 200, 200},
      {:post, "/networks/:network_id/subjects/:subject_id/enrollments"} =>
        {%{replace: true}, 201, 201},
      {:post, "/networks/:network_id/members/:person_id/enrollments"} =>
        {%{label: "laptop"}, 201, 201},
      {:post, "/networks/:network_id/computers/:computer_id/enrollments"} =>
        {%{machine_id: ctx.computer_machine}, 201, 201},
      {:delete, "/networks/:network_id/computers/:computer_id/nodes"} => {%{}, 200, 200},
      {:delete, "/networks/:network_id/nodes/:node_id"} => {%{}, 200, 200},
      {:put, "/networks/:network_id/nodes/:node_id/place"} => {%{enrollment_id: nil}, 200, 200},
      {:delete, "/networks/:network_id/nodes/:node_id/place"} =>
        {%{enrollment_id: nil}, 200, 200},
      {:put, "/networks/:network_id/nodes/:node_id/absence"} => {%{enrollment_id: nil}, 200, 200},
      {:delete, "/networks/:network_id/nodes/:node_id/absence"} =>
        {%{enrollment_id: nil}, 200, 200},
      {:delete, "/nodes/:node_id"} => {%{reason: "stolen"}, 200, 200},
      {:put, "/nodes/:node_id/claim-expiry"} =>
        {%{expires_at: in_an_hour(), shorten: true}, 200, 200},
      {:delete, "/enrollments/:enrollment_id"} => {%{reason: "stolen"}, 200, 200},
      {:put, "/networks/:network_id/nodes/:node_id/services/:port"} => {%{kind: "api"}, 200, 200},
      {:put, "/networks/:network_id/services/:service_id/approval"} => {%{}, 200, 200},
      {:delete, "/networks/:network_id/services/:service_id"} => {%{}, 200, 200},
      {:put, "/networks/:network_id/site-runtime"} => {%{}, 200, 200},
      {:post, "/networks/:network_id/reach"} => {grant, 201, 200},
      {:delete, "/networks/:network_id/reach/:reach_id"} => {%{}, 200, 200},
      {:put, "/networks/:network_id/reach/:reach_id/expiry"} => {%{}, 200, 200},
      {:post, "/networks/:network_id/refusals/:refusal_id/allow"} => {allow, 200, 200},
      {:put, "/networks/:network_id/refusals/:refusal_id/mute"} => {%{}, 200, 200},
      {:delete, "/networks/:network_id/refusals/:refusal_id/mute"} => {%{}, 200, 200},
      {:put, "/networks/:network_id/exit"} => {%{service_id: ctx.exit}, 200, 200},
      {:delete, "/networks/:network_id/exit"} => {%{}, 200, 200},
      {:put, "/networks/:network_id/exit/allowed-hosts"} => {%{hosts: ["example.com"]}, 200, 200},
      {:put, "/networks/:network_id/policy"} => {%{policy: "{}"}, 200, 200},
      {:delete, "/networks/:network_id/policy"} => {%{}, 200, 200},
      {:put, "/networks/:network_id/nodes/:node_id/tags"} => {%{tags: ["tag:web"]}, 200, 200},
      {:post, "/networks/:network_id/links"} => {%{consumer_slug: ctx.partner_slug}, 201, 409},
      {:post, "/networks/:network_id/links/accept"} => {%{token: ctx.link_token}, 200, 404},
      {:delete, "/networks/:network_id/links/:link_id"} => {%{}, 200, 200},
      {:put, "/service-kinds/:name"} => {%{reach: "owner"}, 200, 200},
      {:delete, "/service-kinds/:name"} => {%{}, 200, 200}
    }
  end

  defp fill(template, ids), do: Regex.replace(~r/:(\w+)/, template, fn _, name -> ids[name] end)

  # Sent as the person, whom the refusal calls need and the others record.
  defp send_keyed(ctx, {verb, route}, body, key, ids \\ nil) do
    headers = Map.put(acting(ctx.ids["person_id"]), "idempotency-key", key)
    call(ctx.credential, verb, fill(route, ids || ids(ctx, {verb, route})), body, headers)
  end

  # A claim's expiry, a place and an absence are a person's device's. Every other call is a
  # machine's.
  defp ids(ctx, "/nodes/:node_id/claim-expiry"), do: %{ctx.ids | "node_id" => ctx.laptop}

  defp ids(ctx, "/networks/:network_id/nodes/:node_id/" <> of)
       when of in ["place", "absence"],
       do: %{ctx.ids | "node_id" => ctx.laptop}

  defp ids(ctx, {:put, "/service-kinds/:name"}), do: %{ctx.ids | "name" => "scanner"}
  defp ids(ctx, {_verb, route}) when is_binary(route), do: ids(ctx, route)
  defp ids(ctx, _route), do: ctx.ids

  defp replayed?(conn), do: get_resp_header(conn, "idempotency-replayed") == ["true"]

  defp written, do: for(table <- [Event, Enrollment, Key], do: Repo.aggregate(table, :count))

  # Each header that names the actor, with Latin-1, with a byte that is in no
  # UTF-8, the same past what is kept of a value, and with a NUL.
  defp not_text do
    for name <- ~w(kind id display),
        value <- ["Ren\xE9", "a\xFFb", String.duplicate("a", 250) <> "\xFF", "a\0b"],
        do: {"x-sixnet-actor-" <> name, value}
  end

  # The rest of the API, the ones that take no key and the stream included. It
  # comes before what a path names is looked for, so any id will do.
  test "every other route is refused where what names the actor is not text", ctx do
    others =
      for %{path: "/api/v1" <> path, verb: verb} <- SixnetWeb.Router.__routes__(),
          {verb, path} not in @routes,
          do: {verb, Regex.replace(~r/:\w+/, path, UUIDv7.generate())}

    assert {:post, _path} = List.keyfind(others, :post, 0)
    assert length(others) > 20

    for {verb, path} <- others, {name, value} <- not_text() do
      conn = call(ctx.credential, verb, path, %{}, %{name => value})
      assert {conn.status, conn.resp_body} == {422, ~s({"error":"invalid"})}, "#{verb} #{path}"
    end

    # Text of any script is.
    for {name, _value} <- not_text() do
      path = "/networks/#{ctx.ids["network_id"]}"
      call!(ctx.credential, :get, path, 200, %{}, %{name => "Zoë 山田"})
    end
  end

  test "every changing route is tried below", ctx do
    assert ctx |> calls() |> Map.keys() |> Enum.sort() == Enum.sort(@routes)
  end

  for {verb, path} = route <- @routes do
    test "#{verb} #{path} takes effect once under a key", ctx do
      route = unquote(Macro.escape(route))
      {body, status, again} = ctx |> calls() |> Map.fetch!(route)

      first = send_keyed(ctx, route, body, "one")
      assert {first.status, first.resp_body} == {status, first.resp_body}
      refute replayed?(first)
      assert %Key{response_status: ^status} = Repo.get_by(Key, key: "one")

      before = written()
      repeat = send_keyed(ctx, route, body, "one")
      assert replayed?(repeat)
      assert {repeat.status, repeat.resp_body} == {first.status, first.resp_body}
      assert written() == before

      # A new decision that asks for what is already so is answered, not
      # broken by the transaction it shares with its key.
      other = send_keyed(ctx, route, body, "two")
      refute replayed?(other)
      assert {other.status, other.resp_body} == {again, other.resp_body}
    end

    test "#{verb} #{path} is refused where what names the actor is not text", ctx do
      {verb, path} = route = unquote(Macro.escape(route))
      {body, status, _again} = ctx |> calls() |> Map.fetch!(route)
      path = fill(path, ids(ctx, route))
      before = written()

      for {name, value} <- not_text(), key <- [%{}, %{"idempotency-key" => "one"}] do
        headers = ctx.ids["person_id"] |> acting() |> Map.put(name, value) |> Map.merge(key)
        conn = call(ctx.credential, verb, path, body, headers)
        assert {conn.status, conn.resp_body} == {422, ~s({"error":"invalid"})}
      end

      assert written() == before
      first = send_keyed(ctx, route, body, "one")
      assert {first.status, first.resp_body} == {status, first.resp_body}
      refute replayed?(first)
    end

    # Defining a kind names nobody's record: another tenant's call defines a
    # kind of its own. Its refusal under a key is
    # `SixnetWeb.Api.ServiceKindsTest`'s.
    if route != {:put, "/service-kinds/:name"} do
      test "#{verb} #{path} is refused under a key and leaves it free", ctx do
        route = unquote(Macro.escape(route))
        {body, _status, _again} = ctx |> calls() |> Map.fetch!(route)

        # Somebody else's network, person, node, enrolment or kind. Every
        # route names one of them.
        stranger = credential!()
        headers = Map.put(acting(ctx.ids["person_id"]), "idempotency-key", "one")
        {verb, path} = route
        conn = call(stranger, verb, fill(path, ctx.ids), body, headers)

        assert {conn.status, conn.resp_body} == {404, ~s({"error":"not_found"})}
        refute Repo.get_by(Key, key: "one")
      end
    end
  end

  for path <- ["/networks/:network_id/nodes/:node_id", "/nodes/:node_id"] do
    test "a keyed DELETE #{path} revokes the node", ctx do
      route = {:delete, unquote(path)}

      for replayed <- [false, true] do
        conn = send_keyed(ctx, route, %{reason: "stolen"}, "revoke")
        assert %{"status" => "revoked"} = json_response(conn, 200)
        assert replayed?(conn) == replayed
      end

      assert Repo.get!(Node, ctx.from).status == :revoked
    end
  end

  # The one tried above is a machine of no computer's.
  for kind <- ["computer", "computer's machine", "runtime"] do
    test "a keyed DELETE of a #{kind} lets its node go", ctx do
      {id, node} = held(ctx, unquote(kind))
      route = {:delete, "/networks/:network_id/subjects/:subject_id"}
      ids = %{ctx.ids | "subject_id" => id}

      for {key, replayed} <- [{"one", false}, {"one", true}, {"two", false}] do
        conn = send_keyed(ctx, route, %{}, key, ids)
        assert %{"id" => ^id, "removed_at" => at} = json_response(conn, 200)
        assert is_binary(at)
        assert replayed?(conn) == replayed
        assert Repo.get!(Node, node).status == :revoked
      end
    end
  end

  defp held(ctx, "computer"), do: {ctx.ids["computer_id"], ctx.computer_node}
  defp held(ctx, "computer's machine"), do: {ctx.computer_machine, ctx.computer_node}

  defp held(ctx, "runtime") do
    %{"network_id" => network} = ctx.ids
    id = UUIDv7.generate()
    path = "/networks/#{network}/subjects/#{id}"
    call!(ctx.credential, :put, path, 200, %{kind: "runtime", label: "run"})
    {id, node!(network, %{case_runtime_id: id})}
  end

  test "a closed network is reopened under a key, and closed again", ctx do
    path = "/networks/:network_id/closure"

    for {verb, key} <- [put: "a", delete: "b", put: "c"] do
      closed_at = json_response(send_keyed(ctx, {verb, path}, %{}, key), 200)["closed_at"]
      assert is_nil(closed_at) == (verb == :delete)
    end
  end
end
