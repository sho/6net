defmodule SixnetWeb.OverlayRouterTest do
  @moduledoc """
  The three node-facing routes (master §2.2), end to end through the pipeline
  the listener actually serves.

  The plugs have their own tests; what is asserted here is the surface's own
  job — which status each answer is worth, what a malformed request gets
  instead of a crash, and that the exchange really does run without a bearer
  while still refusing a caller whose address resolves to somebody else.
  """

  use Sixnet.DataCase, async: true

  # A refused exchange is a warning by design.
  @moduletag :capture_log

  import Plug.Conn
  import Plug.Test
  import Sixnet.OverlayFixtures

  alias Sixnet.Overlay
  alias Sixnet.Overlay.NodeEvent
  alias Sixnet.Overlay.NodePresence
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.ReachRefusal
  alias Sixnet.Overlay.Render
  alias Sixnet.Overlay.Render.Store
  alias Sixnet.Overlay.Traffic
  alias Sixnet.Overlay.Traffic.Coverage
  alias Sixnet.Overlay.Traffic.Live
  alias SixnetWeb.OverlayRefusalsRateLimiter
  alias SixnetWeb.OverlayTrafficRateLimiter
  alias SixnetWeb.OverlayRouter

  @opts OverlayRouter.init([])

  setup do
    %{scope: overlay_scope_fixture()}
  end

  defp request(method, path, opts) do
    body = Keyword.get(opts, :body)

    conn =
      case body do
        nil -> conn(method, path)
        body -> conn(method, path, Jason.encode!(body))
      end

    conn
    |> then(fn conn ->
      if body, do: put_req_header(conn, "content-type", "application/json"), else: conn
    end)
    |> headers(opts)
    |> OverlayRouter.call(@opts)
  end

  defp headers(conn, opts) do
    [
      {"x-overlay-peer", Keyword.get(opts, :peer)},
      {"x-node-capver", Keyword.get(opts, :capver, "2")},
      {"authorization", bearer(Keyword.get(opts, :credential))}
    ]
    |> Enum.reject(fn {_name, value} -> is_nil(value) end)
    |> Enum.reduce(conn, fn {name, value}, conn -> put_req_header(conn, name, value) end)
  end

  defp bearer(nil), do: nil
  defp bearer(credential), do: "Bearer " <> credential

  defp body(conn), do: Jason.decode!(conn.resp_body)
  defp error(conn), do: body(conn)["error"]

  # A registered enrollment whose node holds an address, which is what the
  # gateway would have attributed to the connection it arrived on.
  defp ready_to_exchange(scope, attrs \\ %{}) do
    %{enrollment: enrollment, node: node, nonce: nonce} =
      registered_enrollment_fixture(scope, attrs)

    {:ok, grant} = Overlay.grant_address(scope, node, network_of(scope))

    %{
      enrollment: enrollment,
      node: node,
      nonce: nonce,
      address: grant_address_string(grant)
    }
  end

  defp render(node, document) do
    {:ok, revision} = Store.put_config(Repo, node.id, Render.renderer_version(), document)
    revision
  end

  # What the node last said it trusts, when, and where the row version is:
  # `ctid` moves on every write, so an equal one is a row nothing wrote to.
  defp said(node) do
    case Repo.query!(
           "SELECT roots, at, ctid::text FROM node_trust_reports WHERE node_id = $1",
           [Ecto.UUID.dump!(node.id)]
         ).rows do
      [[roots, at, written]] -> {roots, at, written}
      [] -> nil
    end
  end

  describe "POST /overlay/enroll/exchange" do
    test "hands over the node's two secrets, and needs no bearer to do it", ctx do
      ready = ready_to_exchange(ctx.scope, %{case_runtime_id: case_runtime_fixture(ctx.scope).id})

      conn =
        request(:post, "/overlay/enroll/exchange",
          peer: ready.address,
          body: %{enrollment_id: ready.enrollment.id, nonce: ready.nonce}
        )

      assert conn.status == 200
      answer = body(conn)
      assert answer["node_id"] == ready.node.id
      assert is_binary(answer["node_credential"])
      assert is_binary(answer["runtime_token"])

      # Nothing rendered yet, and the honest answer is to say so rather than
      # compose a document the renderer has never written (master §2.5).
      assert answer["config"] == nil
      assert Repo.reload!(ready.enrollment).state == :exchanged
    end

    test "still needs a peer the gateway could attribute", ctx do
      ready = ready_to_exchange(ctx.scope)

      conn =
        request(:post, "/overlay/enroll/exchange",
          body: %{enrollment_id: ready.enrollment.id, nonce: ready.nonce}
        )

      assert conn.status == 401
      assert error(conn) == "no_overlay_peer"
    end

    test "a peer that is not the node the enrollment bound is compromised", ctx do
      ready = ready_to_exchange(ctx.scope)
      {_other, other_grant, _credential} = credentialled_node_fixture(ctx.scope)

      conn =
        request(:post, "/overlay/enroll/exchange",
          peer: grant_address_string(other_grant),
          body: %{enrollment_id: ready.enrollment.id, nonce: ready.nonce}
        )

      assert conn.status == 403
      assert error(conn) == "compromised"
      assert Repo.reload!(ready.enrollment).state == :compromised
    end

    test "a wrong nonce is refused and moves nothing", ctx do
      ready = ready_to_exchange(ctx.scope)

      conn =
        request(:post, "/overlay/enroll/exchange",
          peer: ready.address,
          body: %{enrollment_id: ready.enrollment.id, nonce: "not-the-nonce"}
        )

      assert conn.status == 403
      assert error(conn) == "refused"
      assert Repo.reload!(ready.enrollment).state == :registered
    end

    test "an enrollment id that is not a uuid is a 422, not a 500", ctx do
      ready = ready_to_exchange(ctx.scope)

      # `Repo.get/2` raises `Ecto.Query.CastError` on this, and a 500 tells a
      # node to retry something that can never work.
      for enrollment_id <- ["not-a-uuid", "", 7] do
        conn =
          request(:post, "/overlay/enroll/exchange",
            peer: ready.address,
            body: %{enrollment_id: enrollment_id, nonce: ready.nonce}
          )

        assert conn.status == 422
        assert error(conn) == "invalid_request"
      end
    end

    test "a body missing the nonce is a 422", ctx do
      ready = ready_to_exchange(ctx.scope)

      conn =
        request(:post, "/overlay/enroll/exchange",
          peer: ready.address,
          body: %{enrollment_id: ready.enrollment.id}
        )

      assert conn.status == 422
    end

    test "an hour past the exchange there is nothing left to replay", ctx do
      ready = ready_to_exchange(ctx.scope)
      body = %{enrollment_id: ready.enrollment.id, nonce: ready.nonce}

      assert request(:post, "/overlay/enroll/exchange", peer: ready.address, body: body).status ==
               200

      # The material IS the answer to a retry, so once it is swept there is no
      # second credential to hand over. 410, not 403: the thing asked for
      # existed and is gone, and the node's answer is to enrol again.
      assert {1, nil} =
               Overlay.sweep_enrollment_material(DateTime.add(DateTime.utc_now(), 2, :hour))

      conn = request(:post, "/overlay/enroll/exchange", peer: ready.address, body: body)

      assert conn.status == 410
      assert error(conn) == "material_purged"
    end

    test "the capver is required here too, bearer or no bearer", ctx do
      ready = ready_to_exchange(ctx.scope)

      conn =
        request(:post, "/overlay/enroll/exchange",
          peer: ready.address,
          capver: nil,
          body: %{enrollment_id: ready.enrollment.id, nonce: ready.nonce}
        )

      assert conn.status == 400
      assert error(conn) == "capver_required"
    end

    test "a Connector below the floor is told to upgrade", ctx do
      ready = ready_to_exchange(ctx.scope)

      conn =
        request(:post, "/overlay/enroll/exchange",
          peer: ready.address,
          capver: "0",
          body: %{enrollment_id: ready.enrollment.id, nonce: ready.nonce}
        )

      assert conn.status == 426
      assert body(conn)["floor"] == Sixnet.Overlay.Capver.floor()
    end
  end

  describe "GET /overlay/self/config" do
    setup ctx do
      {node, grant, credential} = credentialled_node_fixture(ctx.scope)

      %{node: node, credential: credential, address: grant_address_string(grant)}
    end

    test "no cursor gets the whole document", ctx do
      revision = render(ctx.node, %{"renderer_version" => 1, "capver_floor" => 1})

      conn =
        request(:get, "/overlay/self/config", peer: ctx.address, credential: ctx.credential)

      assert conn.status == 200
      assert body(conn) == revision.rendered
    end

    test "origin is delivered from the authenticated document, never request headers", ctx do
      origin = "https://mcp.example"
      revision = render(ctx.node, %{"renderer_version" => 1, "origin" => origin})

      conn =
        conn(:get, "/overlay/self/config")
        |> then(fn %Plug.Conn{} = conn -> %{conn | host: "alias.example"} end)
        |> put_req_header("x-forwarded-host", "alias.example")
        |> headers(peer: ctx.address, credential: ctx.credential)
        |> OverlayRouter.call(@opts)

      assert conn.status == 200
      assert body(conn) == revision.rendered
      assert body(conn)["origin"] == origin
    end

    test "a cursor that already names the current revision is a 304", ctx do
      revision = render(ctx.node, %{"renderer_version" => 1})

      conn =
        request(:get, "/overlay/self/config?since=#{revision.revision}&timeout_ms=0",
          peer: ctx.address,
          credential: ctx.credential
        )

      assert conn.status == 304
      assert conn.resp_body == ""
    end

    test "an unreadable cursor is no cursor, and gets the document", ctx do
      revision = render(ctx.node, %{"renderer_version" => 1})

      conn =
        request(:get, "/overlay/self/config?since=lolwhat&timeout_ms=0",
          peer: ctx.address,
          credential: ctx.credential
        )

      assert conn.status == 200
      assert body(conn) == revision.rendered
    end

    test "a node the renderer has not reached is a 409, never a 304", ctx do
      conn =
        request(:get, "/overlay/self/config?timeout_ms=0",
          peer: ctx.address,
          credential: ctx.credential
        )

      assert conn.status == 409
      assert error(conn) == "not_rendered"
    end

    test "what a node says it trusts is kept, and a steady node writes nothing", ctx do
      revision = render(ctx.node, %{"renderer_version" => 1})
      [one, two] = for digit <- ["1", "2"], do: String.duplicate(digit, 64)
      path = "/overlay/self/config?since=#{revision.revision}&timeout_ms=0"
      assert said(ctx.node) == nil

      trusting = fn roots -> path <> "&trust=" <> Enum.join(roots, ",") end
      poll = fn path -> request(:get, path, peer: ctx.address, credential: ctx.credential) end

      assert poll.(trusting.([one])).status == 304
      assert {[^one], at, written} = said(ctx.node)

      # A node that is up to date asks again and again. Nothing is written.
      assert poll.(trusting.([one])).status == 304
      assert said(ctx.node) == {[one], at, written}

      # It takes a second root on, and says so in whatever order.
      assert poll.(trusting.([two, one])).status == 304
      assert {[^one, ^two], _at, later} = said(ctx.node)
      assert later != written

      assert poll.(trusting.([one, two, one])).status == 304
      assert {[^one, ^two], _at, ^later} = said(ctx.node)
    end

    test "a revision a node names is not kept, and says nothing of what it trusts", ctx do
      revision = render(ctx.node, %{"renderer_version" => 1})

      for since <- [revision.revision, revision.revision + 1, String.duplicate("9", 30)] do
        path = "/overlay/self/config?since=#{since}&timeout_ms=0"

        assert request(:get, path, peer: ctx.address, credential: ctx.credential).status in [
                 200,
                 304
               ]

        assert said(ctx.node) == nil
      end
    end

    test "the document a node says its roots are from is kept only if it is one it was rendered",
         ctx do
      first = render(ctx.node, %{"renderer_version" => 1})
      one = String.duplicate("1", 64)
      path = "/overlay/self/config?since=#{first.revision}&timeout_ms=0&trust=" <> one
      poll = fn path -> request(:get, path, peer: ctx.address, credential: ctx.credential) end

      from = fn ->
        Repo.query!("SELECT revision FROM node_trust_reports WHERE node_id = $1", [
          Ecto.UUID.dump!(ctx.node.id)
        ]).rows
      end

      # The client as it first shipped names no document.
      assert poll.(path).status == 304
      assert from.() == [[nil]]

      assert poll.(path <> "&trust_from=#{first.revision}").status == 304
      assert from.() == [[first.revision]]

      # A steady node writes nothing.
      written = said(ctx.node)
      assert poll.(path <> "&trust_from=#{first.revision}").status == 304
      assert said(ctx.node) == written

      # A document that does not exist, or yet, and what is not a revision.
      for unheld <- [first.revision + 1, -1, "x", "", "1.0", String.duplicate("9", 30)] do
        assert poll.(path <> "&trust_from=#{first.revision}").status == 304
        assert from.() == [[first.revision]]

        assert poll.(path <> "&trust_from=#{unheld}").status == 304
        assert from.() == [[nil]], "kept #{inspect(unheld)}"
      end

      assert poll.(path <> "&trust_from[]=#{first.revision}").status == 304
      assert from.() == [[nil]]

      # It is handed the next document, and says its roots are from that.
      second = render(ctx.node, %{"renderer_version" => 1, "more" => true})
      assert poll.(path <> "&trust_from=#{first.revision}").status == 200

      now = "/overlay/self/config?since=#{second.revision}&timeout_ms=0&trust=" <> one
      assert poll.(now <> "&trust_from=#{second.revision}").status == 304
      assert from.() == [[second.revision]]
    end

    test "a poll that does not say what the node trusts unsays what it said", ctx do
      revision = render(ctx.node, %{"renderer_version" => 1})
      one = String.duplicate("1", 64)
      path = "/overlay/self/config?since=#{revision.revision}&timeout_ms=0"
      poll = fn path -> request(:get, path, peer: ctx.address, credential: ctx.credential) end

      # None of these is an error: a poll is how a node is given the document
      # that could fix it.
      for unread <- [
            "",
            "&trust=",
            "&trust=lolwhat",
            "&trust=" <> String.upcase(String.duplicate("a", 64)),
            "&trust=" <> one <> "," <> String.duplicate("1", 63),
            "&trust=" <> one <> ",",
            "&trust[]=" <> one,
            "&trust=" <> Enum.map_join(1..9, ",", &String.duplicate(to_string(&1), 64))
          ] do
        assert poll.(path <> "&trust=" <> one).status == 304
        assert {[^one], _at, _written} = said(ctx.node)

        assert poll.(path <> unread).status == 304
        assert said(ctx.node) == nil, "kept a report after #{inspect(unread)}"
      end
    end

    test "a refused poll is not the node's word for anything", ctx do
      first = render(ctx.node, %{"renderer_version" => 1})

      path =
        "/overlay/self/config?since=#{first.revision}&timeout_ms=0&trust=" <>
          String.duplicate("1", 64)

      assert request(:get, path, peer: ctx.address, credential: "not-anybody's").status == 401
      assert said(ctx.node) == nil
    end

    test "a credential belonging to another node is refused", ctx do
      render(ctx.node, %{"renderer_version" => 1})
      {_other, _grant, other_credential} = credentialled_node_fixture(ctx.scope)

      conn =
        request(:get, "/overlay/self/config?timeout_ms=0",
          peer: ctx.address,
          credential: other_credential
        )

      assert conn.status == 401
      assert error(conn) == "bad_credential"
    end

    test "a bad credential and a bad capver together is a 401, not a 426", ctx do
      # The credential comes first on a credentialled route, which is why the
      # capver plug is not in the pipeline: a caller who cannot prove who it is
      # must not be told which versions this deploy will talk to.
      conn =
        request(:get, "/overlay/self/config?timeout_ms=0",
          peer: ctx.address,
          credential: "not-anybody's-credential",
          capver: "0"
        )

      assert conn.status == 401
      assert error(conn) == "bad_credential"
      refute Map.has_key?(body(conn), "floor")
    end

    test "a credential that IS good and a capver below the floor is a 426", ctx do
      conn =
        request(:get, "/overlay/self/config?timeout_ms=0",
          peer: ctx.address,
          credential: ctx.credential,
          capver: "0"
        )

      assert conn.status == 426
      assert body(conn)["floor"] == Sixnet.Overlay.Capver.floor()
    end

    test "no credential at all is refused", ctx do
      conn = request(:get, "/overlay/self/config?timeout_ms=0", peer: ctx.address)

      assert conn.status == 401
      assert error(conn) == "no_credential"
    end
  end

  describe "poll_timeout_ms/1" do
    test "the ceiling is the contract" do
      assert OverlayRouter.poll_timeout_ms(%{}) == 60_000
      assert OverlayRouter.poll_timeout_ms(%{"timeout_ms" => "600000"}) == 60_000
      assert OverlayRouter.poll_timeout_ms(%{"timeout_ms" => "nonsense"}) == 60_000
      assert OverlayRouter.poll_timeout_ms(%{"timeout_ms" => "5000"}) == 5_000

      # A negative is not a window, and a one-shot read is a real question.
      assert OverlayRouter.poll_timeout_ms(%{"timeout_ms" => "-1"}) == 0
      assert OverlayRouter.poll_timeout_ms(%{"timeout_ms" => "0"}) == 0
    end
  end

  describe "POST /overlay/self/presence" do
    setup ctx do
      {node, grant, credential} = credentialled_node_fixture(ctx.scope)

      %{node: node, credential: credential, address: grant_address_string(grant)}
    end

    defp beat(ctx, attrs, opts \\ []) do
      request(
        :post,
        "/overlay/self/presence",
        [peer: ctx.address, credential: ctx.credential, body: attrs] ++ opts
      )
    end

    test "a heartbeat is a 204 and one row", ctx do
      conn =
        beat(ctx, %{
          version: "0.1.0",
          endpoint: "203.0.113.9:41641",
          relayed: false,
          addresses: [ctx.address]
        })

      assert conn.status == 204
      assert conn.resp_body == ""

      presence = Repo.get_by!(NodePresence, node_id: ctx.node.id)
      assert presence.version == "0.1.0"
      assert presence.relayed == false
      assert presence.addresses == [ctx.address]
    end

    test "network observations arrive over the wire, and a public local address is a 422", ctx do
      private = %{interface: "en0", address: "192.168.1.42", subnet: "192.168.1.0/24"}
      public = %{interface: "en0", address: "2001:db8::42", subnet: "2001:db8::/64"}

      observations = %{
        version: "0.1.0",
        network_report_version: 1,
        peer_paths: [%{address: "fd06:6e7:0:2::4", path: "direct"}],
        local_addresses: [private]
      }

      assert beat(ctx, observations).status == 204

      presence = Repo.get_by!(NodePresence, node_id: ctx.node.id)
      assert [%{path: :direct}] = presence.peer_paths
      assert [%{address: "192.168.1.42"}] = presence.local_addresses

      conn = beat(ctx, %{observations | local_addresses: [private, public]})

      assert conn.status == 422
      assert [%{address: "192.168.1.42"}] = Repo.reload!(presence).local_addresses
    end

    test "a second heartbeat overwrites in place", ctx do
      beat(ctx, %{version: "0.1.0", relayed: false})
      beat(ctx, %{version: "0.2.0", relayed: true})

      assert Repo.aggregate(NodePresence, :count) == 1
      presence = Repo.get_by!(NodePresence, node_id: ctx.node.id)
      assert presence.version == "0.2.0"
      assert presence.relayed == true
    end

    test "the capver recorded is the one the request was admitted under", ctx do
      # The header, not the body: only one of them was checked against the
      # floor, and the row must not claim a version this request never used.
      beat(ctx, %{version: "0.1.0", capver: 99}, capver: "2")

      assert Repo.get_by!(NodePresence, node_id: ctx.node.id).capver == 2
    end

    test "presence is not a fact and appends nothing", ctx do
      before = Repo.aggregate(NodeEvent, :count)
      beat(ctx, %{version: "0.1.0"})

      assert Repo.aggregate(NodeEvent, :count) == before
    end

    test "a listener the heartbeat advertises is declared", ctx do
      conn = beat(ctx, %{version: "0.1.0", services: [%{kind: "api", port: 24_081}]})

      assert conn.status == 204

      assert %NodeService{kind: :api, status: :declared, port: 24_081} =
               Repo.get_by!(NodeService, node_id: ctx.node.id)
    end

    test "a kind the node's owner may not declare is a 422 that still records the row", ctx do
      # `credentialled_node_fixture/1` is a laptop; a laptop may declare `api`
      # and nothing else, so an advertised `egress` is refused — while the
      # presence row is still written, verbatim, for an operator to see.
      conn = beat(ctx, %{version: "0.1.0", services: [%{kind: "egress", port: 8443}]})

      assert conn.status == 422
      assert body(conn)["error"] == "kind_refused"
      assert body(conn)["detail"]["kind"] == "egress"

      assert Repo.get_by!(NodePresence, node_id: ctx.node.id).version == "0.1.0"
      refute Repo.exists?(from(service in NodeService, where: service.node_id == ^ctx.node.id))
    end

    test "a services field that is not a list of listeners is a 422", ctx do
      conn = beat(ctx, %{version: "0.1.0", services: [%{kind: "api"}]})

      assert conn.status == 422
      assert error(conn) == "invalid_request"
    end
  end

  # The bucket is one named process, but keyed by node id and used by no other
  # module, and a module's own tests run one at a time: resetting it here races
  # nothing.
  describe "POST /overlay/self/refusals" do
    setup ctx do
      OverlayRefusalsRateLimiter.reset()
      {node, grant, credential} = credentialled_node_fixture(ctx.scope)
      {_mac, mac_grant} = user_node_fixture(ctx.scope, name: "mac")

      %{
        node: node,
        credential: credential,
        address: grant_address_string(grant),
        mac: grant_address_string(mac_grant)
      }
    end

    defp report(ctx, body, opts \\ []) do
      request(
        :post,
        "/overlay/self/refusals",
        Keyword.merge([peer: ctx.address, credential: ctx.credential, body: body], opts)
      )
    end

    defp refused_edge(ctx, port) do
      %{
        side: "destination",
        source: ctx.mac,
        destination: ctx.address,
        protocol: "tcp",
        port: port,
        count: 3,
        first_seen_at: "2026-10-11T08:00:00Z",
        last_seen_at: "2026-10-11T08:01:00Z"
      }
    end

    test "a batch is a 204 and a row per edge", ctx do
      conn = report(ctx, %{edges: [refused_edge(ctx, 8080)], overflow: 0})

      assert conn.status == 204
      assert [%ReachRefusal{port: 8080, count: 3}] = Repo.all(ReachRefusal)
    end

    test "256 edges fit under the body cap; 257 are refused whole", ctx do
      # Five-digit ports and the largest count: the longest body 256 edges can be.
      maximal = fn i -> %{refused_edge(ctx, 65_535 - i) | count: 2_147_483_647} end
      full = %{edges: Enum.map(1..256, maximal), overflow: 12}
      assert byte_size(Jason.encode!(full)) < 65_536
      assert report(ctx, full).status == 204
      assert Repo.aggregate(ReachRefusal, :count) == 256

      conn = report(ctx, %{edges: Enum.map(1..257, &refused_edge(ctx, &1)), overflow: 0})

      assert conn.status == 422
      assert error(conn) == "too_many_edges"
      assert Repo.aggregate(ReachRefusal, :count) == 256
    end

    test "a refused report leaves a line in the log", ctx do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert report(ctx, %{edges: [%{refused_edge(ctx, 1) | count: 0}], overflow: 0}).status ==
                   422

          assert report(ctx, %{edges: Enum.map(1..257, &refused_edge(ctx, &1))}).status == 422
          assert report(ctx, %{edges: [refused_edge(ctx, 1)], overflow: 0}).status == 429
        end)

      assert log =~ "node #{ctx.node.id} sent a batch of 1 edge(s); 422 invalid_request"
      assert log =~ "node #{ctx.node.id} sent a batch of 257 edge(s); 422 too_many_edges"
      assert log =~ "node #{ctx.node.id} reported again inside its window; 429 rate_limited"
    end

    test "a malformed batch is a 422 and records nothing", ctx do
      edge = refused_edge(ctx, 8080)

      for bad <- [
            %{edges: [%{edge | protocol: "udp"}], overflow: 0},
            %{edges: [%{edge | port: 0}], overflow: 0},
            %{edges: [%{edge | port: 65_536}], overflow: 0},
            %{edges: [%{edge | count: 0}], overflow: 0},
            %{edges: [%{edge | side: "sideways"}], overflow: 0},
            %{edges: [%{edge | source: 6}], overflow: 0},
            %{edges: [%{edge | first_seen_at: "yesterday"}], overflow: 0},
            %{edges: [%{edge | first_seen_at: "2026-10-11T09:00:00Z"}], overflow: 0},
            %{edges: [Map.delete(edge, :count)], overflow: 0},
            %{edges: [edge], overflow: -1},
            %{edges: "all of them", overflow: 0},
            %{overflow: 0}
          ] do
        OverlayRefusalsRateLimiter.reset()
        conn = report(ctx, bad)

        assert conn.status == 422, inspect(bad)
        assert error(conn) == "invalid_request", inspect(bad)
      end

      assert Repo.all(ReachRefusal) == []
    end

    test "a third batch inside the window is a 429", ctx do
      assert report(ctx, %{edges: [refused_edge(ctx, 1)], overflow: 0}).status == 204
      assert report(ctx, %{edges: [refused_edge(ctx, 2)], overflow: 0}).status == 204

      conn = report(ctx, %{edges: [refused_edge(ctx, 3)], overflow: 0})

      assert conn.status == 429
      assert error(conn) == "rate_limited"
      assert get_resp_header(conn, "retry-after") == ["60"]
      assert Repo.aggregate(ReachRefusal, :count) == 2
    end

    test "no credential is a 401 and never spends the node's bucket", ctx do
      batch = %{edges: [refused_edge(ctx, 1)], overflow: 0}

      for _attempt <- 1..3 do
        conn = report(ctx, batch, credential: nil)
        assert conn.status == 401
      end

      # The bucket's whole capacity is still the node's.
      assert report(ctx, batch).status == 204
      assert report(ctx, batch).status == 204
      assert report(ctx, batch).status == 429
    end
  end

  # The bucket is keyed by node id and used by no other module; see the
  # refusals describe for why resetting it here races nothing.
  describe "POST /overlay/self/traffic" do
    setup ctx do
      OverlayTrafficRateLimiter.reset()
      {node, grant, credential} = credentialled_node_fixture(ctx.scope)
      {peer_node, peer_grant} = user_node_fixture(ctx.scope, name: "peer")
      traffic_live!(ctx.scope.network_id)

      %{
        node: node,
        credential: credential,
        address: grant_address_string(grant),
        peer_node: peer_node,
        peer_address: grant_address_string(peer_grant)
      }
    end

    defp traffic_body(ctx, extra \\ %{}) do
      second = System.os_time(:second) - 3

      Map.merge(
        %{
          traffic_report_version: 1,
          peers: [
            %{
              peer: ctx.peer_address,
              from: second,
              rx: [10, 0],
              tx: [500, 20],
              last_handshake: second - 60
            }
          ],
          covered: [[second, second + 1]],
          dropped_from: nil,
          dropped_to: nil
        },
        extra
      )
    end

    defp post_traffic(ctx, body, encoding \\ :gzip) do
      json = if is_binary(body), do: body, else: Jason.encode!(body)

      conn =
        case encoding do
          :gzip ->
            conn(:post, "/overlay/self/traffic", :zlib.gzip(json))
            |> put_req_header("content-encoding", "gzip")

          {:gzip, label} ->
            conn(:post, "/overlay/self/traffic", :zlib.gzip(json))
            |> put_req_header("content-encoding", label)

          :plain ->
            conn(:post, "/overlay/self/traffic", json)

          # The bytes as given, whatever they are, labelled gzip.
          :labelled_gzip ->
            conn(:post, "/overlay/self/traffic", json)
            |> put_req_header("content-encoding", "gzip")
        end

      conn
      |> put_req_header("content-type", "application/json")
      |> headers(peer: ctx.address, credential: ctx.credential)
      |> OverlayRouter.call(@opts)
    end

    # `Plug.ErrorHandler` sends its answer and then re-raises, so a test that
    # asserts the raise reads what the node was sent from `Plug.Test`'s
    # sent-response message: the raised error is the one that was mapped.
    defp assert_sent(status) do
      assert_received {_ref, {^status, _headers, sent}}
      assert Jason.decode!(sent) == %{"error" => "invalid_request"}
    end

    # Peers in no organization's /64: the size tests are about the body, not
    # about what gets filed.
    defp padded(count) do
      second = System.os_time(:second)

      %{
        traffic_report_version: 1,
        peers:
          for index <- 1..count do
            %{
              peer: "fd06:6e7:0:ffff::#{Integer.to_string(index, 16)}",
              from: second,
              rx: List.duplicate(0, 900),
              tx: List.duplicate(0, 900)
            }
          end
      }
    end

    test "a gzip batch is filed and answered with the next interval", ctx do
      conn = post_traffic(ctx, traffic_body(ctx))

      assert conn.status == 200
      assert body(conn) == %{"next_interval_ms" => 10_000}

      assert {:ok, rows} = Live.rows(ctx.scope.network_id, 0)
      assert length(rows) == 2
      assert Enum.all?(rows, &(&1.reporter_node_id == ctx.node.id))
      assert Enum.all?(rows, &(&1.peer_node_id == ctx.peer_node.id))
    end

    test "a plain JSON batch is read too", ctx do
      assert post_traffic(ctx, traffic_body(ctx), :plain).status == 200
    end

    test "the answer is two seconds while somebody watches the node's organization", ctx do
      {:ok, _pid, _ring} = Live.watch(ctx.scope.network_id, self())

      assert body(post_traffic(ctx, traffic_body(ctx))) == %{"next_interval_ms" => 2_000}
    end

    test "an idle node's empty batch is answered, and its seconds are covered", ctx do
      conn = post_traffic(ctx, traffic_body(ctx, %{peers: []}))

      assert conn.status == 200
      assert body(conn) == %{"next_interval_ms" => 10_000}
      seconds = [ctx.node.id] |> Coverage.covered_seconds(0) |> Map.fetch!(ctx.node.id)
      assert MapSet.size(seconds) == 2
    end

    test "a batch without covered is read as covering nothing", ctx do
      conn = post_traffic(ctx, Map.delete(traffic_body(ctx), :covered))

      assert conn.status == 200
      assert Coverage.covered_seconds([ctx.node.id], 0) == %{ctx.node.id => MapSet.new()}
    end

    test "fields this deploy does not know are read past, never refused", ctx do
      [peer] = traffic_body(ctx).peers

      body =
        traffic_body(ctx, %{
          future_field: %{"anything" => true},
          peers: [Map.put(peer, :port_breakdown, [])]
        })

      assert post_traffic(ctx, body).status == 200
    end

    test "a batch it cannot read is a 422 the node drops", ctx do
      [peer] = traffic_body(ctx).peers

      for body <- [
            traffic_body(ctx, %{traffic_report_version: 2}),
            traffic_body(ctx, %{peers: "none"}),
            traffic_body(ctx, %{peers: [%{peer | peer: 42}]}),
            traffic_body(ctx, %{peers: [%{peer | rx: [1, "two"]}]}),
            traffic_body(ctx, %{peers: [%{peer | tx: [1, -2]}]}),
            traffic_body(ctx, %{peers: [%{peer | rx: [1]}]}),
            traffic_body(ctx, %{peers: [%{peer | from: -1}]}),
            traffic_body(ctx, %{peers: [%{peer | from: "now"}]}),
            traffic_body(ctx, %{dropped_from: "yesterday"}),
            traffic_body(ctx, %{covered: "all"}),
            traffic_body(ctx, %{covered: [[10, 5]]}),
            traffic_body(ctx, %{covered: [[1, 2, 3]]}),
            traffic_body(ctx, %{covered: [[1, 1_000]]})
          ] do
        OverlayTrafficRateLimiter.reset()
        conn = post_traffic(ctx, body)
        assert conn.status == 422, "accepted #{inspect(body)}"
        assert error(conn) == "invalid_request"
      end
    end

    test "a second over 2^36 bytes either way is a 422; 2^36 is read", ctx do
      [peer] = traffic_body(ctx).peers
      ceiling = 2 ** 36

      assert post_traffic(ctx, traffic_body(ctx, %{peers: [%{peer | rx: [ceiling, 0]}]})).status ==
               200

      for over <- [%{peer | rx: [ceiling + 1, 0]}, %{peer | tx: [0, ceiling + 1]}] do
        OverlayTrafficRateLimiter.reset()
        conn = post_traffic(ctx, traffic_body(ctx, %{peers: [over]}))
        assert conn.status == 422, "accepted #{inspect(over)}"
        assert error(conn) == "invalid_request"
      end
    end

    test "a full minute at the ceiling is flushed and rolled up whole", ctx do
      ceiling = 2 ** 36
      first = System.os_time(:second) - 62
      [peer] = traffic_body(ctx).peers
      full = List.duplicate(ceiling, 60)
      body = traffic_body(ctx, %{peers: [%{peer | from: first, rx: full, tx: full}]})

      assert post_traffic(ctx, body).status == 200
      :ok = Live.flush(ctx.scope.network_id)

      assert {:ok, _rolled} = Traffic.Store.rollup(DateTime.add(DateTime.utc_now(), 2, :hour))

      hours = Repo.all(from(bucket in Traffic.Bucket, where: bucket.bucket_seconds == 3600))
      assert hours |> Enum.map(& &1.rx_bytes) |> Enum.sum() == 60 * ceiling
      assert hours |> Enum.map(& &1.tx_bytes) |> Enum.sum() == 60 * ceiling
      assert hours |> Enum.map(& &1.seconds_seen) |> Enum.sum() == 60
    end

    test "more than 1024 peers is a 422; 1024 is read", ctx do
      second = System.os_time(:second)

      peers = fn count ->
        for index <- 1..count do
          %{
            peer: "fd06:6e7:0:ffff::#{Integer.to_string(index, 16)}",
            from: second,
            rx: [0],
            tx: [0]
          }
        end
      end

      assert post_traffic(ctx, traffic_body(ctx, %{peers: peers.(1_024)})).status == 200

      conn = post_traffic(ctx, traffic_body(ctx, %{peers: peers.(1_025)}))
      assert conn.status == 422
      assert error(conn) == "invalid_request"
    end

    test "a third batch inside 1.8 s is a 429, which the node keeps for its next send", ctx do
      assert post_traffic(ctx, traffic_body(ctx)).status == 200
      assert post_traffic(ctx, traffic_body(ctx)).status == 200

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          conn = post_traffic(ctx, traffic_body(ctx))
          assert conn.status == 429
          assert error(conn) == "rate_limited"
          assert get_resp_header(conn, "retry-after") == ["1"]
        end)

      assert log =~ "traffic: node #{ctx.node.id} sent again inside its window; 429 rate_limited"
    end

    test "a body up to 512 KB decompressed is read", ctx do
      body = padded(130)
      assert byte_size(Jason.encode!(body)) in 400_000..524_288

      assert post_traffic(ctx, body).status == 200
    end

    test "past 512 KB decompressed is refused while inflating, however small the gzip", ctx do
      body = padded(150)
      assert byte_size(Jason.encode!(body)) > 524_288
      assert byte_size(:zlib.gzip(Jason.encode!(body))) < 65_536

      assert_raise Plug.Parsers.RequestTooLargeError, fn -> post_traffic(ctx, body) end
      assert_sent(413)
    end

    test "only a POST to the path is allowed past 64 KB", ctx do
      json = Jason.encode!(padded(30))
      assert byte_size(json) > 65_536

      assert_raise Plug.Parsers.RequestTooLargeError, fn ->
        conn(:put, "/overlay/self/traffic", json)
        |> put_req_header("content-type", "application/json")
        |> headers(peer: ctx.address, credential: ctx.credential)
        |> OverlayRouter.call(@opts)
      end
    end

    test "the encoding is read case-insensitively, x-gzip and identity included", ctx do
      for label <- ["GZIP", "x-gzip", " Gzip "] do
        OverlayTrafficRateLimiter.reset()
        assert post_traffic(ctx, traffic_body(ctx), {:gzip, label}).status == 200, label
      end

      OverlayTrafficRateLimiter.reset()

      conn =
        conn(:post, "/overlay/self/traffic", Jason.encode!(traffic_body(ctx)))
        |> put_req_header("content-type", "application/json")
        |> put_req_header("content-encoding", "Identity")
        |> headers(peer: ctx.address, credential: ctx.credential)
        |> OverlayRouter.call(@opts)

      assert conn.status == 200
    end

    # Never reaches `:zlib`, so nothing raises out of it for the server to log
    # as a crash: the reader's `{:error, :not_gzip}` is the parser's
    # `Plug.BadRequestError`, and that is what the node is sent.
    test "a body that says gzip and is not is a 400, not a crash", ctx do
      assert_raise Plug.BadRequestError, fn ->
        post_traffic(ctx, traffic_body(ctx), :labelled_gzip)
      end

      assert_sent(400)
    end

    test "a gzip stream corrupt past its magic is a 400", ctx do
      gzip = :zlib.gzip(Jason.encode!(traffic_body(ctx)))
      size = byte_size(gzip)
      # The CRC-32 in the trailer, zeroed.
      bad_crc = binary_part(gzip, 0, size - 8) <> <<0::32>> <> binary_part(gzip, size - 4, 4)

      assert_raise ErlangError, fn -> post_traffic(ctx, bad_crc, :labelled_gzip) end
      assert_sent(400)
    end

    test "an encoding it does not speak is a 400", ctx do
      conn =
        conn(:post, "/overlay/self/traffic", Jason.encode!(traffic_body(ctx)))
        |> put_req_header("content-type", "application/json")
        |> put_req_header("content-encoding", "br")
        |> headers(peer: ctx.address, credential: ctx.credential)

      assert_raise Plug.BadRequestError, fn -> OverlayRouter.call(conn, @opts) end
      assert_sent(400)
    end

    test "a caller with no credential files nothing", ctx do
      conn =
        conn(:post, "/overlay/self/traffic", Jason.encode!(traffic_body(ctx)))
        |> put_req_header("content-type", "application/json")
        |> headers(peer: ctx.address)
        |> OverlayRouter.call(@opts)

      assert conn.status == 401
      assert {:ok, []} = Live.rows(ctx.scope.network_id, 0)
    end
  end

  describe "what the router will not do" do
    setup ctx do
      {_node, grant, credential} = credentialled_node_fixture(ctx.scope)

      %{credential: credential, address: grant_address_string(grant)}
    end

    test "an unknown path is a 404 with one key", ctx do
      conn = request(:get, "/nope", peer: ctx.address, credential: ctx.credential)

      assert conn.status == 404
      assert error(conn) == "not_found"
    end

    test "a body that is not JSON is refused by the parser, not interpreted", ctx do
      assert_raise Plug.Parsers.ParseError, fn ->
        conn(:post, "/overlay/self/presence", "{not json")
        |> put_req_header("content-type", "application/json")
        |> put_req_header("x-overlay-peer", ctx.address)
        |> put_req_header("x-node-capver", "2")
        |> put_req_header("authorization", "Bearer " <> ctx.credential)
        |> OverlayRouter.call(@opts)
      end
    end

    # `OverlayIngress` only attributes the peer — it does not credential it —
    # so a body over the parser's limit has to be refused before
    # `OverlayNodeAuth` ever runs. The largest legitimate body on this router
    # is a presence heartbeat, which is nowhere near this size.
    test "a body over the parser's length limit is refused, not buffered", ctx do
      oversized = Jason.encode!(%{version: String.duplicate("a", 100_000)})

      assert_raise Plug.Parsers.RequestTooLargeError, fn ->
        conn(:post, "/overlay/self/presence", oversized)
        |> put_req_header("content-type", "application/json")
        |> put_req_header("x-overlay-peer", ctx.address)
        |> put_req_header("x-node-capver", "2")
        |> put_req_header("authorization", "Bearer " <> ctx.credential)
        |> OverlayRouter.call(@opts)
      end
    end

    # `Plug.ErrorHandler` sends the response and then re-raises so the failure
    # is still logged, which is why the assertion above is a raise and this one
    # is the callback: what reaches the node is decided here, and it is a
    # status a program can act on with no module names in it.
    test "and what the node is sent for it is a 400 with one key" do
      conn =
        OverlayRouter.handle_errors(conn(:post, "/overlay/self/presence"), %{
          kind: :error,
          reason: %Plug.Parsers.ParseError{exception: %Jason.DecodeError{data: "{not json"}},
          stack: []
        })

      assert conn.status == 400
      assert error(conn) == "invalid_request"
      refute conn.resp_body =~ "Elixir."
      refute conn.resp_body =~ "not json"
    end

    test "and what the node is sent for an oversized body is a 413 with one key" do
      conn =
        OverlayRouter.handle_errors(conn(:post, "/overlay/self/presence"), %{
          kind: :error,
          reason: %Plug.Parsers.RequestTooLargeError{},
          stack: []
        })

      assert conn.status == 413
      assert error(conn) == "invalid_request"
    end

    test "anything with no status of its own is a 500 that still says nothing" do
      conn =
        OverlayRouter.handle_errors(conn(:get, "/overlay/self/config"), %{
          kind: :error,
          reason: %RuntimeError{message: "a secret in a message"},
          stack: []
        })

      assert conn.status == 500
      assert error(conn) == "internal_error"
      refute conn.resp_body =~ "secret"
    end
  end
end
