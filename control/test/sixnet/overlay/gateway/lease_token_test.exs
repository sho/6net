defmodule Sixnet.Overlay.Gateway.LeaseTokenTest do
  @moduledoc """
  The bearer the app presents to the gateway when it asks for a lease.

  It is `Sixnet.Overlay.InternalToken`'s discipline pointed the other way —
  same derivation, same window, same MAC-then-clock order — so the questions
  are the same three: does an honest one verify, does a tampered one fail, does
  an old one stop working. What this file adds is the three separations that
  keep one bearer from being another: a bearer minted for the cert endpoint
  must not buy a lease, neither may be built from the raw ingress secret, and
  a bearer minted for one service must not buy a lease to another.

  `async: false`: the rotation tests change the configured secret, and that
  setting is installation-wide.
  """

  use ExUnit.Case, async: false

  alias Sixnet.Overlay.Gateway.LeaseToken
  alias Sixnet.Overlay.Ingress
  alias Sixnet.Overlay.IngressSignature

  @key_salt "overlay gateway lease v1"

  # The service a bearer is minted FOR, and one it is not. Literals rather than
  # fixtures: the token binds an id, it never reads a row, so a real
  # `node_services` row would prove nothing this file claims.
  @node_service_id "0198e0a1-1c2d-7a3b-9c4d-5e6f7a8b9c0d"
  @other_service_id "0198e0a1-1c2d-7a3b-9c4d-5e6f7a8b9c0e"

  # A known secret for the length of this file, for the reason
  # `Sixnet.Overlay.InternalTokenTest` gives: `config/runtime.exs` writes
  # `ingress_secret` from `OVERLAY_INGRESS_SECRET` in every environment, so a
  # worktree that sets one would make every assertion below about a value the
  # test cannot see.
  @secret "test overlay gateway lease secret"

  setup do
    configured = Application.get_env(:sixnet, Ingress, [])
    on_exit(fn -> Application.put_env(:sixnet, Ingress, configured) end)

    configure(@secret)
  end

  defp configure(secret) do
    Application.put_env(
      :sixnet,
      Ingress,
      Keyword.put(Application.get_env(:sixnet, Ingress, []), :ingress_secret, secret)
    )
  end

  # A bearer built the way the Go gateway will verify one, from a raw secret:
  # derive the key under the salt, MAC `<subject>:<unix ts>:<node service id>`,
  # unpadded url-safe base64 either side of a dot. Spelled out here rather than
  # borrowed from the module under test, so the wire format is asserted rather
  # than assumed.
  defp token(secret, unix_ts, opts \\ []) do
    subject = Keyword.get(opts, :subject, "lease")
    salt = Keyword.get(opts, :salt, @key_salt)
    service_id = Keyword.get(opts, :service_id, @node_service_id)

    payload = "#{subject}:#{unix_ts}:#{service_id}"
    key = Plug.Crypto.KeyGenerator.generate(secret, salt)

    Base.url_encode64(payload, padding: false) <>
      "." <> Base.url_encode64(:crypto.mac(:hmac, :sha256, key, payload), padding: false)
  end

  # Minting under `secret` is exactly `token/3`'s bytes. The second is read out
  # of the bearer, because a clock read of our own can land in the next one, and
  # must lie between a read before the mint and one after.
  defp assert_mints_with(secret) do
    before_mint = System.system_time(:second)
    minted = LeaseToken.mint(@node_service_id)
    after_mint = System.system_time(:second)

    [payload, _mac] = String.split(minted, ".")

    [_subject, unix_ts, _service_id] =
      String.split(Base.url_decode64!(payload, padding: false), ":")

    unix_ts = String.to_integer(unix_ts)

    assert unix_ts in before_mint..after_mint//1
    assert minted == token(secret, unix_ts)
  end

  describe "mint/1 and verify/2" do
    test "a freshly minted bearer verifies as a lease request for its service" do
      assert {:ok, :lease} =
               LeaseToken.verify(LeaseToken.mint(@node_service_id), @node_service_id)
    end

    test "it is the format the Go side will build — payload dot mac, both unpadded url64" do
      assert_mints_with(@secret)
    end

    test "a bearer minted for one service does not buy a lease to another" do
      # The whole point of putting the id in the payload: a captured bearer
      # buys one service, not any. The gateway compares the id it verified
      # against the id the body named, and this is the app's copy of that.
      bearer = LeaseToken.mint(@node_service_id)

      assert {:ok, :lease} = LeaseToken.verify(bearer, @node_service_id)
      assert {:error, :invalid_bearer} = LeaseToken.verify(bearer, @other_service_id)
    end

    test "a bearer minted with a different secret does not verify" do
      assert {:error, :invalid_bearer} =
               LeaseToken.verify(
                 token("another secret entirely", System.system_time(:second)),
                 @node_service_id
               )
    end

    test "a bearer keyed with the RAW ingress secret does not verify" do
      # The peer signature MACs with the secret itself; this MACs with a key
      # derived from it. Without that separation a captured peer signature and
      # a captured bearer would be the same kind of thing.
      payload = "lease:#{System.system_time(:second)}:#{@node_service_id}"

      raw =
        Base.url_encode64(payload, padding: false) <>
          "." <> Base.url_encode64(:crypto.mac(:hmac, :sha256, @secret, payload), padding: false)

      assert {:error, :invalid_bearer} = LeaseToken.verify(raw, @node_service_id)
    end

    test "the cert endpoint's bearer does not buy a lease" do
      # The whole reason this is a third module and not a second caller of
      # `Sixnet.Overlay.InternalToken`: one salt per direction, so a bearer
      # captured on the hop the gateway initiates cannot be replayed on the hop
      # the app initiates, and vice versa.
      unix_ts = System.system_time(:second)
      internal = [salt: "overlay internal bearer v1"]

      assert {:error, :invalid_bearer} =
               LeaseToken.verify(
                 token(@secret, unix_ts, [subject: "gateway"] ++ internal),
                 @node_service_id
               )

      assert {:error, :invalid_bearer} =
               LeaseToken.verify(token(@secret, unix_ts, internal), @node_service_id)
    end

    test "a bearer naming a different subject does not verify" do
      assert {:error, :invalid_bearer} =
               LeaseToken.verify(
                 token(@secret, System.system_time(:second), subject: "gateway"),
                 @node_service_id
               )
    end

    test "a bearer older than its minute does not verify" do
      assert {:error, :invalid_bearer} =
               LeaseToken.verify(
                 token(@secret, System.system_time(:second) - 3600),
                 @node_service_id
               )
    end

    test "a bearer from beyond the skew allowance does not verify" do
      assert {:error, :invalid_bearer} =
               LeaseToken.verify(
                 token(@secret, System.system_time(:second) + 3600),
                 @node_service_id
               )
    end

    test "the minute boundary is inclusive in both directions" do
      now = 1_800_000_000

      for offset <- [-60, 60] do
        assert {:ok, :lease} =
                 LeaseToken.verify(token(@secret, now + offset), @node_service_id, now)
      end

      for offset <- [-61, 61] do
        assert {:error, :invalid_bearer} =
                 LeaseToken.verify(token(@secret, now + offset), @node_service_id, now)
      end
    end

    test "a clock a few seconds either way is not an attacker" do
      assert {:ok, :lease} =
               LeaseToken.verify(
                 token(@secret, System.system_time(:second) + 5),
                 @node_service_id
               )

      assert {:ok, :lease} =
               LeaseToken.verify(
                 token(@secret, System.system_time(:second) - 5),
                 @node_service_id
               )
    end

    test "a malformed bearer is refused rather than raised on" do
      assert {:error, :invalid_bearer} = LeaseToken.verify("", @node_service_id)
      assert {:error, :invalid_bearer} = LeaseToken.verify("not a token", @node_service_id)

      assert {:error, :invalid_bearer} =
               LeaseToken.verify("not base64!!.also not", @node_service_id)

      assert {:error, :invalid_bearer} = LeaseToken.verify(nil, @node_service_id)
    end

    test "a payload with no timestamp and no service is refused" do
      assert {:error, :invalid_bearer} = LeaseToken.verify(forged("lease"), @node_service_id)
    end

    test "a payload naming a second but no service is refused" do
      # The shape this bearer had before it bound a service. It is not a bearer
      # for "any service" — it is not a bearer at all.
      payload = "lease:#{System.system_time(:second)}"

      assert {:error, :invalid_bearer} = LeaseToken.verify(forged(payload), @node_service_id)
    end
  end

  describe "rotation" do
    test "a bearer minted under either configured secret verifies" do
      configure(["new secret", "old secret"])

      assert {:ok, :lease} =
               LeaseToken.verify(
                 token("new secret", System.system_time(:second)),
                 @node_service_id
               )

      assert {:ok, :lease} =
               LeaseToken.verify(
                 token("old secret", System.system_time(:second)),
                 @node_service_id
               )
    end

    test "minting uses the current secret, never the previous one" do
      configure(["new secret", "old secret"])

      assert_mints_with("new secret")
    end

    test "closing the window stops the outgoing secret being believed" do
      configure(["new secret"])

      assert {:error, :invalid_bearer} =
               LeaseToken.verify(
                 token("old secret", System.system_time(:second)),
                 @node_service_id
               )
    end

    test "an unconfigured secret raises rather than minting one anybody could guess" do
      configure(nil)

      assert_raise RuntimeError, ~r/OVERLAY_INGRESS_SECRET is not set/, fn ->
        LeaseToken.mint(@node_service_id)
      end
    end

    test "the key is this module's own, and not the secret" do
      [key] = IngressSignature.derived_keys(@key_salt)

      refute key == @secret
      refute [key] == IngressSignature.derived_keys("overlay internal bearer v1")
    end
  end

  # A bearer whose MAC is honest and whose payload is not the shape this module
  # mints — the only way to reach the parsing clauses at all.
  defp forged(payload) do
    key = Plug.Crypto.KeyGenerator.generate(@secret, @key_salt)

    Base.url_encode64(payload, padding: false) <>
      "." <> Base.url_encode64(:crypto.mac(:hmac, :sha256, key, payload), padding: false)
  end
end
