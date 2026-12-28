defmodule SixnetWeb.NodeRevokeController do
  @moduledoc """
  `POST /overlay/self/revoke`: a node withdrawing itself, with its id and its
  own credential.

  ## The credential is checked first, and only a failure is counted

  The count (`SixnetWeb.NodeRevokeRateLimiter`, thirty a minute for an
  address) is spent by a request whose credential failed, and by no other. A
  node with its credential is never answered 429 by it, whatever the count
  holds: it is answered `revoked`.

  It was the other way round, and every request spent the count before
  anything was checked. Everyone who reaches this service through one address
  shares one count: everything a proxy in front passes on, and every device
  the accounts service passes on for. So a stranger with no credential, at
  one request every two seconds, kept the count empty and no device behind
  that address could leave.

  What the count is now, said plainly: **it does not bound work.** Every
  request is looked at, counted out or not. All it does is turn a failing
  caller's 401 into a 429, which tells a client that keeps failing to stop.
  So the cost of a request whose credential is not known to be good has to
  stay small by itself, and is this and no more
  (`Sixnet.Overlay.SelfRevocation.revoke/2`):

  - one read of the node by its primary key, on a pooled connection, and
    none at all for an id that is not a UUID;
  - one SHA-256 of what was sent and one constant-time comparison, against
    the node's hash, or a dummy when there is no such node or the node was
    never issued a credential. What is hashed is at most 512 bytes: a
    credential longer than that is not one, and fails unread and unhashed;
  - for a failure, one call to the limiter's process.

  No lock is taken and nothing is written. Anything heavier belongs after
  the credential is known good, where the revocation's locks and writes
  already are. And a credential that is good costs that only once: a node
  that is revoked already is answered `revoked` from the one read, with no
  transaction, however often it asks.

  A failure has no log line of its own, and the endpoint does not log this
  route's requests, however the path is spelled
  (`SixnetWeb.Endpoint.log_level/1`). That is about this route alone: a
  request for a path that is no route is logged, as everywhere.

  A failure is the same whether there is such a node or not: the same status
  and body, and the same read, hash, comparison and count.
  """

  use SixnetWeb, :controller

  alias Sixnet.Overlay
  alias SixnetWeb.NodeRevokeRateLimiter

  def revoke(conn, _params) do
    case Overlay.self_revoke_node(conn.body_params["node_id"], conn.body_params["credential"]) do
      {:ok, :revoked} ->
        json(conn, %{status: "revoked"})

      {:error, :unauthorized} ->
        case NodeRevokeRateLimiter.allow?(conn.remote_ip) do
          :allow -> conn |> put_status(401) |> json(%{error: "unauthorized"})
          :deny -> conn |> put_status(429) |> json(%{error: "rate_limited"})
        end

      # The credential was good, and the revocation could not be made now.
      {:error, _reason} ->
        conn |> put_status(503) |> json(%{error: "revocation_unavailable"})
    end
  end
end
