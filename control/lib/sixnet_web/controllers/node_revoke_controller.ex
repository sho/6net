defmodule SixnetWeb.NodeRevokeController do
  use SixnetWeb, :controller

  alias Sixnet.Overlay
  alias SixnetWeb.NodeRevokeRateLimiter

  def revoke(conn, _params) do
    case NodeRevokeRateLimiter.allow?(conn.remote_ip) do
      :deny ->
        conn |> put_status(429) |> json(%{error: "rate_limited"})

      :allow ->
        case Overlay.self_revoke_node(conn.body_params["node_id"], conn.body_params["credential"]) do
          {:ok, :revoked} -> json(conn, %{status: "revoked"})
          {:error, :unauthorized} -> conn |> put_status(401) |> json(%{error: "unauthorized"})
          {:error, _reason} -> conn |> put_status(503) |> json(%{error: "revocation_unavailable"})
        end
    end
  end
end
