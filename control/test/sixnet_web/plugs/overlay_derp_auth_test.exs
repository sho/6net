defmodule SixnetWeb.Plugs.OverlayDerpAuthTest do
  @moduledoc """
  P11 (R4): the bearer check in front of `/overlay/derp/*`, its refusals
  bucket, and the per-instance limit behind it.
  """

  # Writes the application env and resets named limiter processes.
  use SixnetWeb.ConnCase, async: false

  import ExUnit.CaptureLog

  alias SixnetWeb.OverlayDerpRateLimiter
  alias SixnetWeb.OverlayDerpRefusalRateLimiter
  alias SixnetWeb.Plugs.OverlayDerpAuth
  alias SixnetWeb.Plugs.OverlayDerpRateLimit

  @secret String.duplicate("s", 48)
  @edge {10, 0, 0, 1}

  setup do
    overlay = Application.get_env(:sixnet, Sixnet.Overlay, [])
    refusals = Application.get_env(:sixnet, OverlayDerpRefusalRateLimiter)
    instances = Application.get_env(:sixnet, OverlayDerpRateLimiter)

    on_exit(fn ->
      Application.put_env(:sixnet, Sixnet.Overlay, overlay)
      Application.put_env(:sixnet, OverlayDerpRefusalRateLimiter, refusals)
      Application.put_env(:sixnet, OverlayDerpRateLimiter, instances)
      OverlayDerpRefusalRateLimiter.reset()
      OverlayDerpRateLimiter.reset()
    end)

    Application.put_env(
      :sixnet,
      Sixnet.Overlay,
      Keyword.put(overlay, :derp_secrets, %{"derp-1" => @secret})
    )

    # Time held still, so a burst is judged against capacity alone.
    Application.put_env(:sixnet, OverlayDerpRefusalRateLimiter,
      capacity: 3,
      refill_window_ms: 60_000,
      clock: fn -> 0 end
    )

    Application.put_env(:sixnet, OverlayDerpRateLimiter,
      capacity: 2,
      refill_window_ms: 60_000,
      clock: fn -> 0 end
    )

    OverlayDerpRefusalRateLimiter.reset()
    OverlayDerpRateLimiter.reset()
    :ok
  end

  defp call(opts) do
    conn =
      build_conn(:post, "/overlay/derp/authorize")
      |> Plug.Test.put_peer_data(%{address: @edge, port: 443, ssl_cert: nil})

    conn =
      Enum.reduce(opts, conn, fn
        {:instance, instance}, conn -> put_req_header(conn, "x-derp-instance", instance)
        {:bearer, bearer}, conn -> put_req_header(conn, "authorization", "Bearer " <> bearer)
      end)

    conn = OverlayDerpAuth.call(conn, [])
    if conn.halted, do: conn, else: OverlayDerpRateLimit.call(conn, [])
  end

  test "the relay's own instance and secret pass, with the instance and its region assigned" do
    conn = call(instance: "derp-1", bearer: @secret)
    refute conn.halted
    assert conn.assigns.derp_instance == "derp-1"
    assert conn.assigns.derp_region == 900
  end

  test "each instance is assigned the region its credential is bound to" do
    other = String.duplicate("t", 48)

    Application.put_env(
      :sixnet,
      Sixnet.Overlay,
      Keyword.merge(Application.get_env(:sixnet, Sixnet.Overlay),
        derp_secrets: %{"derp-1" => @secret, "derp-2" => other},
        derp_relay_regions: "derp-1=900;derp-2=901"
      )
    )

    assert call(instance: "derp-1", bearer: @secret).assigns.derp_region == 900
    assert call(instance: "derp-2", bearer: other).assigns.derp_region == 901

    capture_log(fn ->
      assert call(instance: "derp-2", bearer: @secret).status == 401
    end)
  end

  test "no bearer, a wrong one, or another instance's name is 401 and logged" do
    log =
      capture_log(fn ->
        assert call(instance: "derp-1").status == 401
        assert call(instance: "derp-1", bearer: "wrong").status == 401
        assert call(instance: "derp-2", bearer: @secret).status == 401
      end)

    assert log =~ "overlay derp plane refused a call"
  end

  test "once refusals empty the bucket they are 429 and unlogged, and the relay is still answered" do
    capture_log(fn ->
      for _attempt <- 1..3, do: assert(call(instance: "derp-1", bearer: "wrong").status == 401)
    end)

    log =
      capture_log(fn ->
        assert call(instance: "derp-1", bearer: "wrong").status == 429
      end)

    refute log =~ "refused"

    # The same TCP peer, the edge proxy, still carries the relay's calls.
    refute call(instance: "derp-1", bearer: @secret).halted
  end

  test "an authenticated call spends only its instance's bucket, never the refusals one" do
    for _call <- 1..2, do: refute(call(instance: "derp-1", bearer: @secret).halted)

    assert call(instance: "derp-1", bearer: @secret).status == 429
    assert OverlayDerpRefusalRateLimiter.allow?(@edge) == :allow
  end

  test "with no secret configured, every call is 404" do
    Application.put_env(
      :sixnet,
      Sixnet.Overlay,
      Keyword.put(Application.get_env(:sixnet, Sixnet.Overlay), :derp_secrets, %{})
    )

    assert call(instance: "derp-1", bearer: @secret).status == 404
    assert call([]).status == 404
  end
end
