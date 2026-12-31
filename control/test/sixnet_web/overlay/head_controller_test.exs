defmodule SixnetWeb.Overlay.HeadControllerTest do
  @moduledoc """
  The head ↔ Sixnet channel on the wire (master §2.3).

  `Sixnet.Overlay.EnrollmentFlowTest` proves what each callback DECIDES.
  What is proved here is everything the controller owes on top of that: that
  only the head is admitted, that a body it controls cannot raise, and that
  every decision the state machine can come to has a status code the head can
  act on without reading prose.
  """

  use SixnetWeb.ConnCase, async: true
  use Oban.Testing, repo: Sixnet.Repo

  import Ecto.Query, only: [from: 2]
  import Sixnet.OverlayFixtures

  alias Sixnet.Actor
  alias Sixnet.Ledger
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Overlay.Head.Cursor
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeEvent
  alias Sixnet.Overlay.NodeKey
  alias Sixnet.Overlay.Render.Store
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Repo
  alias Sixnet.Subjects.Subject
  alias Sixnet.Tenants

  setup %{conn: conn} do
    scope = overlay_scope_fixture()
    gateway = gateway_fixture(scope)

    %{
      conn: put_req_header(conn, "content-type", "application/json"),
      scope: scope,
      gateway: gateway
    }
  end

  defp authed(conn) do
    secret = Application.get_env(:sixnet, Sixnet.Overlay)[:head_shared_secret]
    put_req_header(conn, "authorization", "Bearer " <> secret)
  end

  defp unique, do: System.unique_integer([:positive])

  defp issued(scope, expires_at \\ nil) do
    {:ok, enrollment} =
      Overlay.mint_enrollment(scope, %{user_id: scope.id, nonce_hash: "sha256:#{unique()}"})

    {:ok, enrollment} =
      Overlay.issue_enrollment(
        scope,
        enrollment,
        "pk-#{unique()}",
        expires_at || DateTime.add(DateTime.utc_now(), 600, :second)
      )

    enrollment
  end

  defp registration(%Enrollment{} = enrollment, overrides \\ %{}) do
    Map.merge(
      %{
        "preauth_key_id" => enrollment.preauth_key_id,
        "node_key" => "nodekey:#{unique()}",
        "machine_key" => "mkey:#{unique()}",
        "head_node_id" => "hn-#{unique()}"
      },
      overrides
    )
  end

  describe "authentication" do
    # The refusals here spend the address's bucket, counted from none.
    setup do
      :ok = SixnetWeb.OverlayHeadRefusalRateLimiter.reset()
    end

    test "a call with no bearer at all is refused", %{conn: conn} do
      assert conn |> get(~p"/overlay/head/world/hn-1") |> json_response(401)
      assert conn |> get(~p"/overlay/head/changes") |> json_response(401)
      assert conn |> post(~p"/overlay/head/register", %{}) |> json_response(401)
      assert conn |> post(~p"/overlay/head/rotate", %{}) |> json_response(401)
    end

    test "a call with the wrong bearer is refused", %{conn: conn} do
      assert conn
             |> put_req_header("authorization", "Bearer not-the-secret")
             |> get(~p"/overlay/head/world/hn-1")
             |> json_response(401)
    end

    # The refusal must not depend on the node existing: an unauthenticated
    # caller learning which head node ids are real is a probe, not a 404.
    test "an unauthenticated call is refused before anything is looked up", ctx do
      {node, _grant} = user_node_fixture(ctx.scope)

      assert ctx.conn
             |> get(~p"/overlay/head/world/#{node.head_node_id}")
             |> json_response(401)
    end
  end

  describe "world/2" do
    test "serves the newest World rendered for that head node id", ctx do
      {node, _grant} = user_node_fixture(ctx.scope)
      assert :ok = perform_job(RenderWorker, %{"node_id" => node.id})

      body =
        ctx.conn
        |> authed()
        |> get(~p"/overlay/head/world/#{node.head_node_id}")
        |> json_response(200)

      assert body["renderer_version"] == 1
      assert body["revision"] == 1
      assert body["head_node_id"] == node.head_node_id
      assert [_address] = body["addresses"]
    end

    # The pipeline now accepts both "json" and "event-stream" formats; this
    # proves widening it didn't cost the JSON routes anything.
    test "still answers JSON for a head that asks for exactly application/json", ctx do
      {node, _grant} = user_node_fixture(ctx.scope)
      assert :ok = perform_job(RenderWorker, %{"node_id" => node.id})

      conn =
        ctx.conn
        |> authed()
        |> put_req_header("accept", "application/json")
        |> get(~p"/overlay/head/world/#{node.head_node_id}")

      assert ["application/json" <> _charset] = get_resp_header(conn, "content-type")
      assert json_response(conn, 200)["head_node_id"] == node.head_node_id
    end

    test "a head node id nobody knows is a 404", ctx do
      assert %{"error" => "unknown_node"} =
               ctx.conn
               |> authed()
               |> get(~p"/overlay/head/world/hn-nobody")
               |> json_response(404)
    end

    # Deliberately not a 204 and deliberately not an empty document: a node the
    # renderer has not written yet is a state that contradicts the head's
    # asking, so it gets the same 409 the two callbacks use, and the change
    # stream delivers the real document when the render lands.
    test "a node nothing has rendered yet is a 409", ctx do
      {node, _grant} = user_node_fixture(ctx.scope)

      assert %{"error" => "not_rendered"} =
               ctx.conn
               |> authed()
               |> get(~p"/overlay/head/world/#{node.head_node_id}")
               |> json_response(409)
    end

    test "a revoked node has an explicit removal response", ctx do
      stub_head!()
      {node, _grant} = user_node_fixture(ctx.scope)
      assert :ok = perform_job(RenderWorker, %{"node_id" => node.id})
      {:ok, _node} = Overlay.revoke_node(ctx.scope, node, network_of(ctx.scope), "seized")

      assert %{"error" => "removed"} =
               ctx.conn
               |> authed()
               |> get(~p"/overlay/head/world/#{node.head_node_id}")
               |> json_response(404)
    end
  end

  describe "changes/2" do
    test "admin machine deletion delivers a durable removal and the World is gone", ctx do
      stub_head!()
      {node, _grant} = machine_node_fixture(ctx.scope)
      assert :ok = perform_job(RenderWorker, %{"node_id" => node.id})
      cursor = Store.tail()
      world = Store.latest_world(node.id)

      assert {:ok, _} =
               Sixnet.Overlay.remove_machine(
                 ctx.scope,
                 Repo.get!(Sixnet.Subjects.Subject, node.machine_id)
               )

      body =
        ctx.conn
        |> authed()
        |> bounded(deadline_ms: 0)
        |> get("/overlay/head/changes?since=#{cursor}")
        |> response(200)

      assert body =~ ~s("kind":"removed")
      assert body =~ ~s("head_node_id":"#{node.head_node_id}")
      assert body =~ ~s("world_revision":#{world.revision + 1})

      assert ctx.conn
             |> authed()
             |> get(~p"/overlay/head/world/#{node.head_node_id}")
             |> json_response(404) == %{"error" => "removed"}
    end

    # The stream would otherwise run for fifteen minutes, which is the point of
    # the bound rather than an inconvenience: the seam a deployment behind a
    # tighter proxy uses is the seam a test uses to ask for a finite response.
    defp bounded(conn, opts), do: put_private(conn, :overlay_changes_opts, opts)

    defp change(node, revision) do
      {:ok, {_world, change}} = Store.put_world(Repo, node.id, 1, %{"v" => revision})
      change
    end

    # The deadline is written here rather than through `Cursor.pause/2`, which
    # reads the app's configured host so a live-fire cannot pause production:
    # this file is `async: true` and the worktree's own host is whatever its
    # tunnel happens to be. `Sixnet.Overlay.Head.CursorTest` owns that
    # guard; what the controller owes is the refusal.
    defp pause_head(acked_seq, seconds) do
      {:ok, cursor} = Cursor.record(Cursor.default_head_id(), acked_seq)
      deadline = DateTime.add(DateTime.utc_now(), seconds, :second)
      {1, _} = Repo.update_all(Cursor, set: [paused_until: deadline])
      {cursor, deadline}
    end

    # `:accepts` on the pipeline used to be `["json"]` alone, so a head that
    # sent an honest `Accept: text/event-stream` (rather than padding it with
    # `, application/json`) was refused by the pipeline before the controller
    # ever ran. The format is registered for exactly this reason (see
    # `config :mime, :types` for `text/event-stream`); the pipeline just has to
    # say so too.
    test "a head asking for exactly text/event-stream is admitted, not 406", ctx do
      {node, _grant} = user_node_fixture(ctx.scope)
      first = change(node, 1)

      conn =
        ctx.conn
        |> authed()
        |> put_req_header("accept", "text/event-stream")
        |> bounded(deadline_ms: 0)
        |> get(~p"/overlay/head/changes?since=0")

      assert ["text/event-stream" <> _charset] = get_resp_header(conn, "content-type")
      body = response(conn, 200)
      assert body =~ ~s("seq":#{first.seq})
    end

    test "replays every change after the cursor as SSE", ctx do
      {node, _grant} = user_node_fixture(ctx.scope)
      first = change(node, 1)
      second = change(node, 2)

      conn =
        ctx.conn
        |> authed()
        |> bounded(deadline_ms: 0)
        |> get(~p"/overlay/head/changes?since=0")

      assert ["text/event-stream" <> _charset] = get_resp_header(conn, "content-type")
      assert get_resp_header(conn, "cache-control") == ["no-cache"]

      body = response(conn, 200)

      assert body =~ "id: #{first.seq}\n"
      assert body =~ ~s("seq":#{first.seq})
      assert body =~ ~s("head_node_id":"#{node.head_node_id}")
      assert body =~ ~s("world_revision":1)
      assert body =~ ~s("seq":#{second.seq})
      assert body =~ ~s("world_revision":2)
    end

    # The fan-out lag `Sixnet.Overlay.Health` reports is
    # `max(overlay_changes.seq) - acked_seq`, so a cursor stamped only where the
    # head reconnected makes a healthy stream look further behind for every
    # change it serves. Serving a change is what advances it.
    test "advances the head cursor as each change is served", ctx do
      {node, _grant} = user_node_fixture(ctx.scope)
      _first = change(node, 1)
      second = change(node, 2)

      ctx.conn
      |> authed()
      |> bounded(deadline_ms: 0)
      |> get(~p"/overlay/head/changes?since=0")
      |> response(200)

      assert Store.tail() == second.seq
      assert %Cursor{acked_seq: acked_seq} = Cursor.get()
      assert acked_seq == second.seq
    end

    # Master §2.3: `since` is optional, and a head that omits it is asking
    # about what happens next rather than for a history it has no use for.
    test "an omitted cursor starts at the tail and replays nothing", ctx do
      {node, _grant} = user_node_fixture(ctx.scope)
      _already_happened = change(node, 1)

      body =
        ctx.conn
        |> authed()
        |> bounded(deadline_ms: 0)
        |> get(~p"/overlay/head/changes")
        |> response(200)

      assert body == ""
    end

    test "a cursor below the compaction horizon is a 410 carrying the horizon", ctx do
      {node, _grant} = user_node_fixture(ctx.scope)
      for revision <- 1..3, do: change(node, revision)
      {:ok, 2} = Store.compact_changes(Repo, DateTime.add(DateTime.utc_now(), 60, :second))

      assert %{"error" => "behind_horizon", "compaction_horizon" => 3} =
               ctx.conn
               |> authed()
               |> bounded(deadline_ms: 0)
               |> get(~p"/overlay/head/changes?since=1")
               |> json_response(410)
    end

    test "a cursor past the end is a 410 too, and the end is then followed", ctx do
      {node, _grant} = user_node_fixture(ctx.scope)
      last = change(node, 1)

      ask = fn query ->
        ctx.conn
        |> authed()
        |> bounded(deadline_ms: 0)
        |> get("/overlay/head/changes" <> query)
      end

      assert %{"error" => "behind_horizon", "compaction_horizon" => last.seq} ==
               json_response(ask.("?since=#{last.seq + 1}"), 410)

      # What was refused is not a position the head has reached.
      assert Cursor.get() == nil

      assert response(ask.(""), 200) == ""
      assert %Cursor{acked_seq: acked_seq} = Cursor.get()
      assert acked_seq == last.seq
      assert response(ask.("?since=#{last.seq}"), 200) == ""
    end

    test "a quiet stream sends heartbeats rather than looking idle", ctx do
      body =
        ctx.conn
        |> authed()
        |> bounded(deadline_ms: 60, keepalive_ms: 10)
        |> get(~p"/overlay/head/changes?since=0")
        |> response(200)

      assert body =~ ": keepalive\n\n"
    end

    # The last one is one past `bigint`. `overlay_changes.seq` is an int8
    # column, so a cursor above its ceiling cannot be compared against it at
    # all — Postgres refuses the parameter and the request process dies. It is
    # refused here for exactly the same reason "banana" is: it is not a cursor
    # this stream could ever have issued.
    test "a cursor that does not parse is answered, not guessed at", ctx do
      for since <- ["banana", "-1", "1.5", "", "1 ", "9223372036854775808"] do
        assert %{"error" => "invalid_request"} =
                 ctx.conn
                 |> authed()
                 |> bounded(deadline_ms: 0)
                 |> get(~p"/overlay/head/changes?since=#{since}")
                 |> json_response(422)
      end
    end

    # The ceiling itself is a cursor: it is compared with the stream, and is
    # past its end. An empty stream has no horizon to report.
    test "the largest cursor the column can hold is still a cursor", ctx do
      assert ctx.conn
             |> authed()
             |> bounded(deadline_ms: 0)
             |> get(~p"/overlay/head/changes?since=9223372036854775807")
             |> json_response(410) == %{"error" => "behind_horizon", "compaction_horizon" => nil}
    end

    # `paused_until` is written by the S9 live-fire and by nothing else. The
    # 503 is the outage it is buying: the fork's listener treats any non-410 as
    # a fault, backs off, and full-refreshes every cached World when it comes
    # back, which is the convergence the scenario measures.
    test "a paused head is refused with a 503 and told when to come back", ctx do
      {node, _grant} = user_node_fixture(ctx.scope)
      _change = change(node, 1)
      {_cursor, _deadline} = pause_head(0, 30)

      conn =
        ctx.conn
        |> authed()
        |> bounded(deadline_ms: 0)
        |> get(~p"/overlay/head/changes?since=0")

      assert %{"error" => "paused", "paused_until" => paused_until} = json_response(conn, 503)
      assert {:ok, %DateTime{}, 0} = DateTime.from_iso8601(paused_until)

      assert [retry_after] = get_resp_header(conn, "retry-after")
      assert String.to_integer(retry_after) in 1..30
    end

    # A refusal is not a service: the head acked nothing, so the position
    # `Sixnet.Overlay.Health` reports lag from must not move.
    test "a refused connection records no cursor", ctx do
      {node, _grant} = user_node_fixture(ctx.scope)
      _change = change(node, 1)
      {served, _deadline} = pause_head(5, 30)

      ctx.conn
      |> authed()
      |> bounded(deadline_ms: 0)
      |> get(~p"/overlay/head/changes?since=9")
      |> json_response(503)

      assert %Cursor{acked_seq: 5, served_at: served_at} = Cursor.get()
      assert served_at == served.served_at
    end

    test "a resumed head is served exactly as before", ctx do
      {node, _grant} = user_node_fixture(ctx.scope)
      first = change(node, 1)
      {_cursor, _deadline} = pause_head(0, 300)
      {:ok, %Cursor{paused_until: nil}} = Cursor.resume(Cursor.default_head_id())

      body =
        ctx.conn
        |> authed()
        |> bounded(deadline_ms: 0)
        |> get(~p"/overlay/head/changes?since=0")
        |> response(200)

      assert body =~ ~s("seq":#{first.seq})
      assert %Cursor{acked_seq: acked_seq} = Cursor.get()
      assert acked_seq == first.seq
    end

    # A pause that only guarded the next connect would leave a head that was
    # already streaming served for up to the response's fifteen minutes — and
    # the S9 live-fire can only be run against a head that IS connected, so it
    # would be measuring nothing. Ending the response is the outage.
    test "a pause ends the response a head is already being served on", ctx do
      {node, _grant} = user_node_fixture(ctx.scope)
      first = change(node, 1)
      {_cursor, _deadline} = pause_head(0, 30)

      body =
        ctx.conn
        |> authed()
        |> bounded(deadline_ms: 0)
        |> get(~p"/overlay/head/changes?since=#{first.seq - 1}")
        |> response(503)

      refute body =~ ~s("seq":#{first.seq})
    end

    # The refusal reaches an open stream through the emitter, which is the only
    # thing running once the 200 is on the wire. Nothing may be chunked after
    # it, and nothing may be acked: a change the head was refused is a change
    # it has not seen.
    test "a change that lands during a pause is neither served nor acked", ctx do
      {node, _grant} = user_node_fixture(ctx.scope)
      _served = change(node, 1)
      {_cursor, _deadline} = pause_head(1, 30)
      missed = change(node, 2)

      ctx.conn
      |> authed()
      |> bounded(deadline_ms: 0)
      |> get(~p"/overlay/head/changes?since=1")
      |> json_response(503)

      assert %Cursor{acked_seq: 1} = Cursor.get()
      assert Store.tail() == missed.seq
    end

    # The pause is the change stream's own, and the head's other three routes
    # are how it recovers: refusing them too would turn a simulated outage into
    # a real one.
    test "a pause is the change stream's alone", ctx do
      {node, _grant} = user_node_fixture(ctx.scope)
      assert :ok = perform_job(RenderWorker, %{"node_id" => node.id})
      {_cursor, _deadline} = pause_head(0, 300)

      assert ctx.conn
             |> authed()
             |> get(~p"/overlay/head/world/#{node.head_node_id}")
             |> json_response(200)

      assert ctx.conn
             |> authed()
             |> post(~p"/overlay/head/register", registration(issued(ctx.scope)))
             |> json_response(200)
    end
  end

  describe "register/2" do
    test "binds the node and answers a null World until the render lands", ctx do
      body = registration(issued(ctx.scope))

      answer =
        ctx.conn |> authed() |> post(~p"/overlay/head/register", body) |> json_response(200)

      assert is_binary(answer["node_id"])
      assert answer["world"] == nil

      # The grant is deferred to the `:overlay` queue and the render follows it —
      # one recursive drain runs both.
      Oban.drain_queue(queue: :overlay, with_recursion: true, with_safety: false)

      again = ctx.conn |> authed() |> post(~p"/overlay/head/register", body) |> json_response(200)

      assert again["node_id"] == answer["node_id"]
      assert again["world"]["head_node_id"] == body["head_node_id"]
      assert again["world"]["revision"] == 1
    end

    test "still answers JSON for a head that asks for exactly application/json", ctx do
      body = registration(issued(ctx.scope))

      conn =
        ctx.conn
        |> authed()
        |> put_req_header("accept", "application/json")
        |> post(~p"/overlay/head/register", body)

      assert ["application/json" <> _charset] = get_resp_header(conn, "content-type")
      assert json_response(conn, 200)["world"] == nil
    end

    test "an unknown pre-auth key is a 404", ctx do
      body = registration(issued(ctx.scope), %{"preauth_key_id" => "pk-nobody"})

      assert %{"error" => "unknown_key"} =
               ctx.conn
               |> authed()
               |> post(~p"/overlay/head/register", body)
               |> json_response(404)
    end

    test "a pre-auth key past its ten minutes is spent, not retryable", ctx do
      enrollment = issued(ctx.scope, DateTime.add(DateTime.utc_now(), -60, :second))

      assert %{"error" => "expired"} =
               ctx.conn
               |> authed()
               |> post(~p"/overlay/head/register", registration(enrollment))
               |> json_response(410)
    end

    test "a second machine holding the key compromises the enrollment", ctx do
      enrollment = issued(ctx.scope)
      first = registration(enrollment)

      assert ctx.conn |> authed() |> post(~p"/overlay/head/register", first) |> json_response(200)

      impostor = registration(enrollment, %{"preauth_key_id" => first["preauth_key_id"]})

      assert %{"error" => "compromised"} =
               ctx.conn
               |> authed()
               |> post(~p"/overlay/head/register", impostor)
               |> json_response(403)
    end

    test "a registration whose node has since been revoked is refused", ctx do
      stub_head!()
      enrollment = issued(ctx.scope)
      body = registration(enrollment)

      answer =
        ctx.conn |> authed() |> post(~p"/overlay/head/register", body) |> json_response(200)

      node = Repo.get!(Node, answer["node_id"])

      # OVL-HARDEN-01 slice 3: revoking a node before its grant lands is slice
      # 3's pending-revoke door. Drain the `:overlay` queue so the node is
      # granted and the existing `granted_in/2`-gated revoke applies.
      Oban.drain_queue(queue: :overlay, with_recursion: true, with_safety: false)
      {:ok, _node} = Overlay.revoke_node(ctx.scope, node, network_of(ctx.scope), "seized")

      assert %{"error" => "refused"} =
               ctx.conn
               |> authed()
               |> post(~p"/overlay/head/register", body)
               |> json_response(409)
    end

    defp register(ctx, body),
      do: ctx.conn |> authed() |> post(~p"/overlay/head/register", body)

    test "a person removed since the key was minted is refused, first time and again", ctx do
      stub_head!()
      enrollment = issued(ctx.scope)
      body = registration(enrollment)
      {:ok, _ended} = Overlay.end_membership(person_of(ctx.scope), network_of(ctx.scope))

      for _attempt <- 1..2 do
        assert ctx |> register(body) |> json_response(409) == %{"error" => "not_in_network"}
      end

      assert %Enrollment{state: :issued, node_id: nil} = Repo.reload!(enrollment)
      refute Repo.get_by(Node, head_node_id: body["head_node_id"])
    end

    for field <- ["node_key", "head_node_id"] do
      test "a #{field} another node holds is refused, and the key is not spent", ctx do
        first = registration(issued(ctx.scope))
        assert %{"node_id" => node_id} = ctx |> register(first) |> json_response(200)

        enrollment = issued(ctx.scope)
        field = unquote(field)
        taken = registration(enrollment, %{field => first[field]})
        assert ctx |> register(taken) |> json_response(409) == %{"error" => "conflict"}

        # Nothing was kept of it, so the machine can register under its own.
        assert %Enrollment{state: :issued, node_id: nil} = Repo.reload!(enrollment)
        own = registration(enrollment)
        assert %{"node_id" => other_id} = ctx |> register(own) |> json_response(200)
        refute other_id == node_id

        # And each registration sent again is still itself.
        assert %{"node_id" => ^node_id} = ctx |> register(first) |> json_response(200)
        assert %{"node_id" => ^other_id} = ctx |> register(own) |> json_response(200)
      end
    end

    test "a retry under a head node id another node holds is refused, and one under its own is not",
         ctx do
      held = registration(issued(ctx.scope))
      assert ctx |> register(held) |> json_response(200)

      body = registration(issued(ctx.scope))
      assert %{"node_id" => node_id} = ctx |> register(body) |> json_response(200)

      taken = %{body | "head_node_id" => held["head_node_id"]}
      assert ctx |> register(taken) |> json_response(409) == %{"error" => "conflict"}
      assert Repo.get!(Node, node_id).head_node_id == body["head_node_id"]

      retried = %{body | "head_node_id" => "hn-#{unique()}"}
      assert %{"node_id" => ^node_id} = ctx |> register(retried) |> json_response(200)
    end

    test "a body missing a field the contract names is answered, not raised", ctx do
      full = registration(issued(ctx.scope))

      for missing <- ~w(preauth_key_id node_key machine_key head_node_id) do
        assert %{"error" => "invalid_request"} =
                 ctx.conn
                 |> authed()
                 |> post(~p"/overlay/head/register", Map.delete(full, missing))
                 |> json_response(422)
      end
    end

    # The contract names four fields and the controller reads four fields. A
    # head that grows a fifth is not a bad request and must not be able to
    # smuggle one into the callback either: what is not named is dropped.
    test "a field the contract does not name is dropped, not carried", ctx do
      named = registration(issued(ctx.scope))
      extra = Map.merge(named, %{"name" => "impostor", "status" => "revoked"})

      answer =
        ctx.conn |> authed() |> post(~p"/overlay/head/register", extra) |> json_response(200)

      node = Repo.get!(Node, answer["node_id"])

      assert node.head_node_id == named["head_node_id"]
      assert node.status == :active
      refute node.name == "impostor"

      # And the callback is still idempotent by the four fields the contract
      # names: the same body without the extras is the same registration.
      again =
        ctx.conn |> authed() |> post(~p"/overlay/head/register", named) |> json_response(200)

      assert again["node_id"] == answer["node_id"]
    end

    # `computer_listener` is the one optional field, and typed: `true` marks the
    # session, absent or `false` is every other listener's call, and anything
    # else must not read as unmarked.
    test "a key that is not a computer's is a 409 on a marked session", ctx do
      body = registration(issued(ctx.scope))

      assert %{"error" => "not_a_computer"} =
               ctx.conn
               |> authed()
               |> post(~p"/overlay/head/register", Map.put(body, "computer_listener", true))
               |> json_response(409)

      assert ctx.conn
             |> authed()
             |> post(~p"/overlay/head/register", Map.put(body, "computer_listener", false))
             |> json_response(200)
    end

    test "a computer_listener that is not a boolean is refused", ctx do
      body = registration(issued(ctx.scope))

      for value <- ["true", "", 1, nil, %{}, []] do
        assert %{"error" => "invalid_request"} =
                 ctx.conn
                 |> authed()
                 |> put_req_header("content-type", "application/json")
                 |> post(
                   ~p"/overlay/head/register",
                   Jason.encode!(Map.put(body, "computer_listener", value))
                 )
                 |> json_response(422)
      end
    end

    test "a field that is present but not a string is refused too", ctx do
      body = registration(issued(ctx.scope), %{"node_key" => 7})

      assert %{"error" => "invalid_request"} =
               ctx.conn
               |> authed()
               |> post(~p"/overlay/head/register", body)
               |> json_response(422)
    end
  end

  describe "rotate/2" do
    setup ctx do
      enrollment = issued(ctx.scope)
      body = registration(enrollment)

      answer =
        ctx.conn |> authed() |> post(~p"/overlay/head/register", body) |> json_response(200)

      Map.merge(ctx, %{node_id: answer["node_id"], registration: body})
    end

    test "records the rotation and repeats itself without complaint", ctx do
      body = %{
        "head_node_id" => ctx.registration["head_node_id"],
        "old_key" => ctx.registration["node_key"],
        "new_key" => "nodekey:#{unique()}"
      }

      assert ctx.conn |> authed() |> post(~p"/overlay/head/rotate", body) |> response(204) == ""
      assert ctx.conn |> authed() |> post(~p"/overlay/head/rotate", body) |> response(204) == ""
    end

    defp rotate(ctx, registration, old_key, new_key) do
      body = %{
        "head_node_id" => registration["head_node_id"],
        "old_key" => old_key,
        "new_key" => new_key
      }

      ctx.conn |> authed() |> post(~p"/overlay/head/rotate", body)
    end

    # A node of the scope's organization, registered as the head registers one.
    defp registered_node(ctx, scope) do
      body = registration(issued(scope))

      assert %{"node_id" => id} =
               ctx.conn
               |> authed()
               |> post(~p"/overlay/head/register", body)
               |> json_response(200)

      {id, body}
    end

    # Everything a rotation writes: the nodes' events, their keys and renders.
    defp recorded do
      %{
        events: Repo.aggregate(NodeEvent, :count),
        keys:
          Repo.all(
            from(key in NodeKey,
              order_by: [key.node_id, key.active_from],
              select: {key.id, key.node_id, key.node_key, key.active_from, key.active_until}
            )
          ),
        renders: length(all_enqueued(worker: RenderWorker))
      }
    end

    defp tenant do
      {:ok, tenant, _credential} = Tenants.create("tenant-#{unique()}")
      tenant.id
    end

    # A person and their organization, both the tenant's.
    defp scope_in(tenant_id) do
      scope = overlay_scope_fixture()

      for {schema, id} <- [{Network, network_of(scope).id}, {Subject, person_of(scope).id}] do
        {1, _none} =
          Repo.update_all(from(row in schema, where: row.id == ^id), set: [tenant_id: tenant_id])
      end

      scope
    end

    test "a rotation to the key the node has is a 204, and records nothing", ctx do
      open = ctx.registration["node_key"]
      before = recorded()

      # Whichever key it says it is from: the node is where it asks it to be.
      for old_key <- [open, "nodekey:#{unique()}"] do
        assert ctx |> rotate(ctx.registration, old_key, open) |> response(204) == ""
      end

      assert recorded() == before
    end

    test "a rotation to a key on record is a 409 that says not whose, and records nothing",
         ctx do
      stub_head!()
      ours = tenant()
      scope = scope_in(ours)
      stranger = scope_in(tenant())

      {_id, node} = registered_node(ctx, scope)
      {_id, neighbour} = registered_node(ctx, scope)
      {_id, in_sister} = registered_node(ctx, scope_in(ours))
      {_id, in_stranger} = registered_node(ctx, stranger)

      {_id, moved} = registered_node(ctx, stranger)
      moved_to = "nodekey:#{unique()}"
      assert ctx |> rotate(moved, moved["node_key"], moved_to) |> response(204)

      {removed_id, removed} = registered_node(ctx, scope)
      Oban.drain_queue(queue: :overlay, with_recursion: true, with_safety: false)

      {:ok, %Node{status: :revoked}} =
        Overlay.revoke_node(scope, Repo.get!(Node, removed_id), network_of(scope), "removed")

      first = node["node_key"]
      open = "nodekey:#{unique()}"
      assert ctx |> rotate(node, first, open) |> response(204)

      on_record = %{
        "another node's of the organization" => neighbour["node_key"],
        "another node's of the tenant, in another organization" => in_sister["node_key"],
        "another node's, of another tenant" => in_stranger["node_key"],
        "one another node has moved on from" => moved["node_key"],
        "one another node has moved to" => moved_to,
        "a removed node's" => removed["node_key"],
        "one the node itself has moved on from" => first
      }

      before = recorded()

      answers =
        for {whose, key} <- on_record do
          answer = rotate(ctx, node, open, key)
          assert json_response(answer, 409) == %{"error" => "conflict"}, whose
          assert recorded() == before, whose
          answer.resp_body
        end

      assert [_one_answer] = Enum.uniq(answers)

      # The node is where it was, and moves on to a key nobody has had.
      next = "nodekey:#{unique()}"
      assert ctx |> rotate(node, open, next) |> response(204)
      assert %NodeKey{active_until: nil} = Repo.get_by!(NodeKey, node_key: next)
    end

    test "a rotation from a key the node does not have, to any key other than the one it has, is refused",
         ctx do
      {_id, other} = registered_node(ctx, ctx.scope)
      first = ctx.registration["node_key"]
      assert ctx |> rotate(ctx.registration, first, "nodekey:#{unique()}") |> response(204)
      before = recorded()

      for old_key <- [first, other["node_key"], "nodekey:#{unique()}"],
          new_key <- [other["node_key"], "nodekey:#{unique()}"] do
        assert ctx |> rotate(ctx.registration, old_key, new_key) |> json_response(409) ==
                 %{"error" => "refused"}
      end

      assert recorded() == before
    end

    # A key that would close before it opened is an invalid row, and no unique
    # constraint is what refuses it.
    test "an invalid row that is no conflict is not answered as one", ctx do
      open = "nodekey:#{unique()}"

      {:ok, _appended} =
        Ledger.append_now(
          Repo,
          NodeEvent.ledger_spec(),
          ctx.node_id,
          Actor.system(:overlay_head),
          [
            %{
              kind: "key_rotated",
              payload: %{"old_key" => ctx.registration["node_key"], "new_key" => open},
              occurred_at: DateTime.add(DateTime.utc_now(), 60, :second)
            }
          ]
        )

      before = recorded()

      assert_raise RuntimeError, ~r/a rotation was not recorded/, fn ->
        rotate(ctx, ctx.registration, open, "nodekey:#{unique()}")
      end

      assert recorded() == before

      # One that is a conflict too is answered as the conflict.
      {_id, other} = registered_node(ctx, ctx.scope)
      before = recorded()

      assert ctx |> rotate(ctx.registration, open, other["node_key"]) |> json_response(409) ==
               %{"error" => "conflict"}

      assert recorded() == before
    end

    test "a head node id nobody carries is a 404", ctx do
      body = %{"head_node_id" => "hn-nobody", "old_key" => "a", "new_key" => "b"}

      assert %{"error" => "unknown_node"} =
               ctx.conn |> authed() |> post(~p"/overlay/head/rotate", body) |> json_response(404)
    end

    test "a rotation computed against a key the node has moved on from is refused", ctx do
      body = %{
        "head_node_id" => ctx.registration["head_node_id"],
        "old_key" => "nodekey:someone-elses",
        "new_key" => "nodekey:#{unique()}"
      }

      assert %{"error" => "refused"} =
               ctx.conn |> authed() |> post(~p"/overlay/head/rotate", body) |> json_response(409)
    end

    test "a body missing a field the contract names is answered, not raised", ctx do
      full = %{
        "head_node_id" => ctx.registration["head_node_id"],
        "old_key" => ctx.registration["node_key"],
        "new_key" => "nodekey:#{unique()}"
      }

      for missing <- ~w(head_node_id old_key new_key) do
        assert %{"error" => "invalid_request"} =
                 ctx.conn
                 |> authed()
                 |> post(~p"/overlay/head/rotate", Map.delete(full, missing))
                 |> json_response(422)
      end
    end
  end
end
