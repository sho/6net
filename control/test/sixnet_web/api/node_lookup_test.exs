defmodule SixnetWeb.Api.NodeLookupTest do
  @moduledoc """
  A tenant's node by its id, address, credential or enrolment. A device two
  tenants share is `SixnetWeb.Api.SharedDeviceTest`'s.
  """

  use SixnetWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import Sixnet.OverlayFixtures
  import SixnetWeb.ApiHelpers

  alias Sixnet.Events.Event
  alias Sixnet.Idempotency.Key
  alias Sixnet.Overlay.Credentials
  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaim
  alias Sixnet.Overlay.NodeEvent
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Repo
  alias Sixnet.TracedCalls

  @report %{
    version: "0.4.1",
    capver: 106,
    relayed: false,
    home_derp: "900",
    network_report_version: 1,
    local_addresses: [%{interface: "eth0", address: "192.168.1.7", subnet: "192.168.1.0/24"}]
  }

  @unheard %{
    "last_seen_at" => nil,
    "local_addresses" => [],
    "relayed" => nil,
    "home_derp" => nil,
    "capver" => nil,
    "connector_version" => nil
  }

  setup do
    gateway = platform!()
    [owner, stranger] = [credential!(), credential!()]
    network = network!(owner)
    place_gateway!(owner, network)
    machine = machine!(owner, network)
    node = node!(network, %{machine_id: machine})

    %{
      owner: owner,
      stranger: stranger,
      network: network,
      machine: machine,
      node: node,
      gateway: gateway.node.id
    }
  end

  defp close!(ctx, network), do: call!(ctx.owner, :put, "/networks/#{network}/closure", 200)

  test "a network says where its gateway is, once it has one", ctx do
    assert %{"gateway" => %{"address" => "fd06:" <> _ = address, "port" => port} = gateway} =
             call!(ctx.owner, :get, "/networks/#{ctx.network}", 200)

    assert Map.keys(gateway) == ["address", "port"]
    assert address == address!(ctx.network, ctx.gateway)
    assert is_integer(port)

    bare = network!(ctx.owner)
    assert %{"gateway" => nil} = call!(ctx.owner, :get, "/networks/#{bare}", 200)
  end

  describe "GET /nodes/:node_id" do
    test "is the node, its owner, its networks and what it last reported", ctx do
      path = "/nodes/#{ctx.node}"
      %{node: node, machine: machine, network: network} = ctx
      name = Repo.get!(Node, node).name

      expected = %{
        "id" => node,
        "name" => name,
        "status" => "active",
        "control_closed" => false,
        "network_ids" => [network],
        "owner" => %{"kind" => "machine", "id" => machine, "name" => "box"},
        "presence" => @unheard,
        "claim_expires_at" => nil,
        "claim_lapsed" => false
      }

      assert call!(ctx.owner, :get, path, 200) == expected

      presence_fixture(Repo.get!(Node, node), @report)

      assert %{"presence" => %{"last_seen_at" => seen} = presence} =
               call!(ctx.owner, :get, path, 200)

      assert {:ok, _at, 0} = DateTime.from_iso8601(seen)

      assert Map.delete(presence, "last_seen_at") == %{
               "local_addresses" => [
                 %{
                   "interface" => "eth0",
                   "address" => "192.168.1.7",
                   "subnet" => "192.168.1.0/24"
                 }
               ],
               "relayed" => false,
               "home_derp" => "900",
               "capver" => 106,
               "connector_version" => "0.4.1"
             }
    end

    test "says when every network a person's device is in is closed", ctx do
      person = member!(ctx.owner, ctx.network)
      other = network!(ctx.owner)
      call!(ctx.owner, :put, "/networks/#{other}/members/#{person}", 200)
      laptop = node!(ctx.network, %{user_id: person})
      actor = Sixnet.Actor.system(:test, network_id: other)
      network = Repo.get!(Sixnet.Overlay.Network, other)
      {:ok, _grant} = Sixnet.Overlay.grant_address(actor, Repo.get!(Node, laptop), network)

      assert %{"control_closed" => false, "network_ids" => ids, "owner" => %{"kind" => "user"}} =
               call!(ctx.owner, :get, "/nodes/#{laptop}", 200)

      assert ids == Enum.sort([ctx.network, other])

      for {closed, all?} <- [{ctx.network, false}, {other, true}] do
        close!(ctx, closed)

        assert %{"control_closed" => ^all?, "status" => "active"} =
                 call!(ctx.owner, :get, "/nodes/#{laptop}", 200)
      end
    end

    test "is a machine's own network's closure for a machine", ctx do
      close!(ctx, ctx.network)
      assert %{"control_closed" => true} = call!(ctx.owner, :get, "/nodes/#{ctx.node}", 200)
    end

    test "is not found for another tenant, for the gateway, or for no node", ctx do
      call!(ctx.stranger, :get, "/nodes/#{ctx.node}", 404)

      for id <- [ctx.gateway, UUIDv7.generate(), "x"],
          do: call!(ctx.owner, :get, "/nodes/#{id}", 404)
    end
  end

  describe "DELETE /nodes/:node_id" do
    test "takes the node out of every network of the tenant's, and again does nothing", ctx do
      path = "/nodes/#{ctx.node}"
      name = Repo.get!(Node, ctx.node).name
      revoked = %{"id" => ctx.node, "name" => name, "status" => "revoked"}

      call!(ctx.stranger, :delete, path, 404)
      assert Repo.get!(Node, ctx.node).status == :active

      for _twice <- 1..2,
          do: assert(call!(ctx.owner, :delete, path, 200, %{reason: "stolen"}) == revoked)

      assert Repo.get!(Node, ctx.node).status == :revoked
      assert %NodeGrant{status: status} = Repo.get_by!(NodeGrant, node_id: ctx.node)
      assert status != :active

      assert %{"status" => "revoked", "network_ids" => [], "presence" => nil} =
               call!(ctx.owner, :get, path, 200)

      assert %{"events" => events} =
               call!(ctx.owner, :get, "/networks/#{ctx.network}/timeline", 200)

      assert Enum.count(events, &(&1["type"] == "revoked" and &1["ledger"] == "node_events")) == 1
    end

    test "does not reach the gateway", ctx do
      call!(ctx.owner, :delete, "/nodes/#{ctx.gateway}", 404)
      assert Repo.get!(Node, ctx.gateway).status == :active
    end
  end

  describe "POST /nodes/:node_id/verify-credential" do
    setup ctx do
      %{path: "/nodes/#{ctx.node}/verify-credential", secret: node_credential!(ctx.node)}
    end

    test "says who the node is for its own credential, closed or not", ctx do
      for closed <- [false, true] do
        if closed, do: close!(ctx, ctx.network)

        assert call!(ctx.owner, :post, ctx.path, 200, %{credential: ctx.secret}) == %{
                 "ok" => true,
                 "node_id" => ctx.node,
                 "name" => Repo.get!(Node, ctx.node).name,
                 "network_ids" => [ctx.network],
                 "owner" => %{"kind" => "machine", "id" => ctx.machine, "name" => "box"},
                 "control_closed" => closed,
                 "claim_expires_at" => nil,
                 "claim_lapsed" => false
               }
      end
    end

    test "refuses anything else in one way", ctx do
      refused = %{"error" => "invalid_credential"}
      other = node_credential!(machine_node!(ctx.owner, ctx.network))

      for body <- [
            %{credential: other},
            %{credential: ctx.secret <> "x"},
            %{credential: ""},
            %{credential: nil},
            %{credential: [ctx.secret]},
            %{credential: %{value: ctx.secret}},
            %{}
          ] do
        assert call!(ctx.owner, :post, ctx.path, 401, body) == refused
      end

      # Not from where a URL would be logged with it.
      query = "?" <> URI.encode_query(credential: ctx.secret)
      assert call!(ctx.owner, :post, ctx.path <> query, 401) == refused

      # A node never issued one has nothing to match.
      bare = machine_node!(ctx.owner, ctx.network)
      path = "/nodes/#{bare}/verify-credential"
      assert call!(ctx.owner, :post, path, 401, %{credential: ctx.secret}) == refused

      call!(ctx.owner, :delete, "/nodes/#{ctx.node}", 200)
      assert call!(ctx.owner, :post, ctx.path, 401, %{credential: ctx.secret}) == refused
    end

    test "takes a body that is not JSON for one with no credential", ctx do
      body = %{credential: ctx.secret}
      plain = %{"content-type" => "text/plain"}
      answer = call!(ctx.owner, :post, ctx.path, 401, body, plain)
      assert answer == %{"error" => "invalid_credential"}
      assert %{"ok" => true} = call!(ctx.owner, :post, ctx.path, 200, body)
    end

    test "is not found for a node the tenant never had, whatever it holds", ctx do
      body = %{credential: ctx.secret}
      call!(ctx.stranger, :post, ctx.path, 404, body)

      for id <- [ctx.gateway, UUIDv7.generate(), "x"],
          do: call!(ctx.owner, :post, "/nodes/#{id}/verify-credential", 404, body)
    end

    test "leaves no trace of the credential: no log line, no key, no echo", ctx do
      level = Logger.level()
      Logger.configure(level: :debug)
      on_exit(fn -> Logger.configure(level: level) end)

      log =
        capture_log(fn ->
          for {secret, status} <- [{ctx.secret, 200}, {"wrong-" <> ctx.secret, 401}],
              headers <- [%{}, %{"idempotency-key" => "one"}] do
            conn = call(ctx.owner, :post, ctx.path, %{credential: secret}, headers)
            assert conn.status == status
            refute conn.resp_body =~ ctx.secret
            assert get_resp_header(conn, "idempotency-replayed") == []
            assert get_resp_header(conn, "cache-control") == ["no-store"]
          end
        end)

      refute log =~ ctx.secret
      assert Repo.aggregate(Key, :count) == 0

      # Nor where some other line logs the parameters it was sent in.
      assert %{"credential" => "[FILTERED]"} =
               Phoenix.Logger.filter_values(%{"credential" => ctx.secret})
    end
  end

  describe "POST /nodes/:node_id/verify-released" do
    @refused {401, %{"error" => "invalid_credential"}}
    @missing {404, %{"error" => "not_found"}}

    setup ctx do
      person = member!(ctx.owner, ctx.network)
      laptop = node!(ctx.network, %{user_id: person})

      %{
        path: "/nodes/#{ctx.node}/verify-released",
        secret: node_credential!(ctx.node),
        person: person,
        laptop: laptop,
        laptop_secret: node_credential!(laptop)
      }
    end

    defp ask(credential, route, node, body, query \\ "") do
      conn = call(credential, :post, "/nodes/#{node}/#{route}#{query}", body)
      {conn.status, Jason.decode!(conn.resp_body)}
    end

    defp released(node), do: {200, %{"node_id" => node, "released" => true}}

    # What `verify-credential` and then `verify-released` answer a node's own
    # credential. The first is never a 2xx for a claim that is over, so the
    # second is a route of its own, and is not to be folded into the first.
    @held {200, 401}
    @over {401, 200}

    defp statuses(ctx, node, secret) do
      [credential, released] =
        for route <- ["verify-credential", "verify-released"],
            do: elem(ask(ctx.owner, route, node, %{credential: secret}), 0)

      {credential, released}
    end

    defp expire!(ctx, at) do
      body = %{expires_at: at, shorten: true}
      call!(ctx.owner, :put, "/nodes/#{ctx.laptop}/claim-expiry", 200, body)
    end

    defp withdraw!(node, secret) do
      assert %{"status" => "revoked"} =
               build_conn()
               |> put_req_header("content-type", "application/json")
               |> post(
                 "/overlay/self/revoke",
                 Jason.encode!(%{node_id: node, credential: secret})
               )
               |> json_response(200)
    end

    # The statements `fun` sends, as their text.
    defp statements(fun) do
      test = self()
      handler = {__MODULE__, make_ref()}

      :telemetry.attach(
        handler,
        [:sixnet, :repo, :query],
        fn _event, _measured, %{query: query}, _config ->
          if self() == test, do: send(test, {handler, query})
        end,
        nil
      )

      result = fun.()
      :telemetry.detach(handler)
      {result, sent(handler, [])}
    end

    defp sent(handler, queries) do
      receive do
        {^handler, query} -> sent(handler, [query | queries])
      after
        0 -> Enum.reverse(queries)
      end
    end

    test "says a node the tenant let go is released, for its own credential", ctx do
      body = %{credential: ctx.secret}
      assert ask(ctx.owner, "verify-released", ctx.node, body) == @refused
      call!(ctx.owner, :delete, "/nodes/#{ctx.node}", 200)

      for _twice <- 1..2,
          do: assert(ask(ctx.owner, "verify-released", ctx.node, body) == released(ctx.node))
    end

    test "says so to a leave asked again after its answer was lost, which ends as it did", ctx do
      body = %{credential: ctx.secret}
      path = "/nodes/#{ctx.node}"
      answer = call!(ctx.owner, :delete, path, 200)
      assert answer["status"] == "revoked"

      assert ask(ctx.owner, "verify-credential", ctx.node, body) == @refused
      assert ask(ctx.owner, "verify-released", ctx.node, body) == released(ctx.node)
      assert call!(ctx.owner, :delete, path, 200) == answer
      assert ask(ctx.owner, "verify-released", ctx.node, body) == released(ctx.node)
    end

    # What a yes is read from: `Sixnet.Overlay.Nodes`, "What outlives a node".
    for how <- [:let_go, :out_of_network, :withdrew, :machine_removed, :member_left, :person_gone] do
      test "says so however it ended, and its row, hash and ended claim are kept: #{how}", ctx do
        {node, secret} =
          case unquote(how) do
            how when how in [:member_left, :person_gone] -> {ctx.laptop, ctx.laptop_secret}
            _a_machines -> {ctx.node, ctx.secret}
          end

        base = "/networks/#{ctx.network}"

        case unquote(how) do
          :let_go -> call!(ctx.owner, :delete, "/nodes/#{node}", 200)
          :out_of_network -> call!(ctx.owner, :delete, "#{base}/nodes/#{node}", 200)
          :withdrew -> withdraw!(node, secret)
          :machine_removed -> call!(ctx.owner, :delete, "#{base}/subjects/#{ctx.machine}", 200)
          :member_left -> call!(ctx.owner, :delete, "#{base}/members/#{ctx.person}", 200)
          :person_gone -> call!(ctx.owner, :delete, "/people/#{ctx.person}", 200)
        end

        # The call that ended it has ended the claim: no job is waited for.
        assert ask(ctx.owner, "verify-released", node, %{credential: secret}) == released(node)
        Oban.drain_queue(queue: :overlay, with_recursion: true, with_safety: false)

        assert ask(ctx.owner, "verify-released", node, %{credential: secret}) == released(node)
        assert statuses(ctx, node, secret) == @over
        assert %Node{status: :revoked, node_credential_hash: hash} = Repo.get!(Node, node)
        assert hash == Credentials.hash(secret)
        assert [%NodeClaim{ended_at: %DateTime{}}] = Repo.all_by(NodeClaim, node_id: node)
      end
    end

    test "one of the two says yes to a node's own credential, and never both", ctx do
      statuses = fn -> statuses(ctx, ctx.laptop, ctx.laptop_secret) end
      assert statuses.() == @held

      # Lapsed and not renewed, it is the tenant's still.
      past = DateTime.utc_now() |> DateTime.add(-60) |> DateTime.to_iso8601()
      assert %{"claim_lapsed" => true} = expire!(ctx, past)
      body = %{credential: ctx.laptop_secret}

      assert {200, %{"ok" => true, "claim_lapsed" => true}} =
               ask(ctx.owner, "verify-credential", ctx.laptop, body)

      assert ask(ctx.owner, "verify-released", ctx.laptop, body) == @refused

      assert %{"claim_lapsed" => false} = expire!(ctx, in_an_hour())
      assert statuses.() == @held

      close!(ctx, ctx.network)
      assert statuses.() == @held

      expire!(ctx, past)
      call!(ctx.owner, :delete, "/nodes/#{ctx.laptop}", 200)
      assert statuses.() == @over

      assert statuses(ctx, ctx.node, ctx.secret) == @held
      withdraw!(ctx.node, ctx.secret)
      assert statuses(ctx, ctx.node, ctx.secret) == @over
    end

    test "refuses what verify-credential refuses, in the same words", ctx do
      bare = machine_node!(ctx.owner, ctx.network)
      gone = machine_node!(ctx.owner, ctx.network)
      gone_secret = node_credential!(gone)
      gone_bare = machine_node!(ctx.owner, ctx.network)
      for id <- [gone, gone_bare], do: call!(ctx.owner, :delete, "/nodes/#{id}", 200)

      both = fn credential, node, body, query ->
        for route <- ["verify-credential", "verify-released"],
            do: ask(credential, route, node, body, query)
      end

      for {node, secret} <- [{ctx.node, ctx.secret}, {gone, gone_secret}, {bare, ""}] do
        for body <- [
              %{credential: ctx.laptop_secret},
              %{credential: secret <> "x"},
              %{credential: String.duplicate("a", 513)},
              %{credential: ""},
              %{credential: nil},
              %{credential: [secret]},
              %{credential: %{value: secret}},
              %{}
            ],
            do: assert({body, both.(ctx.owner, node, body, "")} == {body, [@refused, @refused]})

        query = "?" <> URI.encode_query(credential: secret)
        assert both.(ctx.owner, node, %{}, query) == [@refused, @refused]
      end

      # Nothing matches a node never issued one, before or after it is let go.
      for node <- [bare, gone_bare] do
        body = %{credential: ctx.secret}
        assert both.(ctx.owner, node, body, "") == [@refused, @refused]
      end

      # Nodes the tenant never had, whatever they hold and whoever let them go.
      for {credential, node, secret} <- [
            {ctx.stranger, ctx.node, ctx.secret},
            {ctx.stranger, gone, gone_secret},
            {ctx.owner, ctx.gateway, ctx.secret},
            {ctx.owner, UUIDv7.generate(), ctx.secret},
            {ctx.owner, "x", ctx.secret}
          ],
          do: assert(both.(credential, node, %{credential: secret}, "") == [@missing, @missing])
    end

    test "compares the credential once, whether the tenant has the node or not", ctx do
      gone = machine_node!(ctx.owner, ctx.network)
      gone_secret = node_credential!(gone)
      call!(ctx.owner, :delete, "/nodes/#{gone}", 200)

      for {node, secret, status} <- [
            {ctx.node, ctx.secret, 401},
            {ctx.node, "wrong", 401},
            {gone, "wrong", 401},
            {gone, gone_secret, 200}
          ] do
        compared =
          TracedCalls.during([{Credentials, :confirms?, 2}], fn ->
            assert {^status, _answer} =
                     ask(ctx.owner, "verify-released", node, %{credential: secret})
          end)

        assert length(compared) == 1
      end
    end

    test "takes a body that is not JSON for one with no credential", ctx do
      call!(ctx.owner, :delete, "/nodes/#{ctx.node}", 200)
      body = %{credential: ctx.secret}
      plain = %{"content-type" => "text/plain"}
      answer = call!(ctx.owner, :post, ctx.path, 401, body, plain)
      assert {401, answer} == @refused
      assert ask(ctx.owner, "verify-released", ctx.node, body) == released(ctx.node)
    end

    test "looks a node it does not find up as verify-credential does, and no further", ctx do
      asked = fn credential, route, node ->
        {answer, statements} =
          statements(fn -> ask(credential, route, node, %{credential: ctx.secret}) end)

        assert answer == @missing
        statements
      end

      unknown = asked.(ctx.owner, "verify-credential", UUIDv7.generate())
      assert unknown != []

      for {credential, node} <- [
            {ctx.owner, UUIDv7.generate()},
            {ctx.owner, ctx.gateway},
            {ctx.stranger, ctx.node}
          ],
          do: assert(asked.(credential, "verify-released", node) == unknown)

      assert asked.(ctx.owner, "verify-released", "x") ==
               asked.(ctx.owner, "verify-credential", "x")
    end

    test "changes nothing, and leaves no trace of the credential", ctx do
      level = Logger.level()
      on_exit(fn -> Logger.configure(level: level) end)
      call!(ctx.owner, :delete, "/nodes/#{ctx.node}", 200)
      rows = fn -> for table <- [Event, NodeEvent, Node, NodeClaim], do: Repo.all(table) end
      before = rows.()
      Logger.configure(level: :debug)

      {log, statements} =
        statements(fn ->
          capture_log(fn ->
            for {secret, status} <- [{ctx.secret, 200}, {"wrong-" <> ctx.secret, 401}],
                headers <- [%{}, %{"idempotency-key" => "one"}] do
              conn = call(ctx.owner, :post, ctx.path, %{credential: secret}, headers)
              assert conn.status == status
              refute conn.resp_body =~ ctx.secret
              assert get_resp_header(conn, "idempotency-replayed") == []
              assert get_resp_header(conn, "cache-control") == ["no-store"]
            end
          end)
        end)

      Logger.configure(level: level)
      assert log =~ "verify-released"
      refute log =~ ctx.secret
      refute log =~ "Parameters:"
      assert statements != []

      for statement <- statements do
        assert statement =~ ~r/\ASELECT /
        refute statement =~ ~r/advisory|FOR (NO KEY )?(UPDATE|SHARE)/i
      end

      assert rows.() == before
      assert Repo.aggregate(Key, :count) == 0
    end
  end

  describe "GET /enrollments/:enrollment_id" do
    test "says how far it got and which node joined, and nothing it was issued", ctx do
      base = "/networks/#{ctx.network}"
      person = member!(ctx.owner, ctx.network)
      path = "#{base}/members/#{person}/enrollments"
      %{"enrollment" => material} = call!(ctx.owner, :post, path, 201, %{label: "laptop"})
      id = material["enrollment_id"]

      waiting = %{
        "id" => id,
        "status" => "issued",
        "network_id" => ctx.network,
        "node_id" => nil,
        "machine_id" => nil,
        "person_id" => person
      }

      assert call!(ctx.owner, :get, "/enrollments/#{id}", 200) == waiting

      %{id: node} = register!(material)
      joined = %{waiting | "status" => "registered", "node_id" => node}
      conn = call(ctx.owner, :get, "/enrollments/#{id}")
      assert json_response(conn, 200) == joined

      enrollment = Repo.get!(Enrollment, id)

      for secret <- [
            material["preauth_key"],
            material["nonce"],
            enrollment.nonce_hash,
            enrollment.preauth_key_id,
            enrollment.node_key,
            enrollment.machine_key
          ] do
        assert is_binary(secret)
        refute conn.resp_body =~ secret
      end

      call!(ctx.stranger, :get, "/enrollments/#{id}", 404)
      for id <- [UUIDv7.generate(), "x"], do: call!(ctx.owner, :get, "/enrollments/#{id}", 404)
    end

    test "names the machine it was for", ctx do
      path = "/networks/#{ctx.network}/subjects/#{ctx.machine}/enrollments"
      %{"enrollment" => material} = call!(ctx.owner, :post, path, 201, %{replace: true})
      machine = ctx.machine

      assert %{"machine_id" => ^machine, "person_id" => nil} =
               call!(ctx.owner, :get, "/enrollments/#{material["enrollment_id"]}", 200)
    end
  end

  describe "GET /resolve" do
    defp resolve(credential, address, status) do
      call!(credential, :get, "/resolve?" <> URI.encode_query(address: address), status)
    end

    test "is the node at an address, however it is written", ctx do
      address = address!(ctx.network, ctx.node)
      grant = Repo.get_by!(NodeGrant, node_id: ctx.node)
      {:ok, parsed} = address |> String.to_charlist() |> :inet.parse_ipv6strict_address()

      spelled =
        parsed
        |> Tuple.to_list()
        |> Enum.map_join(":", &String.pad_leading(Integer.to_string(&1, 16), 4, "0"))

      for address <- [address, spelled] do
        assert resolve(ctx.owner, address, 200) == %{
                 "node_id" => ctx.node,
                 "network_id" => ctx.network,
                 "grant_id" => grant.id,
                 "status" => "active"
               }
      end
    end

    test "refuses what is no address, and does not find one not the tenant's", ctx do
      invalid = %{"error" => "invalid"}
      assert call!(ctx.owner, :get, "/resolve", 422) == invalid
      assert call!(ctx.owner, :get, "/resolve?address[]=x", 422) == invalid

      for address <- ["", "x", "10.0.0.1", "fd06:6e7:0:2::5/128", "fd06:6e7:0:2::zz"],
          do: assert(resolve(ctx.owner, address, 422) == invalid)

      address = address!(ctx.network, ctx.node)
      missing = %{"error" => "not_found"}
      assert resolve(ctx.stranger, address, 404) == missing

      # Off the overlay, nobody's, and the gateway's in this very network.
      for address <- ["2001:db8::1", "::1", address <> "ff", address!(ctx.network, ctx.gateway)],
          do: assert(resolve(ctx.owner, address, 404) == missing)

      call!(ctx.owner, :delete, "/nodes/#{ctx.node}", 200)
      assert resolve(ctx.owner, address, 404) == missing
    end
  end

  describe "what a node reports" do
    test "is in the network's list for the tenant's nodes, and not for the gateway", ctx do
      base = "/networks/#{ctx.network}/nodes"
      quiet = machine_node!(ctx.owner, ctx.network)
      for id <- [ctx.node, ctx.gateway], do: presence_fixture(Repo.get!(Node, id), @report)

      nodes = Map.new(call!(ctx.owner, :get, base, 200)["nodes"], &{&1["node_id"], &1})

      assert %{"last_seen_at" => _, "connector_version" => "0.4.1", "home_derp" => "900"} =
               nodes[ctx.node]["presence"]

      assert [%{"address" => "192.168.1.7"}] = nodes[ctx.node]["presence"]["local_addresses"]
      assert nodes[quiet]["presence"] == @unheard
      assert Map.keys(nodes[ctx.gateway]["presence"]) == ["last_seen_at"]

      # What was there before the report is as it was.
      for {_id, node} <- nodes do
        assert Enum.sort(Map.keys(node)) ==
                 ~w(address capver claim_expires_at claim_lapsed dns_label enrollment_id name node_id
                    owner presence registered_at services status tags version)
      end

      for id <- [ctx.node, quiet, ctx.gateway],
          do: assert(call!(ctx.owner, :get, "#{base}/#{id}", 200) == nodes[id])
    end
  end
end
