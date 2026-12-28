defmodule SixnetWeb.NodeRevokeControllerTest do
  # It sets the limiter's policy, which every caller of it reads.
  use SixnetWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import Sixnet.OverlayFixtures

  alias Sixnet.Overlay.Node
  alias Sixnet.Repo
  alias SixnetWeb.NodeRevokeRateLimiter

  @route "/overlay/self/revoke"
  @limiter NodeRevokeRateLimiter

  # Three failures to an address, and time held still so that none comes back.
  setup do
    policy = Application.get_env(:sixnet, @limiter)
    on_exit(fn -> Application.put_env(:sixnet, @limiter, policy) end)

    Application.put_env(:sixnet, @limiter,
      capacity: 3,
      refill_window_ms: 60_000,
      clock: fn -> 0 end
    )

    scope = overlay_scope_fixture()
    {node, _grant, credential} = credentialled_node_fixture(scope)
    %{node: node, credential: credential, from: address()}
  end

  # An address no other request in this run has come from. The limiter is one
  # process for the whole run and time stands still in it, so a count that
  # one test emptied stays empty for any that came from the same address.
  defp address do
    n = System.unique_integer([:positive, :monotonic])
    {10, rem(div(n, 62_500), 250), rem(div(n, 250), 250), rem(n, 250) + 1}
  end

  defp leave(from, body) do
    %{build_conn() | remote_ip: from}
    |> put_req_header("content-type", "application/json")
    |> post(@route, Jason.encode!(body))
  end

  defp answer(from, body) do
    conn = leave(from, body)
    {conn.status, Jason.decode!(conn.resp_body)}
  end

  @revoked {200, %{"status" => "revoked"}}
  @unauthorized {401, %{"error" => "unauthorized"}}
  @counted_out {429, %{"error" => "rate_limited"}}

  defp wrong(node),
    do: %{node_id: node.id, credential: "not-the-credential-of-this-node-or-any-other"}

  defp empty(from, node) do
    for _ <- 1..3, do: assert(answer(from, wrong(node)) == @unauthorized)
    assert answer(from, wrong(node)) == @counted_out
  end

  test "a failure is counted: 401 while the count lasts, then 429", ctx do
    empty(ctx.from, ctx.node)
    assert answer(ctx.from, wrong(ctx.node)) == @counted_out
    assert %Node{status: :active} = Repo.reload!(ctx.node)

    # Another address has its own.
    assert answer(address(), wrong(ctx.node)) == @unauthorized
  end

  # The defect this order mends: a stranger without a credential emptied the
  # count for an address, and no device behind that address could leave.
  test "a node with its credential is never counted out, whatever the count holds", ctx do
    empty(ctx.from, ctx.node)

    assert answer(ctx.from, %{node_id: ctx.node.id, credential: ctx.credential}) == @revoked
    assert %Node{status: :revoked} = Repo.reload!(ctx.node)

    # Nor is it when it asks again, as a retry does.
    assert answer(ctx.from, %{node_id: ctx.node.id, credential: ctx.credential}) == @revoked
    # The count is as empty as it was, for what fails.
    assert answer(ctx.from, wrong(ctx.node)) == @counted_out
  end

  test "a withdrawal that is made spends nothing of the count", ctx do
    good = %{node_id: ctx.node.id, credential: ctx.credential}
    for _ <- 1..10, do: assert(answer(ctx.from, good) == @revoked)

    # All three failures are still there.
    empty(ctx.from, ctx.node)
  end

  describe "a failure is the same whether there is such a node or not:" do
    test "the same status and body, and each is counted", ctx do
      bodies = [
        wrong(ctx.node),
        %{node_id: UUIDv7.generate(), credential: ctx.credential},
        %{node_id: "not-a-uuid", credential: ctx.credential},
        %{node_id: ctx.node.id},
        %{credential: ctx.credential},
        %{node_id: [ctx.node.id], credential: ctx.credential},
        %{}
      ]

      for body <- bodies do
        from = address()
        for _ <- 1..3, do: assert(answer(from, body) == @unauthorized, inspect(body))
        assert answer(from, body) == @counted_out, inspect(body)
      end

      assert %Node{status: :active} = Repo.reload!(ctx.node)
    end

    # What a request costs before its credential is known to be good: one read
    # of the node by its key and one comparison, and nothing heavier. The
    # limiter no longer stands in front of this, so this is all there is to
    # bound it.
    test "the same work: one read by the key, one hash, no lock and no write", ctx do
      # A node that was enrolled and never issued a credential.
      {bare, _grant} = user_node_fixture(overlay_scope_fixture())
      assert bare.node_credential_hash == nil

      bodies = [
        wrong(ctx.node),
        %{node_id: UUIDv7.generate(), credential: ctx.credential},
        %{node_id: bare.id, credential: ctx.credential}
      ]

      for body <- bodies do
        {queries, hashes} = work(fn -> assert answer(address(), body) == @unauthorized end)

        assert [query] = queries, inspect(body)
        assert query =~ ~r/^SELECT .* FROM "nodes" AS \w+ WHERE \(\w+\."id" = \$1\)$/s
        refute query =~ ~r/FOR UPDATE|FOR SHARE|pg_advisory/i
        assert hashes == 1, inspect({hashes, body})
      end

      # An id that is not one is not looked for, and is hashed all the same.
      {queries, hashes} =
        work(fn ->
          assert answer(address(), %{node_id: "not-a-uuid", credential: "x"}) == @unauthorized
        end)

      assert {queries, hashes} == {[], 1}

      # Counted out, it is the same work again: the count bounds none of it.
      from = address()
      empty(from, ctx.node)

      {queries, hashes} =
        work(fn -> assert answer(from, wrong(ctx.node)) == @counted_out end)

      assert {length(queries), hashes} == {1, 1}
    end

    # What is hashed is what the sender chose to send, so there is a longest.
    test "a credential longer than any is a failure, counted, and is not read or hashed", ctx do
      longest = String.duplicate("c", 512)
      too_long = longest <> "c"

      for id <- [ctx.node.id, UUIDv7.generate(), "not-a-uuid"] do
        body = %{node_id: id, credential: too_long}
        from = address()

        assert work(fn -> assert answer(from, body) == @unauthorized end) == {[], 0}
        for _ <- 1..2, do: assert(answer(from, body) == @unauthorized)
        assert answer(from, body) == @counted_out
      end

      # The longest that is one is looked at as any other.
      {queries, hashes} =
        work(fn ->
          assert answer(address(), %{node_id: ctx.node.id, credential: longest}) == @unauthorized
        end)

      assert {length(queries), hashes} == {1, 1}
      assert %Node{status: :active} = Repo.reload!(ctx.node)
    end
  end

  # A revoked node keeps its hash, so its credential is good for as long as
  # the row is, and nothing counts a good credential. Asked again, it must
  # not cost the transaction and the locks a revocation takes.
  test "a node that is revoked already is answered from the one read, however often", ctx do
    good = %{node_id: ctx.node.id, credential: ctx.credential}

    # The withdrawal itself: more than a read.
    {queries, _hashes} = work(fn -> assert answer(ctx.from, good) == @revoked end)
    assert length(queries) > 1
    assert Enum.any?(queries, &(&1 =~ "pg_advisory_xact_lock"))
    assert %Node{status: :revoked} = Repo.reload!(ctx.node)

    for _ <- 1..5 do
      {queries, hashes} = work(fn -> assert answer(ctx.from, good) == @revoked end)

      assert [query] = queries
      assert query =~ ~r/^SELECT .* FROM "nodes" AS \w+ WHERE \(\w+\."id" = \$1\)$/s
      assert hashes == 1
    end

    # A wrong credential for it is a failure as for any node.
    assert answer(ctx.from, wrong(ctx.node)) == @unauthorized
  end

  describe "the route's requests are not logged," do
    setup do
      level = Logger.level()
      Logger.configure(level: :info)
      on_exit(fn -> Logger.configure(level: level) end)
    end

    test "made or refused", ctx do
      log =
        capture_log(fn ->
          from = address()
          for _ <- 1..8, do: leave(from, wrong(ctx.node))
          leave(from, %{node_id: UUIDv7.generate(), credential: "x"})
          leave(from, %{node_id: "not-a-uuid", credential: "x"})
          leave(from, %{node_id: ctx.node.id, credential: ctx.credential})
        end)

      assert log == ""
    end

    # The router knows the route by its segments, decoded. Known by the
    # spelling of its path, each of these would reach it and be logged.
    test "however the path is spelled", ctx do
      for path <- [
            "/overlay/self/revoke",
            "/overlay/self/revoke/",
            "//overlay/self/revoke",
            "/overlay/self//revoke",
            "/overlay/self/%72evoke",
            "/%6Fverlay/%73elf/%72%65voke//"
          ] do
        {conn, log} = with_log(fn -> spelled(path, address(), wrong(ctx.node)) end)

        # It is the route that answered.
        assert {conn.status, Jason.decode!(conn.resp_body)} == @unauthorized, path
        assert log == "", path
      end
    end

    # It is this route that is quiet, and not the service: any other request
    # has its two lines, one that is no route's among them.
    test "and every other request is", ctx do
      assert capture_log(fn -> get(build_conn(), "/healthz") end) =~ "GET /healthz"

      for path <- [
            "/overlay/self/revoke/more",
            "/overlay/self",
            "/overlay/self/revok",
            "/overlay/self/%zzrevoke",
            "/x/overlay/self/revoke"
          ] do
        {conn, log} = with_log(fn -> spelled(path, address(), wrong(ctx.node)) end)

        assert conn.status in [400, 404], path
        assert log =~ "POST #{path}", path
        assert log =~ "Sent #{conn.status}", path
      end
    end
  end

  # A request as the web server hands one over: the path as it was sent, and
  # its segments as the server splits them, with the empty ones dropped.
  defp spelled(path, from, body) do
    conn =
      :post
      |> Plug.Test.conn("/", Jason.encode!(body))
      |> put_req_header("content-type", "application/json")

    conn = %{
      conn
      | remote_ip: from,
        request_path: path,
        path_info: for(segment <- :binary.split(path, "/", [:global]), segment != "", do: segment)
    }

    try do
      SixnetWeb.Endpoint.call(conn, SixnetWeb.Endpoint.init([]))
    rescue
      error in [Plug.Conn.WrapperError] ->
        # What the server makes of an error raised on the way: its status.
        %{error.conn | status: Plug.Exception.status(error.reason)}
    end
  end

  # The statements a request made, and how often it hashed a credential. The
  # hash is what a comparison costs, and is counted where it is made: a
  # comparison that returned without one would be told apart by its time.
  defp work(request) do
    test = self()
    handler = {__MODULE__, make_ref()}

    :telemetry.attach(
      handler,
      [:sixnet, :repo, :query],
      fn _event, _measurements, %{query: query}, _config -> send(test, {:query, query}) end,
      nil
    )

    # A process is not sent the trace of its own calls, so another counts them.
    tracer = spawn_link(fn -> count_calls(test, 0) end)
    target = {Sixnet.Overlay.Credentials, :hash, 1}
    Code.ensure_loaded!(Sixnet.Overlay.Credentials)
    assert :erlang.trace_pattern(target, true, [:local]) == 1
    :erlang.trace(self(), true, [:call, {:tracer, tracer}])

    try do
      request.()
    after
      :erlang.trace(self(), false, [:call])
      :erlang.trace_pattern(target, false, [:local])
      :telemetry.detach(handler)
    end

    delivery = :erlang.trace_delivered(self())
    assert_receive {:trace_delivered, _pid, ^delivery}
    send(tracer, :count)
    assert_receive {:calls, calls}

    {queries(), calls}
  end

  defp count_calls(test, count) do
    receive do
      {:trace, _pid, :call, _mfa} -> count_calls(test, count + 1)
      :count -> send(test, {:calls, count})
    end
  end

  defp queries do
    receive do
      {:query, query} -> [query | queries()]
    after
      0 -> []
    end
  end
end
