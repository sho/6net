defmodule Sixnet.Overlay.IngressSignatureTest do
  @moduledoc """
  The signature that makes the gateway hop a boundary (master §2.2).

  Everything the gateway tells the listener about a connection is a header, so
  the only thing separating "the gateway said so" from "somebody on the docker
  network said so" is this MAC. The tests are therefore about the two ways it
  can fail — a signature that does not check out, and one that checks out but
  is old — and about the fact that those two are decided in that order.

  `async: false`: the last test takes the configured secret away, and that
  setting is installation-wide.
  """

  use ExUnit.Case, async: false

  alias Sixnet.Overlay.Ingress
  alias Sixnet.Overlay.IngressSignature

  @peer "fd06:6e7:0:1::2"

  setup do
    configured = Application.get_env(:sixnet, Ingress, [])
    on_exit(fn -> Application.put_env(:sixnet, Ingress, configured) end)

    :ok
  end

  defp configure(secret) do
    Application.put_env(
      :sixnet,
      Ingress,
      Keyword.put(Application.get_env(:sixnet, Ingress, []), :ingress_secret, secret)
    )

    :ok
  end

  defp mac(secret, payload),
    do: :crypto.mac(:hmac, :sha256, secret, payload) |> Base.url_encode64(padding: false)

  describe "mint/1 and verify/3" do
    test "a freshly minted header verifies" do
      {peer, unix_ts, signature} = IngressSignature.mint(@peer)

      assert peer == @peer
      assert_in_delta unix_ts, System.system_time(:second), 2
      assert {:ok, @peer} = IngressSignature.verify(peer, unix_ts, signature)
    end

    test "the signature is url-safe base64 without padding, so it survives a header" do
      {_peer, _unix_ts, signature} = IngressSignature.mint(@peer)

      refute signature =~ ~r/[+\/=]/
      assert {:ok, raw} = Base.url_decode64(signature, padding: false)
      assert byte_size(raw) == 32
    end

    test "sign/2 is what mint/1 stamps, so a caller can mint its own clock" do
      {peer, unix_ts, signature} = IngressSignature.mint(@peer)

      assert IngressSignature.sign(peer, unix_ts) == signature
    end
  end

  describe "a signature that does not check out" do
    test "a tampered peer does not verify" do
      {_peer, unix_ts, signature} = IngressSignature.mint(@peer)

      assert {:error, :bad_signature} =
               IngressSignature.verify("fd06:6e7:0:1::9", unix_ts, signature)
    end

    test "a tampered timestamp does not verify" do
      {peer, unix_ts, signature} = IngressSignature.mint(@peer)

      assert {:error, :bad_signature} = IngressSignature.verify(peer, unix_ts + 1, signature)
    end

    test "a signature made with a different secret does not verify" do
      unix_ts = System.system_time(:second)

      forged =
        :crypto.mac(:hmac, :sha256, "another secret entirely", "#{@peer}:#{unix_ts}")
        |> Base.url_encode64(padding: false)

      assert {:error, :bad_signature} = IngressSignature.verify(@peer, unix_ts, forged)
    end

    test "a malformed signature is refused rather than raised on" do
      unix_ts = System.system_time(:second)

      for signature <- ["not base64!!", "", "AAAA", String.duplicate("A", 43)] do
        assert {:error, :bad_signature} = IngressSignature.verify(@peer, unix_ts, signature)
      end
    end
  end

  describe "the thirty-second window" do
    test "a header older than the window is stale" do
      unix_ts = System.system_time(:second) - 31

      assert {:error, :stale_signature} =
               IngressSignature.verify(@peer, unix_ts, IngressSignature.sign(@peer, unix_ts))
    end

    test "a header from further ahead than the skew allowance is stale too" do
      unix_ts = System.system_time(:second) + 31

      assert {:error, :stale_signature} =
               IngressSignature.verify(@peer, unix_ts, IngressSignature.sign(@peer, unix_ts))
    end

    test "the edge of the window is still fresh, in both directions" do
      for offset <- [-29, 29] do
        unix_ts = System.system_time(:second) + offset

        assert {:ok, @peer} =
                 IngressSignature.verify(@peer, unix_ts, IngressSignature.sign(@peer, unix_ts))
      end
    end

    test "a stale header with a forged signature is a forgery, not a stale one" do
      # The MAC is checked before the clock, so the answer to a bad signature
      # never depends on how old the caller claimed to be. A verifier that
      # checked the clock first would tell an attacker sweeping timestamps
      # which of them the secret would have covered.
      unix_ts = System.system_time(:second) - 3600

      assert {:error, :bad_signature} =
               IngressSignature.verify(@peer, unix_ts, IngressSignature.sign(@peer, unix_ts + 1))
    end
  end

  describe "a rotation window" do
    # Two secrets are configured while an operator moves the fleet from one to
    # the other: the gateway containers roll one at a time, so for the length
    # of that roll both values are in flight and refusing either would be an
    # outage. The head of the list is the only one that signs, so the moment
    # the previous value is dropped nothing has to change on the minting side.
    setup do
      configure(["the current secret", "the previous secret"])
    end

    test "a header signed with the previous secret still verifies" do
      unix_ts = System.system_time(:second)

      assert {:ok, @peer} =
               IngressSignature.verify(
                 @peer,
                 unix_ts,
                 mac("the previous secret", "#{@peer}:#{unix_ts}")
               )
    end

    test "a header signed with the current secret verifies" do
      unix_ts = System.system_time(:second)

      assert {:ok, @peer} =
               IngressSignature.verify(
                 @peer,
                 unix_ts,
                 mac("the current secret", "#{@peer}:#{unix_ts}")
               )
    end

    test "a third value is nobody's secret" do
      unix_ts = System.system_time(:second)

      assert {:error, :bad_signature} =
               IngressSignature.verify(
                 @peer,
                 unix_ts,
                 mac("the secret before last", "#{@peer}:#{unix_ts}")
               )
    end

    test "the previous secret never signs — only the head of the list mints" do
      {_peer, unix_ts, signature} = IngressSignature.mint(@peer)

      assert signature == mac("the current secret", "#{@peer}:#{unix_ts}")
      refute signature == mac("the previous secret", "#{@peer}:#{unix_ts}")
      assert IngressSignature.sign(@peer, unix_ts) == signature
    end

    test "a rotation that has finished stops believing the value it left" do
      unix_ts = System.system_time(:second)
      previous = mac("the previous secret", "#{@peer}:#{unix_ts}")

      configure(["the current secret"])

      assert {:error, :bad_signature} = IngressSignature.verify(@peer, unix_ts, previous)
    end

    test "a single binary is still a whole configuration" do
      configure("the only secret")

      {peer, unix_ts, signature} = IngressSignature.mint(@peer)

      assert signature == mac("the only secret", "#{peer}:#{unix_ts}")
      assert {:ok, @peer} = IngressSignature.verify(peer, unix_ts, signature)
    end

    test "an empty previous is not a candidate every unsigned request matches" do
      configure(["the current secret", ""])

      unix_ts = System.system_time(:second)

      assert {:error, :bad_signature} = IngressSignature.verify(@peer, unix_ts, mac("", "x"))

      assert {:ok, @peer} =
               IngressSignature.verify(@peer, unix_ts, IngressSignature.sign(@peer, unix_ts))
    end
  end

  describe "with no secret configured" do
    setup do
      Application.put_env(
        :sixnet,
        Ingress,
        Keyword.delete(Application.get_env(:sixnet, Ingress, []), :ingress_secret)
      )

      :ok
    end

    test "minting raises rather than signing with nil" do
      assert_raise RuntimeError, ~r/OVERLAY_INGRESS_SECRET/, fn ->
        IngressSignature.mint(@peer)
      end
    end

    test "verifying raises rather than admitting everything" do
      assert_raise RuntimeError, ~r/OVERLAY_INGRESS_SECRET/, fn ->
        IngressSignature.verify(@peer, System.system_time(:second), "AAAA")
      end
    end

    test "an empty secret is no secret" do
      Application.put_env(
        :sixnet,
        Ingress,
        Keyword.put(Application.get_env(:sixnet, Ingress, []), :ingress_secret, "")
      )

      assert_raise RuntimeError, ~r/OVERLAY_INGRESS_SECRET/, fn ->
        IngressSignature.mint(@peer)
      end
    end
  end
end
