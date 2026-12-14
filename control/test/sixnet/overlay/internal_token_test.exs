defmodule Sixnet.Overlay.InternalTokenTest do
  @moduledoc """
  The bearer that stands between the docker network and the gateway's private
  key.

  It is the same MAC-then-clock discipline as
  `Sixnet.Overlay.IngressSignature`, so the tests are the same three
  questions: does an honest one verify, does a tampered one fail, and does an
  old one stop working. What is different — and what most of this file is about
  — is that the key is DERIVED from the ingress secret rather than being it, so
  the two protocols cannot be replayed as one another and a rotation carries
  both.

  `async: false`: the rotation tests change the configured secret, and that
  setting is installation-wide.
  """

  use ExUnit.Case, async: false

  alias Sixnet.Overlay.Ingress
  alias Sixnet.Overlay.IngressSignature
  alias Sixnet.Overlay.InternalToken

  @key_salt "overlay internal bearer v1"

  # A known secret for the length of this file. The literal in `config/test.exs`
  # is not it: `config/runtime.exs` writes `ingress_secret` from
  # `OVERLAY_INGRESS_SECRET` in every environment, and a worktree that sets one
  # would make every assertion below about a value the test cannot see.
  @secret "test overlay internal bearer secret"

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

  # A token built the way the Go gateway builds one, from a raw secret: derive
  # the key under the salt, MAC `gateway:<unix ts>`, unpadded url-safe base64.
  # It is spelled out here rather than borrowed from the module under test so
  # the wire format is asserted rather than assumed.
  defp token(secret, unix_ts) do
    payload = "gateway:#{unix_ts}"
    key = Plug.Crypto.KeyGenerator.generate(secret, @key_salt)

    Base.url_encode64(payload, padding: false) <>
      "." <> Base.url_encode64(:crypto.mac(:hmac, :sha256, key, payload), padding: false)
  end

  # Minting under `secret` is exactly `token/2`'s bytes. The second is read out
  # of the bearer, because a clock read of our own can land in the next one, and
  # must lie between a read before the mint and one after.
  defp assert_mints_with(secret) do
    before_mint = System.system_time(:second)
    minted = InternalToken.mint()
    after_mint = System.system_time(:second)

    [payload, _mac] = String.split(minted, ".")
    [_subject, unix_ts] = String.split(Base.url_decode64!(payload, padding: false), ":")
    unix_ts = String.to_integer(unix_ts)

    assert unix_ts in before_mint..after_mint//1
    assert minted == token(secret, unix_ts)
  end

  describe "mint/0 and verify/1" do
    test "a freshly minted bearer verifies as the gateway" do
      assert {:ok, :gateway} = InternalToken.verify(InternalToken.mint())
    end

    test "it is the format the Go side builds — payload dot mac, both unpadded url64" do
      assert_mints_with(@secret)
    end

    test "a bearer minted with a different secret does not verify" do
      assert {:error, :invalid_bearer} =
               InternalToken.verify(token("another secret entirely", System.system_time(:second)))
    end

    test "a bearer keyed with the RAW ingress secret does not verify" do
      # The peer signature MACs with the secret itself; this MACs with a key
      # derived from it. Without that separation a captured peer signature and
      # a captured bearer would be the same kind of thing.
      payload = "gateway:#{System.system_time(:second)}"

      raw =
        Base.url_encode64(payload, padding: false) <>
          "." <>
          Base.url_encode64(
            :crypto.mac(:hmac, :sha256, @secret, payload),
            padding: false
          )

      assert {:error, :invalid_bearer} = InternalToken.verify(raw)
    end

    test "a bearer naming a different subject does not verify" do
      unix_ts = System.system_time(:second)
      payload = "relay:#{unix_ts}"
      key = Plug.Crypto.KeyGenerator.generate(@secret, @key_salt)

      forged =
        Base.url_encode64(payload, padding: false) <>
          "." <> Base.url_encode64(:crypto.mac(:hmac, :sha256, key, payload), padding: false)

      assert {:error, :invalid_bearer} = InternalToken.verify(forged)
    end

    test "a bearer older than its minute does not verify" do
      assert {:error, :invalid_bearer} =
               InternalToken.verify(token(@secret, System.system_time(:second) - 3600))
    end

    test "a bearer from beyond the skew allowance does not verify" do
      assert {:error, :invalid_bearer} =
               InternalToken.verify(token(@secret, System.system_time(:second) + 3600))
    end

    test "the minute boundary is inclusive in both directions" do
      now = 1_800_000_000

      for offset <- [-60, 60] do
        assert {:ok, :gateway} = InternalToken.verify(token(@secret, now + offset), now)
      end

      for offset <- [-61, 61] do
        assert {:error, :invalid_bearer} =
                 InternalToken.verify(token(@secret, now + offset), now)
      end
    end

    test "a clock a few seconds either way is not an attacker" do
      assert {:ok, :gateway} =
               InternalToken.verify(token(@secret, System.system_time(:second) + 5))

      assert {:ok, :gateway} =
               InternalToken.verify(token(@secret, System.system_time(:second) - 5))
    end

    test "a malformed bearer is refused rather than raised on" do
      assert {:error, :invalid_bearer} = InternalToken.verify("")
      assert {:error, :invalid_bearer} = InternalToken.verify("not a token")
      assert {:error, :invalid_bearer} = InternalToken.verify("not base64!!.also not")
      assert {:error, :invalid_bearer} = InternalToken.verify(nil)
    end

    test "a payload with no timestamp is refused" do
      key = Plug.Crypto.KeyGenerator.generate(@secret, @key_salt)

      forged =
        Base.url_encode64("gateway", padding: false) <>
          "." <> Base.url_encode64(:crypto.mac(:hmac, :sha256, key, "gateway"), padding: false)

      assert {:error, :invalid_bearer} = InternalToken.verify(forged)
    end
  end

  describe "rotation" do
    test "a bearer minted under either configured secret verifies" do
      configure(["new secret", "old secret"])

      assert {:ok, :gateway} =
               InternalToken.verify(token("new secret", System.system_time(:second)))

      assert {:ok, :gateway} =
               InternalToken.verify(token("old secret", System.system_time(:second)))
    end

    test "minting uses the current secret, never the previous one" do
      configure(["new secret", "old secret"])

      assert_mints_with("new secret")
    end

    test "closing the window stops the outgoing secret being believed" do
      configure(["new secret"])

      assert {:error, :invalid_bearer} =
               InternalToken.verify(token("old secret", System.system_time(:second)))
    end

    test "an unconfigured secret raises rather than minting one anybody could guess" do
      configure(nil)

      assert_raise RuntimeError, ~r/OVERLAY_INGRESS_SECRET is not set/, fn ->
        InternalToken.mint()
      end
    end
  end

  describe "derived_keys/1" do
    test "the key is not the secret, and a different salt is a different key" do
      [key] = IngressSignature.derived_keys(@key_salt)

      refute key == @secret
      refute [key] == IngressSignature.derived_keys("some other salt")
    end

    test "there is one key per configured secret, current first" do
      configure(["new secret", "old secret"])

      assert IngressSignature.derived_keys(@key_salt) == [
               Plug.Crypto.KeyGenerator.generate("new secret", @key_salt),
               Plug.Crypto.KeyGenerator.generate("old secret", @key_salt)
             ]
    end
  end
end
