defmodule Sixnet.Overlay.Gateway.LeaseToken do
  @moduledoc """
  The bearer the app presents when it asks the gateway for a lease.

  `Sixnet.Overlay.InternalToken` authenticates the gateway to the app over
  the kamal docker network — the hop on which it fetches its own TLS private
  key. This is the same hop in the other direction: the app asking the gateway
  to open a one-connection listener onto the overlay (design §5). Same format,
  same key derivation, same window; what differs is the salt, the subject and
  the service id the payload carries, and every one of those differences is the
  point.

  **One salt per direction.** The key comes from
  `Sixnet.Overlay.IngressSignature.derived_keys/1` under this module's own
  salt, so a bearer captured on the hop the gateway initiates cannot be
  replayed on the hop the app initiates. Three protocols now ride one shared
  `OVERLAY_INGRESS_SECRET` — the peer signature MACs `<peer>:<ts>` with the raw
  secret, the cert bearer MACs `gateway:<ts>` under one derived key, and this
  MACs `lease:<ts>:<service>` under another — and none of the three is a
  message in either of the others.

  It is a list of keys for the reason everything keyed by that secret is:
  a rotation is a window in which the two containers hold different current
  secrets, and a bearer minted under either has to keep verifying until the
  window closes. Mint with the head, accept any.

  ## Sixty seconds, symmetric

  A bearer is good for a minute either side of the second it was minted, in
  both directions, because the app and the gateway are two containers with two
  clocks and one running a second fast is not an attacker.

  ## A captured bearer buys one service, not any

  The payload names the second **and the service being leased**, so a bearer
  is spendable on exactly the request it was minted for. The gateway verifies
  the MAC and then compares the id it just read out of the payload against the
  id the request body named; a mismatch is the same single refusal as a bad
  MAC.

  It did not start that way. The first cut MAC'd `lease:<ts>` alone, on the
  design's reasoning (§5: the authentication is the bearer and the source
  binding, one-shot is tidiness) that an attacker able to read this bearer is
  already reading traffic between two of our containers on the plaintext
  docker hop and can equally read the body it rode on. True, and still the
  narrower bearer is the one to ship: the cost is one interpolation, and what
  it buys is that a bearer lifted from anywhere — a log line, a proxy, a
  future hop less private than this one — is a lease to that one service
  rather than to every service the gateway would have leased to the app. There
  is no reason to mint a credential broader than the request it accompanies.

  ## What a captured bearer actually bounds

  Real bounds: an attacker must already be on the deploy's docker network
  reading our traffic; 120 s window (±60 s); reach is one service; that
  service's own auth still stands. The source check does NOT bound a replay —
  it binds whoever made the request, which in a replay is the attacker. The
  bearer is not single-use: it re-verifies for the whole ±60 s window, so one
  captured bearer authorizes unbounded identical leases within that window.

  What bounds the *damage* is what a lease IS: one TCP connection to one
  approved service, accepted only from the requester's own source address
  (which the attacker already is, if they're on the docker network), gone on
  first accept or expiry.

  ## `verify/2` is the app's copy of the gateway's job

  Nothing in this app verifies a lease bearer in production — the gateway does,
  in Go. It is here because a mint nobody can check is a wire format nobody can
  test: `verify/2` is what proves the round trip, and it is what generates the
  vectors the Go side pins against. It takes the expected service id for the
  same reason the gateway has one to hand: a bearer is only good for the
  request that carried it.
  """

  alias Sixnet.Overlay.IngressSignature

  @ttl_seconds 60
  @key_salt "overlay gateway lease v1"
  @subject "lease"

  @doc "How long a bearer is good for after it is minted, in seconds."
  @spec ttl_seconds() :: pos_integer()
  def ttl_seconds, do: @ttl_seconds

  @doc """
  A bearer asking for a lease to `node_service_id`, now.

  Minted with the head of the configured secrets — a previous secret is
  something this deployment still believes, not something it still says.
  """
  @spec mint(Ecto.UUID.t()) :: String.t()
  def mint(node_service_id) when is_binary(node_service_id) do
    payload = "#{@subject}:#{System.system_time(:second)}:#{node_service_id}"
    [current | _previous] = keys()

    Base.url_encode64(payload, padding: false) <>
      "." <> Base.url_encode64(:crypto.mac(:hmac, :sha256, current, payload), padding: false)
  end

  @doc """
  Whether this deployment minted `token` for `node_service_id`, recently.

  `{:ok, :lease}` or `{:error, :invalid_bearer}`. One refusal for every way it
  can fail — not ours, not this subject, not a token at all, ours and too old,
  or ours and minted for a different service — because a caller that cannot
  produce the MAC learns nothing from being told which, and telling it would
  say which of a rotation's two secrets was tried, or which of two service ids
  this deployment happens to hold.
  """
  @spec verify(String.t(), Ecto.UUID.t(), integer()) :: {:ok, :lease} | {:error, :invalid_bearer}
  def verify(token, node_service_id, now \\ System.system_time(:second))

  def verify(token, node_service_id, now) when is_binary(token) and is_binary(node_service_id) do
    with [payload_base64, mac_base64] <- String.split(token, ".", parts: 2),
         {:ok, payload} <- Base.url_decode64(payload_base64, padding: false),
         {:ok, presented} <- Base.url_decode64(mac_base64, padding: false),
         true <- ours?(presented, payload),
         [@subject, minted_at, ^node_service_id] <- String.split(payload, ":", parts: 3),
         {minted_at, ""} <- Integer.parse(minted_at),
         true <- abs(now - minted_at) <= @ttl_seconds do
      {:ok, :lease}
    else
      _refused -> {:error, :invalid_bearer}
    end
  end

  def verify(_token, _node_service_id, _now), do: {:error, :invalid_bearer}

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

  # Derived per call, never cached: the secret behind it is one an operator
  # rotates on purpose, and a `:persistent_term` cache would go on believing
  # the old one. The cost is a PBKDF2 pass per lease request, which is one per
  # physical connection.
  defp keys, do: IngressSignature.derived_keys(@key_salt)
end
