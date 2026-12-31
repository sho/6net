defmodule SixnetWeb.Plugs.OverlayHeadAuth do
  @moduledoc """
  The one thing standing in front of `/overlay/head/*`: a shared secret the
  head presents as a bearer (master §2.3).

  The head is not a browser. It holds no session, belongs to no organization
  and carries no membership anywhere, so none of the app's user-facing
  pipelines can say anything about it. What authenticates it is
  `OVERLAY_HEAD_SHARED_SECRET`, and what authorizes each call is the state
  machine behind it — `Sixnet.Overlay.EnrollmentFlow` refuses an unknown
  pre-auth key, and a key presented with a binding that does not match the one
  recorded declares the enrollment compromised. This plug decides only whether
  the caller is the head.

  ## Constant time, and no length leak

  The comparison is `Plug.Crypto.secure_compare/2` over the sha256 digests of
  both sides, exactly as `SixnetWeb.EmailWebhookAuth` does it. Hashing
  first is what makes it length-blind: `secure_compare/2` refuses two binaries
  of different sizes immediately, so comparing the raw secrets would leak the
  length of ours to anyone willing to time a few thousand requests.

  ## An unconfigured secret refuses everything

  A deployment with no secret set has no head channel, and this says so with a
  401 and a log line rather than admitting the caller. The alternative —
  treating "no secret" as "no check" — turns a missing environment variable
  into an open registration endpoint, which is the one failure mode this file
  exists to prevent. Production refuses to boot without it, and refuses a
  secret shorter than 32 bytes (`config/runtime.exs`); development simply has
  no channel until an operator sets one.

  ## The check comes first

  This plug runs before the head's rate limit
  (`SixnetWeb.Plugs.OverlayHeadRateLimit`), so only a call that presented the
  secret is counted against it. The check is two hashes and a comparison, and
  reads no database.

  ## A refusal spends its own bucket, and is logged while that holds

  A refused call spends `SixnetWeb.OverlayHeadRefusalRateLimiter`, keyed on
  the TCP peer, and only a refused call does. While that bucket holds, a
  refusal is 401 and a warning says who and why. Once it is empty, refusals are
  429 and that warning is not written.

  A refusal here is either a head somebody has misconfigured or somebody
  knocking, and nothing else in the app will ever mention it: this caller has
  no session, no organization and no membership, so it appears in no audit
  trail and on no page. The warning is the only record, so it names the
  remote address and which of the two refusals it was — inlined into the
  message, because `Logger` drops bare keyword metadata.
  """

  @behaviour Plug

  import Plug.Conn

  require Logger

  alias SixnetWeb.OverlayHeadRefusalRateLimiter

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    case admit(conn) do
      :ok -> conn
      {:error, reason} -> refuse(conn, reason)
    end
  end

  defp admit(conn) do
    with {:ok, secret} <- configured_secret(),
         ["Bearer " <> presented] <- get_req_header(conn, "authorization"),
         true <- secure_equal?(presented, secret) do
      :ok
    else
      :unconfigured -> {:error, "OVERLAY_HEAD_SHARED_SECRET is not configured"}
      _refused -> {:error, "no valid bearer presented"}
    end
  end

  defp configured_secret do
    case Application.get_env(:sixnet, Sixnet.Overlay, [])[:head_shared_secret] do
      secret when is_binary(secret) and secret != "" -> {:ok, secret}
      _unset -> :unconfigured
    end
  end

  defp secure_equal?(presented, expected) when is_binary(presented) do
    Plug.Crypto.secure_compare(
      :crypto.hash(:sha256, presented),
      :crypto.hash(:sha256, expected)
    )
  end

  defp refuse(conn, reason) do
    case OverlayHeadRefusalRateLimiter.allow?(peer_address(conn)) do
      :allow ->
        Logger.warning(
          "overlay head channel refused a call - " <>
            "reason: #{reason}, remote_ip: #{remote_ip(conn)}, path: #{conn.request_path}"
        )

        halt_with(conn, 401, "unauthorized")

      :deny ->
        conn |> put_resp_header("retry-after", "60") |> halt_with(429, "rate_limited")
    end
  end

  defp halt_with(conn, status, error) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(%{error: error}))
    |> halt()
  end

  # The TCP peer and never a forwarding header: a key the caller can set is
  # not a rate limit.
  defp peer_address(conn) do
    case get_peer_data(conn) do
      %{address: address} -> address
      _peer_data -> :unknown_peer
    end
  end

  defp remote_ip(conn), do: conn.remote_ip |> :inet.ntoa() |> to_string()
end
