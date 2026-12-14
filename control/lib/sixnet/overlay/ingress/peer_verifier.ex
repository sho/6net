defmodule Sixnet.Overlay.Ingress.PeerVerifier do
  @moduledoc """
  Whether the overlay address a request claims to come from may be believed.

  The gateway is the only thing that knows a connection's real overlay address:
  it reads it off the tsnet connection and sets `X-Overlay-Peer`. Everything
  downstream is trusting that header, so something has to say why it may be
  trusted, and that is one swappable module rather than a branch.

  S3 ships `Sixnet.Overlay.Ingress.InsecureLoopback`, which believes a
  header only from a loopback client and only where an operator has said so.
  S4 replaces it with the HMAC verifier — `X-Overlay-Peer-Sig` over
  `peer ‖ unix-ts` inside a thirty-second window, keyed by
  `OVERLAY_INGRESS_SECRET` (master §2.2). Swapping the configured module is the
  whole of that change: **resolution** — address to active `node_grant` to node
  — lives in `Sixnet.Overlay.Ingress` and is never duplicated here.

  The claim is plain data rather than a `Plug.Conn`, so a verifier is testable
  without a transport and so this behaviour cannot grow a dependency on the web
  layer. Pulling the four fields out of the request is the plug's job
  (`SixnetWeb.Plugs.OverlayIngress`); deciding what they are worth is this.
  """

  @typedoc """
  What the plug read off the request, and nothing it inferred.

  `signature` and `timestamp` are `nil` where the headers were absent — S3's
  verifier ignores both and S4's refuses without them, which is exactly the
  difference between the two.
  """
  @type claim :: %{
          address: String.t(),
          signature: String.t() | nil,
          timestamp: String.t() | nil,
          remote_ip: :inet.ip_address()
        }

  @doc "`:ok`, or the reason the claimed address may not be believed."
  @callback verify(claim()) :: :ok | {:error, atom()}
end
