defmodule Sixnet.Overlay.IngressSignedPeerTest do
  @moduledoc """
  S4's peer verifier, and the whole of "the ingress gains signature checking".

  Two halves, matching the seam S3 left. The first is the verifier on its own:
  a claim is plain data, so what a signed header is worth can be decided
  without a socket. The second is that same verifier under
  `SixnetWeb.Plugs.OverlayIngress`, proving the two things the swap has to
  be true of — a signed peer still resolves to its node, and every way of
  failing to be signed is a 401 rather than the 403 that would send an operator
  looking at grants for a signing problem.

  `async: true` and no application env is written anywhere in this file: the
  secret is `config/test.exs`'s, and the verifier is passed to `init/1`
  explicitly rather than configured, so nothing here is installation-wide.
  """

  use Sixnet.DataCase, async: true

  import Plug.Conn
  import Plug.Test
  import Sixnet.OverlayFixtures

  alias Sixnet.Overlay.Ingress
  alias Sixnet.Overlay.Ingress.SignedPeer
  alias Sixnet.Overlay.IngressSignature
  alias SixnetWeb.Plugs.OverlayIngress

  setup do
    stub_head!()

    scope = overlay_scope_fixture()
    {node, grant, _credential} = credentialled_node_fixture(scope)

    %{scope: scope, node: node, grant: grant, address: grant_address_string(grant)}
  end

  defp claim(address, fields \\ []) do
    {_peer, unix_ts, signature} = IngressSignature.mint(address)

    %{
      address: address,
      signature: Keyword.get(fields, :signature, signature),
      timestamp: Keyword.get(fields, :timestamp, Integer.to_string(unix_ts)),
      remote_ip: Keyword.get(fields, :remote_ip, {127, 0, 0, 1})
    }
  end

  defp signed_at(address, unix_ts),
    do:
      claim(address, signature: IngressSignature.sign(address, unix_ts), timestamp: "#{unix_ts}")

  describe "the claim" do
    test "a correctly signed address is believed", ctx do
      assert :ok = SignedPeer.verify(claim(ctx.address))
    end

    test "an unsigned claim is refused — the header alone is not evidence", ctx do
      assert {:error, :unsigned_peer} = SignedPeer.verify(claim(ctx.address, signature: nil))
      assert {:error, :unsigned_peer} = SignedPeer.verify(claim(ctx.address, timestamp: nil))

      assert {:error, :unsigned_peer} =
               SignedPeer.verify(claim(ctx.address, signature: nil, timestamp: nil))
    end

    test "a signature over a different address than the one presented is refused", ctx do
      other = IngressSignature.sign("fd06:6e7:0:9::9", System.system_time(:second))

      assert {:error, :bad_signature} = SignedPeer.verify(claim(ctx.address, signature: other))
    end

    test "a signature made with another secret is refused", ctx do
      unix_ts = System.system_time(:second)

      forged =
        :crypto.mac(:hmac, :sha256, "wrong", "#{ctx.address}:#{unix_ts}")
        |> Base.url_encode64(padding: false)

      assert {:error, :bad_signature} =
               SignedPeer.verify(claim(ctx.address, signature: forged, timestamp: "#{unix_ts}"))
    end

    test "a timestamp that is not a whole number is refused, not raised on", ctx do
      for timestamp <- ["soon", "", "17.5", "1756000000abc", " 1756000000"] do
        assert {:error, :bad_signature} =
                 SignedPeer.verify(claim(ctx.address, timestamp: timestamp))
      end
    end

    test "a signed timestamp cannot be respelled and still ride its signature", ctx do
      # `Integer.parse/1` accepts a leading sign and ignores leading zeros, so
      # "+1756000000" and "0001756000000" both parse to the second the gateway
      # signed. Without the digits-only guard the SAME signature would cover
      # more than one header value, which is one header meaning two things.
      unix_ts = System.system_time(:second)
      signature = IngressSignature.sign(ctx.address, unix_ts)

      for timestamp <- ["+#{unix_ts}", "00#{unix_ts}", "-#{unix_ts}"] do
        assert {:error, :bad_signature} =
                 SignedPeer.verify(claim(ctx.address, signature: signature, timestamp: timestamp))
      end

      assert :ok =
               SignedPeer.verify(
                 claim(ctx.address, signature: signature, timestamp: "#{unix_ts}")
               )
    end

    test "a header replayed outside the window is stale", ctx do
      assert {:error, :stale_signature} =
               SignedPeer.verify(signed_at(ctx.address, System.system_time(:second) - 45))
    end

    test "the socket is not consulted — the signature is the boundary", ctx do
      # The gateway is a separate container, so its requests never arrive from
      # loopback. A verifier that also wanted a loopback client would refuse
      # every real one, and one that accepted a loopback client without a
      # signature would be S3's bypass wearing S4's name.
      assert :ok = SignedPeer.verify(claim(ctx.address, remote_ip: {10, 0, 5, 7}))

      assert {:error, :unsigned_peer} =
               SignedPeer.verify(claim(ctx.address, signature: nil, remote_ip: {127, 0, 0, 1}))
    end

    test "the dev bypass is inert behind this verifier", ctx do
      # `config/test.exs` has `insecure_loopback: true` and every
      # `Plug.Test.conn/2` comes from `127.0.0.1`, which is exactly the
      # combination S3's verifier admits. Swapping the module is what takes the
      # bypass away, and this is that claim.
      assert Application.get_env(:sixnet, Ingress)[:insecure_loopback] == true

      assert {:error, :unsigned_peer} = SignedPeer.verify(claim(ctx.address, signature: nil))
    end
  end

  describe "through the ingress plug" do
    defp call(conn), do: OverlayIngress.call(conn, OverlayIngress.init(verifier: SignedPeer))

    defp request(address, fields \\ []) do
      claim = claim(address, fields)

      Enum.reduce(
        [
          {"x-overlay-peer", claim.address},
          {"x-overlay-peer-sig", claim.signature},
          {"x-overlay-peer-ts", claim.timestamp}
        ],
        conn(:get, "/overlay/self/config"),
        fn
          {_name, nil}, conn -> conn
          {name, value}, conn -> put_req_header(conn, name, value)
        end
      )
    end

    defp error(conn), do: Jason.decode!(conn.resp_body)["error"]

    test "a signed peer resolves to its node, grant and organization", ctx do
      conn = call(request(ctx.address))

      refute conn.halted
      assert conn.assigns.overlay_peer == ctx.address
      assert conn.assigns.overlay_node.id == ctx.node.id
      assert conn.assigns.overlay_grant.id == ctx.grant.id
      assert conn.assigns.overlay_org.id == ctx.scope.network_id
    end

    test "an unsigned header is a 401 — the gateway is what signs it", ctx do
      conn = call(request(ctx.address, signature: nil))

      assert conn.halted
      assert conn.status == 401
      assert error(conn) == "unsigned_peer"
    end

    test "a replayed header is a 401", ctx do
      unix_ts = System.system_time(:second) - 45

      conn =
        call(
          request(ctx.address,
            signature: IngressSignature.sign(ctx.address, unix_ts),
            timestamp: "#{unix_ts}"
          )
        )

      assert conn.halted
      assert conn.status == 401
      assert error(conn) == "stale_signature"
    end

    test "a forged signature is a 401", ctx do
      conn = call(request(ctx.address, signature: "AAAA"))

      assert conn.halted
      assert conn.status == 401
      assert error(conn) == "bad_signature"
    end

    test "a signature header sent twice is no signature at all", ctx do
      # The plug collapses a duplicated header to `nil` rather than picking
      # one, so ambiguity arrives here as "unsigned" and never as a value one
      # party signed and another read.
      conn =
        ctx.address
        |> request()
        |> prepend_req_headers([{"x-overlay-peer-sig", "two"}])
        |> call()

      assert conn.halted
      assert conn.status == 401
      assert error(conn) == "unsigned_peer"
    end

    test "a signed address that is not an address at all is a 403" do
      # The claim was perfect and the address is nonsense, so the refusal is
      # resolution's rather than the signature's: `:invalid_peer` sends an
      # operator to the gateway's WhoIs, not to its secret.
      conn = call(request("not-an-address"))

      assert conn.halted
      assert conn.status == 403
      assert error(conn) == "invalid_peer"
    end

    test "a signed address that names nothing is still the address's 403" do
      # Signing does not make an address exist. The two halves stay separate:
      # the claim was fine, and it is resolution that had nothing to say.
      conn = call(request("fd06:6e7:0:ffff::9"))

      assert conn.halted
      assert conn.status == 403
      assert error(conn) == "unknown_peer"
    end

    test "a revoked node is refused though its header signs perfectly", ctx do
      {:ok, _node} =
        Sixnet.Overlay.revoke_node(
          ctx.scope,
          ctx.node,
          network_of(ctx.scope),
          "the laptop was seized"
        )

      conn = call(request(ctx.address))

      assert conn.halted
      assert conn.status == 403
      assert error(conn) == "unknown_peer"
    end
  end

  describe "the configured verifier" do
    test "it is the behaviour the seam names" do
      assert Sixnet.Overlay.Ingress.PeerVerifier in SignedPeer.module_info(:attributes)[
               :behaviour
             ]
    end
  end
end
