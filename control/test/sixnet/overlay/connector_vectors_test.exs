defmodule Sixnet.Overlay.ConnectorVectorsTest do
  use ExUnit.Case, async: false

  alias Sixnet.Overlay.Ingress
  alias Sixnet.Overlay.IngressSignature
  alias Sixnet.Overlay.InternalToken
  alias Sixnet.RecordedFixture

  setup do
    previous = Application.get_env(:sixnet, Ingress, [])
    on_exit(fn -> Application.put_env(:sixnet, Ingress, previous) end)
    :ok
  end

  test "record every field signed by the gateway using invented test keys" do
    vectors =
      for {name, secret, peer, timestamp} <- [
            {"ordinary", "overlay wire vector secret", "fd06:6e7:0:1::2", 1_756_000_000},
            {"another organization", "overlay wire vector secret", "fd06:6e7:0:2::1a", 1},
            {"another key", "another secret entirely", "fd06:6e7:0:ffff::ffff", 2_147_483_647},
            {"zero second", "x", "fd06:6e7::1", 0}
          ] do
        Application.put_env(:sixnet, Ingress, ingress_secret: secret)
        signature = IngressSignature.sign(peer, timestamp)
        bearer = bearer(timestamp)

        # A valid old signature reaches the clock check; changing either
        # signed field must fail authentication before that check.
        assert {:error, :stale_signature} =
                 IngressSignature.verify(peer, timestamp, signature)

        assert {:error, :bad_signature} =
                 IngressSignature.verify(peer <> "1", timestamp, signature)

        assert {:error, :bad_signature} =
                 IngressSignature.verify(peer, timestamp + 1, signature)

        assert {:ok, :gateway} = InternalToken.verify(bearer, timestamp)

        # Hold the deterministic bearer writer to the real mint, including
        # its subject, derivation and encoding, without recording the clock.
        minted = InternalToken.mint()
        [encoded, _signature] = String.split(minted, ".")
        ["gateway", second] = encoded |> Base.url_decode64!(padding: false) |> String.split(":")
        assert minted == bearer(String.to_integer(second))

        %{
          name: name,
          secret: secret,
          peer: peer,
          unix_ts: timestamp,
          signature: signature,
          bearer: bearer
        }
      end

    RecordedFixture.pin_file!(
      "test/fixtures/connector/peer_header_vectors.json",
      RecordedFixture.json(%{vectors: vectors})
    )
  end

  defp bearer(timestamp) do
    [key | _] = IngressSignature.derived_keys("overlay internal bearer v1")
    payload = "gateway:#{timestamp}"

    Base.url_encode64(payload, padding: false) <>
      "." <> Base.url_encode64(:crypto.mac(:hmac, :sha256, key, payload), padding: false)
  end
end
