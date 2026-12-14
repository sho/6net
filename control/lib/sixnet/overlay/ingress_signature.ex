defmodule Sixnet.Overlay.IngressSignature do
  @moduledoc """
  The gateway's signature over the peer it attributed (master §2.2).

  The gateway reads a connection's overlay address off tsnet and forwards the
  request to `Sixnet.Overlay.Listener` as plain HTTP over the kamal docker
  network, naming that address in `X-Overlay-Peer`. A header is not evidence,
  so it carries a second one: `X-Overlay-Peer-Sig`, an HMAC-SHA256 over
  `<peer>:<unix seconds>` keyed by a secret both containers hold and nothing
  else does.

  **That MAC is the boundary.** The bind address, the docker network and a
  static container address are depth behind it: any of them can be true of
  something that is not the gateway, and none of them survives a topology
  change nobody re-read. The secret does not travel on the overlay, is not in a
  node's config document, and is never logged — it reaches both sides as
  `OVERLAY_INGRESS_SECRET` and lives only in application config.

  ## Rotating the secret

  The configured value may be one binary or a list, `[current, previous]`.
  **Only the head signs**; every candidate is a MAC the verifier will accept.
  That is the whole of a rotation: set `OVERLAY_INGRESS_SECRET_PREVIOUS` to the
  outgoing value, deploy the app and the gateway containers in whatever order
  they roll, then clear it. Without the second slot the two sides would have to
  swap in the same instant, which no rolling deploy does — so the alternative
  to a rotation window is never rotating.

  Every candidate is compared with `Plug.Crypto.secure_compare/2` and the list
  is walked to the end rather than short-circuited on the first match, so which
  secret covered a header is not something a caller can time.

  ## Two failures, decided in that order

  `verify/3` checks the MAC before it looks at the clock. A signature that does
  not check out is `:bad_signature` no matter how old it claimed to be, so the
  answer never tells a caller sweeping timestamps which of them the secret
  would have covered. Only a signature that IS ours can earn the second answer,
  `:stale_signature` — a replay of a real header outside the thirty-second
  window, which is what bounds how long a captured one is worth anything.

  The window is symmetric: thirty seconds either side, because the gateway and
  the app are two containers with two clocks and a header from a host running
  slightly fast is not a replay.

  ## What a replay is worth, plainly

  There is no state here. Nothing records which signatures have been seen, so a
  header inside its window can be replayed within it; the window is the whole
  of the protection, which is why it is short. Anything stronger would need a
  nonce store shared by every app container and is not what a hop across one
  docker network is worth.

  The bound that makes that acceptable is worth writing down rather than
  leaving to be re-derived:

    * **Where the replayer has to stand.** The signed headers exist only on the
      plaintext gateway → `Sixnet.Overlay.Listener` hop, inside the kamal
      docker network. A node never sees them: its own request is TLS to the
      gateway, and the gateway mints these afterwards. So an attacker who could
      replay one is already reading traffic between two of our containers.
    * **Replaying the headers alone buys nothing.** Every route behind the
      ingress also runs `SixnetWeb.Plugs.OverlayNodeAuth`, which wants the
      node's own credential and refuses one issued to a different node than the
      address resolved to. A borrowed `X-Overlay-Peer*` trio with no bearer is
      a 401 at the next plug.
    * **So what replays is a whole captured request, for thirty seconds.** The
      question is therefore what a capver-1 request repeated inside its window
      does, and the answer is nothing: exchange is idempotent on
      `(enrollment_id, node_id, nonce)`, a presence heartbeat is a total upsert
      of the node's row, a config pull is a read, and `egress/admit` re-asks a
      decision rather than carrying one. There is no capver-1 surface where
      doing the same thing twice differs from doing it once.
  """

  alias Sixnet.Overlay.Ingress

  @window_seconds 30

  @doc """
  The signature for a peer at a given second, under the current secret.

  Split out from `mint/1` so the clock is an argument: a test signs at a chosen
  second, and a caller that already has a timestamp does not mint a second one.

  Signing is the head of the list and never a rotation candidate: a previous
  secret is something this deployment still believes, not something it still
  says.
  """
  @spec sign(String.t(), integer()) :: String.t()
  def sign(peer, unix_ts) when is_binary(peer) and is_integer(unix_ts) do
    [current | _previous] = secrets()

    :crypto.mac(:hmac, :sha256, current, payload(peer, unix_ts))
    |> Base.url_encode64(padding: false)
  end

  @doc """
  The three header values naming this peer, now: `{peer, unix_ts, signature}`.

  The app mints rather than only verifies because the gateway is not the only
  thing that speaks this protocol — S4's cert endpoint and the dev gateway are
  authenticated by the same secret — and because a mint the tests can call is
  what keeps `sign/2` and `verify/3` from drifting apart.
  """
  @spec mint(String.t()) :: {String.t(), integer(), String.t()}
  def mint(peer) when is_binary(peer) do
    unix_ts = System.system_time(:second)

    {peer, unix_ts, sign(peer, unix_ts)}
  end

  @doc """
  Whether this deployment signed `peer` at `unix_ts`, recently.

    * `{:ok, peer}` — signed by one of this deployment's secrets, and inside
      the window.
    * `{:error, :bad_signature}` — not ours under any configured secret, or not
      over these two values, or not a signature at all. One answer for all
      three: a caller who cannot produce the MAC learns nothing from being told
      which way it was wrong — and never learns which of a rotation's two
      secrets would have covered it.
    * `{:error, :stale_signature}` — ours, but outside the thirty seconds
      either side of now.
  """
  @spec verify(String.t(), integer(), String.t()) ::
          {:ok, String.t()} | {:error, :bad_signature | :stale_signature}
  def verify(peer, unix_ts, signature)
      when is_binary(peer) and is_integer(unix_ts) and is_binary(signature) do
    with {:ok, presented} <- Base.url_decode64(signature, padding: false),
         true <- ours?(presented, payload(peer, unix_ts)) do
      if abs(System.system_time(:second) - unix_ts) <= @window_seconds,
        do: {:ok, peer},
        else: {:error, :stale_signature}
    else
      _not_ours -> {:error, :bad_signature}
    end
  end

  @doc """
  One key per configured secret, derived under `salt`, current first.

  The gateway hop is not the only thing `OVERLAY_INGRESS_SECRET` authenticates:
  the gateway also fetches its own TLS leaf from
  `SixnetWeb.OverlayInternalRouter`, and that bearer
  (`Sixnet.Overlay.InternalToken`) is keyed by the same shared value. Two
  protocols on one secret want domain separation, so each derives its own key
  under its own salt rather than MACing with the secret directly — the way
  `Sixnet.Egress.InternalToken` does with `secret_key_base`.

  It is a list for the same reason `verify/3` walks one: a rotation is a window
  in which the two containers hold different current secrets, and a token minted
  under either has to keep verifying until the window closes. Mint with the
  head, accept any.

  The raw secrets do not leave this module. A derived key is one-way and salted,
  so handing one out reveals nothing about the value an operator set — which is
  the whole reason the derivation is here rather than an accessor for the
  secrets themselves.
  """
  @spec derived_keys(binary()) :: [binary()]
  def derived_keys(salt) when is_binary(salt) do
    Enum.map(secrets(), &Plug.Crypto.KeyGenerator.generate(&1, salt))
  end

  # Every configured secret is tried, and the list is REDUCED rather than
  # `Enum.any?`'d: a short-circuit would return sooner for the current secret
  # than for the previous one, which during a rotation is a timing signal about
  # which of the two a header was signed with. Each comparison is constant-time
  # in its own right; walking all of them keeps the whole answer so.
  defp ours?(presented, payload) do
    Enum.reduce(secrets(), false, fn secret, matched? ->
      Plug.Crypto.secure_compare(presented, :crypto.mac(:hmac, :sha256, secret, payload)) or
        matched?
    end)
  end

  # `<peer>:<unix seconds>` and nothing else. Both halves are in the MAC
  # because signing the address alone would make every past header a valid one
  # forever, and signing the time alone would let a captured signature name any
  # address for the length of the window.
  defp payload(peer, unix_ts), do: "#{peer}:#{unix_ts}"

  # The configured secrets, current first — one binary or `[current, previous]`.
  #
  # Read per call rather than into a module attribute or `:persistent_term`, so
  # an operator can rotate the secret with a config change and so a deployment
  # that never set one is a loud failure rather than one that quietly signs
  # with `nil`. Neither value is ever returned, logged or inspected: the raise
  # below names the variables, never what is in them.
  #
  # An empty string is not a secret in either slot. `OVERLAY_INGRESS_SECRET_PREVIOUS`
  # is the one an operator is likely to blank rather than unset at the end of a
  # rotation, and an empty candidate kept would be a MAC key anyone can guess.
  defp secrets do
    configured = Application.get_env(:sixnet, Ingress, [])[:ingress_secret]

    case Enum.filter(List.wrap(configured), &(is_binary(&1) and &1 != "")) do
      [_current | _previous] = secrets ->
        secrets

      [] ->
        raise """
        OVERLAY_INGRESS_SECRET is not set.

        It is the shared secret the gateway signs `X-Overlay-Peer` with and the
        only thing that makes that header worth believing, so there is no
        signing or verifying without it. Mint one with `openssl rand -base64 48`
        and set it on the app and on the gateway — both sides carry the same
        value.

        To rotate it, set OVERLAY_INGRESS_SECRET_PREVIOUS to the outgoing value
        while both sides roll, then clear it.
        """
    end
  end
end
