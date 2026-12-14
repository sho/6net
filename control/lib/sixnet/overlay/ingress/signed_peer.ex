defmodule Sixnet.Overlay.Ingress.SignedPeer do
  @moduledoc """
  S4's peer verifier: believe `X-Overlay-Peer` when the gateway signed it.

  It replaces `Sixnet.Overlay.Ingress.InsecureLoopback` and is the whole of
  what S4 changes about the ingress. Resolution — a believed address to the
  live `node_grant` it names — is `Sixnet.Overlay.Ingress` and does not
  move; the cryptography is `Sixnet.Overlay.IngressSignature` and is not
  here either. What is left is the reading of a claim, which is small on
  purpose: three fields, one of three answers.

  ## The signature is the boundary, and the socket is not consulted

  Unlike the module it replaces, this one has nothing to say about where the
  request came from. The gateway is a separate container and its requests never
  arrive from loopback, so a verifier that also wanted a loopback client would
  refuse every real one — and a deployment that had turned
  `OVERLAY_GATEWAY_INSECURE` on would find that setting inert here, which is
  the point. Swapping the configured module is what takes the dev bypass away.

  ## Three refusals, all of them the claim's

  Every one is a 401 at `SixnetWeb.Plugs.OverlayIngress`, because none of
  them is about the address: an unsigned request says the gateway is
  misconfigured, not that a node's grant is wrong.

    * `:unsigned_peer` — no signature, or no timestamp. The plug hands `nil` for
      a header sent twice as well as one not sent at all, so ambiguity arrives
      here as unsigned rather than as a value one party signed and another read.
    * `:bad_signature` — a timestamp that is not a canonical decimal second,
      or a MAC that is not this deployment's over these two values. One answer
      for both: a timestamp the signature cannot have covered is a signature
      that does not check out.
    * `:stale_signature` — our own signature, replayed outside the window.
  """

  @behaviour Sixnet.Overlay.Ingress.PeerVerifier

  alias Sixnet.Overlay.IngressSignature

  @impl Sixnet.Overlay.Ingress.PeerVerifier
  def verify(%{address: address, signature: signature, timestamp: timestamp})
      when is_binary(address) do
    # No pin on what `verify/3` returns: it is handed `address` and answers
    # with the same binary, so a pin would be a match that cannot fail — and if
    # it ever could, an unpinned `{:ok, other}` would fall out of this `with`
    # as the verifier's answer, which is not `:ok | {:error, atom()}` and so
    # not something `PeerVerifier` promised its callers.
    with {:ok, signature} <- signed(signature),
         {:ok, timestamp} <- signed(timestamp),
         {:ok, unix_ts} <- seconds(timestamp),
         {:ok, _peer} <- IngressSignature.verify(address, unix_ts, signature) do
      :ok
    end
  end

  defp signed(nil), do: {:error, :unsigned_peer}
  defp signed(value) when is_binary(value), do: {:ok, value}

  # Decimal digits, no leading zero, and nothing else — checked BEFORE
  # `Integer.parse/1`, which accepts a leading `+` or `-` and is untroubled by
  # leading zeros. Both are header malleability rather than harmless slop:
  # `"+1756000000"` and `"001756000000"` each parse to the very second the
  # gateway signed, and the payload is rebuilt from the parsed integer, so
  # without this guard ONE signature would cover several spellings of the same
  # header. One integer, one spelling.
  #
  # The `{unix_ts, ""}` match is then what makes the `<peer>:<ts>` payload
  # unambiguous. `Integer.parse/1` is happy to stop early — `Integer.parse("1:2")`
  # is `{1, ":2"}` — so a lenient match would let a caller put a colon and a
  # second value inside the timestamp header and shift where the payload
  # believes the peer ends.
  defp seconds(timestamp) do
    with true <- Regex.match?(~r/^(0|[1-9]\d*)$/, timestamp),
         {unix_ts, ""} <- Integer.parse(timestamp) do
      {:ok, unix_ts}
    else
      _not_a_second -> {:error, :bad_signature}
    end
  end
end
