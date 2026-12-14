defmodule SixnetWeb.Plugs.OverlayHeadRateLimit do
  @moduledoc """
  Per-TCP-peer token bucket for `/overlay/head/*`.

  It runs BEFORE `SixnetWeb.Plugs.OverlayHeadAuth`, which is the whole
  point: the secret comparison is the expensive half and an unauthenticated
  caller must not be able to make the app do it as fast as it can send. The
  bucket is generous — one head calls this endpoint, with a long poll it
  reconnects every fifteen minutes and a callback per node join — so anything
  it catches is by construction not the head.

  Keyed on the TCP peer and never on a forwarding header, exactly as
  `SixnetWeb.Plugs.EmailWebhookRateLimit` is: a key the caller can set is
  not a rate limit. In production Caddy and kamal-proxy are the app's peer, so
  this behaves as one shared bucket for everything arriving through the edge —
  which for an endpoint with exactly one legitimate caller is what is wanted.
  """

  import Plug.Conn

  alias SixnetWeb.OverlayHeadRateLimiter

  def init(opts), do: opts

  def call(conn, _opts) do
    case OverlayHeadRateLimiter.allow?(peer_address(conn)) do
      :allow ->
        conn

      :deny ->
        conn
        |> put_resp_content_type("application/json")
        |> put_resp_header("retry-after", "60")
        |> send_resp(429, Jason.encode!(%{error: "rate_limited"}))
        |> halt()
    end
  end

  defp peer_address(conn) do
    case get_peer_data(conn) do
      %{address: address} -> address
      _peer_data -> :unknown_peer
    end
  end
end
