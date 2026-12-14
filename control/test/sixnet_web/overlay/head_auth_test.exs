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

  @moduletag :capture_log

  setup do
    previous = Application.get_env(:sixnet, Sixnet.Overlay, [])
    on_exit(fn -> Application.put_env(:sixnet, Sixnet.Overlay, previous) end)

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

  # One head calls this endpoint, so the bucket is generous enough that it can
  # only ever catch something which is not the head. What it is there for is
  # the unauthenticated flood: the plug runs BEFORE the shared-secret check, so
  # a caller with no credential cannot spend the app's request pool guessing.
  describe "rate limiting" do
    setup do
      previous = Application.get_env(:sixnet, OverlayHeadRateLimiter, [])

      Application.put_env(:sixnet, OverlayHeadRateLimiter,
        capacity: 1,
        refill_window_ms: 60_000
      )

      :ok = OverlayHeadRateLimiter.reset()

      on_exit(fn ->
        Application.put_env(:sixnet, OverlayHeadRateLimiter, previous)
        :ok = OverlayHeadRateLimiter.reset()
      end)
    end

    test "a flood is refused before the secret is even read", %{conn: conn} do
      assert conn |> get(~p"/overlay/head/world/hn-1") |> json_response(401)

      assert %{"error" => "rate_limited"} =
               conn |> get(~p"/overlay/head/world/hn-1") |> json_response(429)
    end

    test "the refusal tells the caller when to come back", %{conn: conn} do
      assert conn |> get(~p"/overlay/head/world/hn-1") |> json_response(401)

      refused = get(conn, ~p"/overlay/head/world/hn-1")

      assert response(refused, 429)
      assert get_resp_header(refused, "retry-after") == ["60"]
    end
  end
end
