defmodule SixnetWeb.Plugs.OverlayDerpAuth do
  @moduledoc """
  What stands in front of `/overlay/derp/*`: the bearer a DERP instance
  presents, matched to the instance id it names.

  `OVERLAY_DERP_SECRET` holds one secret per DERP instance
  (`config/runtime.exs`). The relay names itself in `x-derp-instance` and
  presents its secret as a bearer; both must match.

  ## No secret, no plane

  With no secret configured every route answers 404, as if it did not exist,
  and the relay stays in its baseline profile. That is stage 0 of the
  rollout, and it is what a dev worktree and staging run until DA-3.

  ## The check reads nothing

  The comparison is `OverlayHeadAuth`'s: the sha256 of both sides, compared
  in constant time, so it is length-blind. An unknown instance id is compared
  against a secret of its own making, so the answer takes as long either
  way. No database is read, so the check needs no limiter in front of it.

  ## Refusals spend their own bucket

  A refused call spends `SixnetWeb.OverlayDerpRefusalRateLimiter`, keyed on
  the TCP peer, and only a refused call does. While that bucket holds, a
  refusal is 401 and logged with the peer; once it is empty, refusals are 429
  and are not logged. An authenticated call never touches it, so a flood of
  refusals through the edge proxy the relay also uses leaves the relay
  answered.

  The instance id goes on `conn.assigns.derp_instance` for
  `SixnetWeb.Plugs.OverlayDerpRateLimit`.

  ## The credential says which region

  Each instance serves one region (`Sixnet.Overlay.DerpRegions`), and it goes
  on `conn.assigns.derp_region`. `SixnetWeb.Overlay.DerpController` answers
  for that region and no other. It comes from the settings and never from the
  call, so a relay cannot be answered for a region by naming it.
  """

  @behaviour Plug

  import Plug.Conn

  require Logger

  alias Sixnet.Overlay.DerpRegions
  alias SixnetWeb.OverlayDerpRefusalRateLimiter

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    case secrets() do
      secrets when map_size(secrets) == 0 -> not_found(conn)
      secrets -> admit(conn, secrets)
    end
  end

  defp admit(conn, secrets) do
    instance = conn |> get_req_header("x-derp-instance") |> List.first()

    with true <- presented?(conn, secret_for(secrets, instance)),
         {:ok, region_id} <- DerpRegions.relay_region(instance) do
      conn
      |> assign(:derp_instance, instance)
      |> assign(:derp_region, region_id)
    else
      _refused -> refuse(conn)
    end
  end

  # An instance with no secret is compared against a fresh random one, which
  # no caller can present, so it costs what a known instance costs.
  defp secret_for(secrets, instance) do
    case Map.fetch(secrets, instance) do
      {:ok, secret} -> secret
      :error -> :crypto.strong_rand_bytes(32)
    end
  end

  defp presented?(conn, secret) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> presented] ->
        Plug.Crypto.secure_compare(
          :crypto.hash(:sha256, presented),
          :crypto.hash(:sha256, secret)
        )

      _absent ->
        false
    end
  end

  defp secrets, do: Application.get_env(:sixnet, Sixnet.Overlay, [])[:derp_secrets] || %{}

  defp refuse(conn) do
    case OverlayDerpRefusalRateLimiter.allow?(peer_address(conn)) do
      :allow ->
        Logger.warning(
          "overlay derp plane refused a call - no valid bearer for the instance named, " <>
            "remote_ip: #{remote_ip(conn)}, path: #{conn.request_path}"
        )

        halt_with(conn, 401, "unauthorized")

      :deny ->
        conn |> put_resp_header("retry-after", "60") |> halt_with(429, "rate_limited")
    end
  end

  defp not_found(conn), do: halt_with(conn, 404, "not_found")

  defp halt_with(conn, status, error) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(%{error: error}))
    |> halt()
  end

  defp peer_address(conn) do
    case get_peer_data(conn) do
      %{address: address} -> address
      _peer_data -> :unknown_peer
    end
  end

  defp remote_ip(conn), do: conn.remote_ip |> :inet.ntoa() |> to_string()
end
