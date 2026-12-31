defmodule SixnetWeb.Overlay.HeadAuthTest do
  @moduledoc """
  The one thing standing in front of `/overlay/head/*`.

  `async: false` and nothing else would do: the case below is an installation
  with no `OVERLAY_HEAD_SHARED_SECRET`, and the only way to be that
  installation is to take the setting away from the whole VM for the length of
  the test.
  """

  use SixnetWeb.ConnCase, async: false

  import ExUnit.CaptureLog

  alias SixnetWeb.OverlayHeadRateLimiter
  alias SixnetWeb.OverlayHeadRefusalRateLimiter
  alias SixnetWeb.Plugs.OverlayHeadRateLimit

  @moduletag :capture_log

  # Two addresses a call can come from, neither of them the test's own.
  @here {192, 0, 2, 10}
  @there {192, 0, 2, 20}

  setup do
    previous = Application.get_env(:sixnet, Sixnet.Overlay, [])
    on_exit(fn -> Application.put_env(:sixnet, Sixnet.Overlay, previous) end)

    # The refusals below are from one address and spend one bucket.
    :ok = OverlayHeadRefusalRateLimiter.reset()

    %{previous: previous}
  end

  # Reading a missing secret as "no check" would turn an unset environment
  # variable into an open registration endpoint. Production refuses to boot
  # without one; a development checkout simply has no head channel.
  test "an installation with no shared secret admits nobody", %{conn: conn, previous: previous} do
    Application.put_env(
      :sixnet,
      Sixnet.Overlay,
      Keyword.delete(previous, :head_shared_secret)
    )

    assert conn
           |> put_req_header("authorization", "Bearer anything")
           |> get(~p"/overlay/head/world/hn-1")
           |> json_response(401)
  end

  test "an empty shared secret is no shared secret", %{conn: conn, previous: previous} do
    Application.put_env(
      :sixnet,
      Sixnet.Overlay,
      Keyword.put(previous, :head_shared_secret, "")
    )

    assert conn
           |> put_req_header("authorization", "Bearer ")
           |> get(~p"/overlay/head/world/hn-1")
           |> json_response(401)
  end

  # The scheme is part of the contract: a bare secret, or Basic, is not a
  # bearer and is not admitted by accident.
  test "only a Bearer credential is read", %{conn: conn, previous: previous} do
    secret = Keyword.fetch!(previous, :head_shared_secret)

    assert conn
           |> put_req_header("authorization", secret)
           |> get(~p"/overlay/head/world/hn-1")
           |> json_response(401)

    assert conn
           |> put_req_header("authorization", "Basic " <> Base.encode64(":" <> secret))
           |> get(~p"/overlay/head/world/hn-1")
           |> json_response(401)
  end

  # The scheme is case-sensitive on purpose. RFC 7235 says a client MAY send
  # `bearer`, and the one client here is a program we ship that sends `Bearer`:
  # admitting the other spelling would widen the surface to match a caller
  # that does not exist.
  test "the scheme is `Bearer`, not `bearer`", %{conn: conn, previous: previous} do
    secret = Keyword.fetch!(previous, :head_shared_secret)

    assert conn
           |> put_req_header("authorization", "bearer " <> secret)
           |> get(~p"/overlay/head/world/hn-1")
           |> json_response(401)
  end

  test "the configured secret is admitted", %{conn: conn, previous: previous} do
    secret = Keyword.fetch!(previous, :head_shared_secret)

    assert conn
           |> put_req_header("authorization", "Bearer " <> secret)
           |> get(~p"/overlay/head/world/hn-1")
           |> json_response(404)
  end

  # A refusal on this endpoint is either a misconfigured head or somebody
  # knocking, and neither is visible anywhere else: the head is not a browser
  # and there is no session, no organization and no audit trail behind it.
  describe "the log line" do
    test "names the caller and why it was refused", %{conn: conn} do
      log =
        capture_log(fn ->
          assert conn
                 |> put_req_header("authorization", "Bearer not-the-secret")
                 |> get(~p"/overlay/head/world/hn-1")
                 |> json_response(401)
        end)

      assert log =~ "overlay head channel refused a call"
      assert log =~ "remote_ip: 127.0.0.1"
      assert log =~ "no valid bearer"
    end

    test "says so when the refusal is our own missing configuration", ctx do
      Application.put_env(
        :sixnet,
        Sixnet.Overlay,
        Keyword.delete(ctx.previous, :head_shared_secret)
      )

      log =
        capture_log(fn ->
          assert ctx.conn
                 |> put_req_header("authorization", "Bearer anything")
                 |> get(~p"/overlay/head/world/hn-1")
                 |> json_response(401)
        end)

      assert log =~ "OVERLAY_HEAD_SHARED_SECRET is not configured"
      assert log =~ "remote_ip: 127.0.0.1"
    end
  end

  # The bearer is checked first. A call without it spends a bucket kept by
  # address, and a call with it spends the head's.
  describe "rate limiting" do
    setup %{previous: previous} do
      head = Application.get_env(:sixnet, OverlayHeadRateLimiter, [])
      refusals = Application.get_env(:sixnet, OverlayHeadRefusalRateLimiter, [])

      # Time held still, so a burst is judged against the capacity alone
      # however slowly the machine sends it.
      Application.put_env(:sixnet, OverlayHeadRateLimiter,
        capacity: 2,
        refill_window_ms: 60_000,
        clock: fn -> 0 end
      )

      Application.put_env(:sixnet, OverlayHeadRefusalRateLimiter,
        capacity: 3,
        refill_window_ms: 60_000,
        clock: fn -> 0 end
      )

      forget()

      on_exit(fn ->
        Application.put_env(:sixnet, OverlayHeadRateLimiter, head)
        Application.put_env(:sixnet, OverlayHeadRefusalRateLimiter, refusals)
        forget()
      end)

      %{secret: Keyword.fetch!(previous, :head_shared_secret)}
    end

    test "a caller without the secret is 401 while its bucket holds, then 429", %{conn: conn} do
      for _call <- 1..3 do
        assert conn |> get(~p"/overlay/head/world/hn-1") |> json_response(401)
      end

      refused = get(conn, ~p"/overlay/head/world/hn-1")

      assert %{"error" => "rate_limited"} = json_response(refused, 429)
      assert get_resp_header(refused, "retry-after") == ["60"]
    end

    test "a wrong secret spends the same bucket as none", %{conn: conn} do
      for _call <- 1..3 do
        assert conn
               |> put_req_header("authorization", "Bearer not-the-secret")
               |> get(~p"/overlay/head/world/hn-1")
               |> json_response(401)
      end

      assert conn |> get(~p"/overlay/head/world/hn-1") |> json_response(429)
    end

    test "refusals past the bucket are not warned of", %{conn: conn} do
      for _call <- 1..3, do: get(conn, ~p"/overlay/head/world/hn-1")

      log = capture_log(fn -> assert response(get(conn, ~p"/overlay/head/world/hn-1"), 429) end)

      refute log =~ "refused"
    end

    test "the refusal bucket goes by the TCP peer, and by no header", %{conn: conn} do
      for call <- 1..3 do
        assert %{conn | remote_ip: {198, 51, 100, call}}
               |> put_req_header("x-forwarded-for", "198.51.100.#{call}")
               |> get(~p"/overlay/head/world/hn-1")
               |> json_response(401)
      end

      assert %{conn | remote_ip: {198, 51, 100, 4}}
             |> put_req_header("x-forwarded-for", "198.51.100.4")
             |> put_req_header("x-real-ip", "198.51.100.4")
             |> put_req_header("forwarded", "for=198.51.100.4")
             |> get(~p"/overlay/head/world/hn-1")
             |> json_response(429)
    end

    test "a second address has a refusal bucket of its own", %{conn: conn} do
      for _call <- 1..3, do: conn |> from(@here) |> get(~p"/overlay/head/world/hn-1")

      assert conn |> from(@here) |> get(~p"/overlay/head/world/hn-1") |> json_response(429)

      for _call <- 1..3 do
        assert conn |> from(@there) |> get(~p"/overlay/head/world/hn-1") |> json_response(401)
      end

      assert conn |> from(@there) |> get(~p"/overlay/head/world/hn-1") |> json_response(429)
    end

    test "two heads at two addresses spend the one head bucket", ctx do
      assert ctx.conn
             |> from(@here)
             |> as_head(ctx.secret)
             |> get(~p"/overlay/head/world/hn-1")
             |> json_response(404)

      assert ctx.conn
             |> from(@there)
             |> as_head(ctx.secret)
             |> get(~p"/overlay/head/world/hn-1")
             |> json_response(404)

      for address <- [@here, @there] do
        assert ctx.conn
               |> from(address)
               |> as_head(ctx.secret)
               |> get(~p"/overlay/head/world/hn-1")
               |> json_response(429)
      end
    end

    # No secret is a refusal like any other: it spends the caller's bucket,
    # and past the bucket it is told to wait and is not warned of.
    test "an installation with no secret limits its refusals too", ctx do
      Application.put_env(
        :sixnet,
        Sixnet.Overlay,
        Keyword.delete(ctx.previous, :head_shared_secret)
      )

      for _call <- 1..3 do
        assert ctx.conn
               |> as_head(ctx.secret)
               |> get(~p"/overlay/head/world/hn-1")
               |> json_response(401)
      end

      log =
        capture_log(fn ->
          refused = ctx.conn |> as_head(ctx.secret) |> get(~p"/overlay/head/world/hn-1")

          assert %{"error" => "rate_limited"} = json_response(refused, 429)
          assert get_resp_header(refused, "retry-after") == ["60"]
        end)

      refute log =~ "refused"
    end

    test "a refused call spends nothing of the head's bucket", ctx do
      for _call <- 1..10, do: get(ctx.conn, ~p"/overlay/head/world/hn-1")

      assert ctx.conn |> get(~p"/overlay/head/world/hn-1") |> json_response(429)

      for _call <- 1..2 do
        assert ctx.conn
               |> as_head(ctx.secret)
               |> get(~p"/overlay/head/world/hn-1")
               |> json_response(404)
      end
    end

    test "the head spends nothing of the refusal bucket", ctx do
      for _call <- 1..2 do
        assert ctx.conn
               |> as_head(ctx.secret)
               |> get(~p"/overlay/head/world/hn-1")
               |> json_response(404)
      end

      # The head's two are spent, and all three of the address's are left.
      for _call <- 1..3 do
        assert ctx.conn |> get(~p"/overlay/head/world/hn-1") |> json_response(401)
      end
    end

    test "a head past its limit is 429 and told when to come back", ctx do
      for _call <- 1..2, do: ctx.conn |> as_head(ctx.secret) |> get(~p"/overlay/head/world/hn-1")

      refused = ctx.conn |> as_head(ctx.secret) |> get(~p"/overlay/head/world/hn-1")

      assert %{"error" => "rate_limited"} = json_response(refused, 429)
      assert get_resp_header(refused, "retry-after") == ["1"]
    end

    test "every route of the head's has both", ctx do
      for _call <- 1..3, do: get(ctx.conn, ~p"/overlay/head/world/hn-1")

      assert ctx.conn |> get(~p"/overlay/head/changes") |> response(429)
      assert ctx.conn |> post(~p"/overlay/head/register", %{}) |> response(429)
      assert ctx.conn |> post(~p"/overlay/head/rotate", %{}) |> response(429)

      for _call <- 1..2, do: ctx.conn |> as_head(ctx.secret) |> get(~p"/overlay/head/world/hn-1")

      assert ctx.conn
             |> as_head(ctx.secret)
             |> post(~p"/overlay/head/register", %{})
             |> response(429)

      assert ctx.conn
             |> as_head(ctx.secret)
             |> post(~p"/overlay/head/rotate", %{})
             |> response(429)

      assert ctx.conn |> as_head(ctx.secret) |> get(~p"/overlay/head/changes") |> response(429)
    end

    # Once a minute at most.
    test "a refused head is said once, with how many calls were refused", ctx do
      for _call <- 1..2, do: ctx.conn |> as_head(ctx.secret) |> get(~p"/overlay/head/world/hn-1")

      first =
        capture_log(fn ->
          ctx.conn |> as_head(ctx.secret) |> get(~p"/overlay/head/world/hn-1")
        end)

      assert first =~ "overlay head channel refused the head"
      assert first =~ "refused: 1 since this was last said"
      assert first =~ "path: /overlay/head/world/hn-1"

      rest =
        capture_log(fn ->
          for _call <- 1..5 do
            assert ctx.conn
                   |> as_head(ctx.secret)
                   |> get(~p"/overlay/head/world/hn-1")
                   |> response(429)
          end
        end)

      refute rest =~ "refused the head"
    end

    test "a refused head is said again a minute later, with what was refused meanwhile", ctx do
      for _call <- 1..2, do: ctx.conn |> as_head(ctx.secret) |> get(~p"/overlay/head/world/hn-1")

      capture_log(fn ->
        for _call <- 1..5,
            do: ctx.conn |> as_head(ctx.secret) |> get(~p"/overlay/head/world/hn-1")
      end)

      # Not before the minute is up.
      OverlayHeadRateLimit.said(System.monotonic_time(:millisecond) - 50_000)

      early =
        capture_log(fn ->
          ctx.conn |> as_head(ctx.secret) |> get(~p"/overlay/head/world/hn-1")
        end)

      refute early =~ "refused the head"

      OverlayHeadRateLimit.said(System.monotonic_time(:millisecond) - 60_000)

      again =
        capture_log(fn ->
          ctx.conn |> as_head(ctx.secret) |> get(~p"/overlay/head/world/hn-1")
        end)

      assert again =~ "refused: 6 since this was last said"
    end

    test "a head refused many times in the same instant is said once", ctx do
      for _call <- 1..2, do: OverlayHeadRateLimiter.allow?()

      for _time <- 1..10 do
        :ok = OverlayHeadRateLimit.prepare()

        log =
          capture_log(fn ->
            1..300
            |> Task.async_stream(
              fn _call -> assert OverlayHeadRateLimit.call(ctx.conn, []).status == 429 end,
              max_concurrency: 60
            )
            |> Stream.run()
          end)

        assert length(Regex.scan(~r/refused the head/, log)) == 1
      end
    end

    test "a call without the secret is never logged as the head refused", ctx do
      for _call <- 1..2, do: ctx.conn |> as_head(ctx.secret) |> get(~p"/overlay/head/world/hn-1")

      log =
        capture_log(fn -> for _call <- 1..10, do: get(ctx.conn, ~p"/overlay/head/world/hn-1") end)

      refute log =~ "refused the head"
    end
  end

  test "each bucket has the capacity config.exs gives it" do
    assert Application.get_env(:sixnet, OverlayHeadRateLimiter) ==
             [capacity: 6_000, refill_window_ms: 60_000]

    assert Application.get_env(:sixnet, OverlayHeadRefusalRateLimiter) ==
             [capacity: 30, refill_window_ms: 60_000]
  end

  defp as_head(conn, secret), do: put_req_header(conn, "authorization", "Bearer " <> secret)

  defp from(conn, address),
    do: Plug.Test.put_peer_data(conn, %{address: address, port: 443, ssl_cert: nil})

  defp forget do
    :ok = OverlayHeadRateLimiter.reset()
    :ok = OverlayHeadRefusalRateLimiter.reset()
    :ok = OverlayHeadRateLimit.prepare()
  end
end
