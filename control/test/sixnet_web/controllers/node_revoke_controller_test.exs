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

  defp address, do: {198, 51, 100, rem(System.unique_integer([:positive]), 250) + 1}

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
    test "the same work: one read by the key, one comparison, no lock and no write", ctx do
      for body <- [wrong(ctx.node), %{node_id: UUIDv7.generate(), credential: ctx.credential}] do
        {queries, verifications} = work(fn -> assert answer(address(), body) == @unauthorized end)

        assert [query] = queries, inspect(body)
        assert query =~ ~r/^SELECT .* FROM "nodes" AS \w+ WHERE \(\w+\."id" = \$1\)$/s
        refute query =~ ~r/FOR UPDATE|FOR SHARE|pg_advisory/i
        assert verifications == 1, inspect({verifications, body})
      end

      # An id that is not one is not looked for, and is compared all the same.
      {queries, verifications} =
        work(fn ->
          assert answer(address(), %{node_id: "not-a-uuid", credential: "x"}) == @unauthorized
        end)

      assert {queries, verifications} == {[], 1}

      # Counted out, it is the same work again: the count bounds none of it.
      from = address()
      empty(from, ctx.node)

      {queries, verifications} =
        work(fn -> assert answer(from, wrong(ctx.node)) == @counted_out end)

      assert {length(queries), verifications} == {1, 1}
    end
  end

  test "a failure writes no line for a caller to fill a disk with", ctx do
    level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: level) end)

    log =
      capture_log(fn ->
        from = address()
        for _ <- 1..8, do: leave(from, wrong(ctx.node))
        leave(from, %{node_id: UUIDv7.generate(), credential: "x"})
        leave(from, %{node_id: "not-a-uuid", credential: "x"})
      end)

    assert log == ""

    # It is this route that is quiet, and not the service.
    assert capture_log(fn -> get(build_conn(), "/healthz") end) =~ "GET /healthz"
  end

  # The statements a request made, and how often it compared a credential.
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
    target = {Sixnet.Overlay.Credentials, :verify, 2}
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
