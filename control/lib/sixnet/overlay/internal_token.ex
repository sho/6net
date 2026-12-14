defmodule Sixnet.Overlay.InternalToken do
  @moduledoc """
  The bearer the gateway presents to fetch its own TLS certificate.

  The gateway terminates TLS on the overlay with a leaf this app issues
  (`Sixnet.Overlay.CA.issue_gateway_cert/1`), and that leaf's **private key
  never travels on the overlay and is never in a config document**. It is
  fetched over the kamal docker network from
  `SixnetWeb.OverlayInternalRouter`, and this is what authenticates the
  fetch.

  Format and discipline are `Sixnet.Egress.InternalToken`'s —
  `base64url(payload).base64url(mac)`, `Plug.Crypto.secure_compare/2`, a short
  fixed life. What differs is the key: the gateway is a separate container and
  holds none of this app's `secret_key_base`. The one secret both sides do hold
  is `OVERLAY_INGRESS_SECRET`, so the key is derived from that, under this
  module's own salt, through `Sixnet.Overlay.IngressSignature.derived_keys/1`
  — which is also what makes the bearer survive a secret rotation, since that
  function answers a key per configured secret and this verifies against all of
  them.

  Domain separation is the salt's job. The peer signature MACs `<peer>:<ts>`
  with the raw secret and this MACs `gateway:<ts>` with a derived one, so
  neither protocol's messages can be replayed as the other's even before the
  payloads are read.

  ## Sixty seconds, symmetric

  A token is good for a minute either side of the second it was minted. Both
  directions, because the app and the gateway are two containers with two
  clocks and a gateway running a second fast is not an attacker — the same
  reason `Sixnet.Overlay.IngressSignature`'s window is symmetric.

  There is no replay store, and it is worth being exact about what that costs,
  because it is more than it first looks. A captured bearer replayed inside its
  minute fetches a certificate: a *new* ninety-day leaf with a *new* key,
  signed by the only trust anchor the fleet has. It does not hand over the key
  the gateway is using and it does not touch the root — but the leaf it does
  hand over is a mothership TLS identity for `platform_hostname`, and every
  node verifies the gateway against exactly that root and that name. Whoever
  holds it can be the gateway, to any node, for ninety days.

  What bounds this is not the token's minute; it is where the token lives. The
  bearer rides the plaintext kamal docker-network hop, so an attacker able to
  capture one is already reading traffic between two of our containers, and
  a replay store would be a lock on a door they are standing behind.

  There is no revocation for the leaf that comes out. This CA publishes no CRL
  and answers no OCSP, and `Sixnet.Overlay.CA` records nothing about a leaf
  it issues — deliberately, so that a renewal is one call with nothing to
  expire, but it means an issued leaf cannot be taken back. The only remedy is
  to rotate the root, which is not implemented (`Sixnet.Overlay.CAKey`:
  nothing writes `retired_at`) and which must also append an overlay change, so
  that every node re-renders its config document and re-pins.
  """

  alias Sixnet.Overlay.IngressSignature

  @ttl_seconds 60
  @key_salt "overlay internal bearer v1"
  @subject "gateway"

  @doc """
  A bearer naming the gateway, now.

  Minted with the head of the configured secrets — a previous secret is
  something this deployment still believes, not something it still says.
  """
  @spec mint() :: String.t()
  def mint do
    payload = "#{@subject}:#{System.system_time(:second)}"
    [current | _previous] = keys()

    Base.url_encode64(payload, padding: false) <>
      "." <> Base.url_encode64(:crypto.mac(:hmac, :sha256, current, payload), padding: false)
  end

  @doc """
  Whether this deployment minted `token`, recently.

  `{:ok, :gateway}` or `{:error, :invalid_bearer}`. One refusal for every way
  it can fail — not ours, not this subject, not a token at all, or ours and too
  old — because a caller that cannot produce the MAC learns nothing from being
  told which, and telling it would say which of a rotation's two secrets was
  tried.
  """
  @spec verify(String.t(), integer()) :: {:ok, :gateway} | {:error, :invalid_bearer}
  def verify(token, now \\ System.system_time(:second))

  def verify(token, now) when is_binary(token) do
    with [payload_base64, mac_base64] <- String.split(token, ".", parts: 2),
         {:ok, payload} <- Base.url_decode64(payload_base64, padding: false),
         {:ok, presented} <- Base.url_decode64(mac_base64, padding: false),
         true <- ours?(presented, payload),
         [@subject, minted_at] <- String.split(payload, ":", parts: 2),
         {minted_at, ""} <- Integer.parse(minted_at),
         true <- abs(now - minted_at) <= @ttl_seconds do
      {:ok, :gateway}
    else
      _refused -> {:error, :invalid_bearer}
    end
  end

  def verify(_token, _now), do: {:error, :invalid_bearer}

  # Reduced rather than `Enum.any?`'d, for the reason
  # `Sixnet.Overlay.IngressSignature` walks its own list to the end: a
  # short-circuit would answer sooner for the current secret than for the
  # previous one, which during a rotation is a timing signal about which of the
  # two a token was minted with.
  defp ours?(presented, payload) do
    Enum.reduce(keys(), false, fn key, matched? ->
      Plug.Crypto.secure_compare(presented, :crypto.mac(:hmac, :sha256, key, payload)) or
        matched?
    end)
  end

  # Derived per call rather than cached in `:persistent_term` the way
  # `Sixnet.Egress.InternalToken` caches its own. That module's key comes
  # from `secret_key_base`, which cannot change under a running node; this one
  # comes from `OVERLAY_INGRESS_SECRET`, which an operator rotates on purpose
  # and a cache would go on believing. The cost is a PBKDF2 pass on a surface
  # the gateway touches once a boot and once a renewal.
  defp keys, do: IngressSignature.derived_keys(@key_salt)
end
