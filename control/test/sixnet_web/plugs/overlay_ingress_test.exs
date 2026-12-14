defmodule SixnetWeb.Plugs.OverlayIngressTest do
  @moduledoc """
  Who is on the other end of an overlay connection (master §2.2).

  Two halves, and the whole design is that S4 replaces one of them without
  touching the other. The **verifier** decides whether `X-Overlay-Peer` may be
  believed at all; **resolution** turns a believed address into the live node
  it names. The tests below are grouped that way on purpose — the resolution
  ones must go on passing verbatim after S4 swaps the verifier for its HMAC
  one.
  """

  use Sixnet.DataCase, async: true

  import Plug.Conn
  import Plug.Test
  import Sixnet.OverlayFixtures

  alias SixnetWeb.Plugs.OverlayIngress

  setup do
    scope = overlay_scope_fixture()
    {node, grant, _credential} = credentialled_node_fixture(scope)

    %{scope: scope, node: node, grant: grant, address: grant_address_string(grant)}
  end

  defp call(headers) do
    Enum.reduce(headers, conn(:get, "/overlay/self/config"), fn {name, value}, conn ->
      put_req_header(conn, name, value)
    end)
    |> OverlayIngress.call(OverlayIngress.init([]))
  end

  defp peer(address), do: call([{"x-overlay-peer", address}])

  defp error(conn), do: Jason.decode!(conn.resp_body)["error"]

  describe "resolution" do
    test "a live address resolves to its node, grant and organization", ctx do
      conn = peer(ctx.address)

      refute conn.halted
      assert conn.assigns.overlay_peer == ctx.address
      assert conn.assigns.overlay_node.id == ctx.node.id
      assert conn.assigns.overlay_grant.id == ctx.grant.id
      assert conn.assigns.overlay_org.id == ctx.scope.network_id
    end

    # A close revokes nothing: the node, its grant and its credential stand,
    # and the refusal is one the Connector retries. It exits on any 403, and
    # backs off on a 401 whose code it does not know.
    test "a closed organization's node is a 401, and is admitted again once it reopens", ctx do
      Sixnet.AccountsFixtures.mark_organization_closed(network_of(ctx.scope))

      conn = peer(ctx.address)

      assert conn.halted
      assert conn.status == 401
      assert error(conn) == "organization_closed"

      Sixnet.AccountsFixtures.mark_organization_closed(network_of(ctx.scope), nil)

      conn = peer(ctx.address)

      refute conn.halted
      assert conn.assigns.overlay_node.id == ctx.node.id
      assert conn.assigns.overlay_grant.id == ctx.grant.id
    end

    test "an address in nobody's prefix is forbidden" do
      # A well-formed overlay address whose organization index was never
      # allocated. The claim is fine; it names nothing.
      conn = peer("fd06:6e7:0:ffff::9")

      assert conn.halted
      assert conn.status == 403
      assert error(conn) == "unknown_peer"
    end

    test "an address outside the scheme is invalid rather than unknown" do
      for address <- ["2001:db8::1", "fd06:6e7:0:1::", "not-an-address", "10.0.0.1"] do
        conn = peer(address)

        assert conn.halted
        assert conn.status == 403
        assert error(conn) == "invalid_peer"
      end
    end

    test "Tailscale's range is refused: 6net left it, so a stray claim there attributes nothing" do
      conn = peer("fd7a:115c:a1e0:2::1")

      assert conn.halted
      assert conn.status == 403
      assert error(conn) == "invalid_peer"
    end

    test "a deactivated grant is an address the organization took back", ctx do
      {:ok, _grant} =
        Sixnet.Overlay.deactivate_address(ctx.scope, ctx.grant, "off the network")

      conn = peer(ctx.address)

      assert conn.halted
      assert conn.status == 403

      # The same answer as an address nobody ever held: a caller sweeping the
      # space must not learn which addresses were once live.
      assert error(conn) == "unknown_peer"
    end

    test "a revoked node is refused though its grant row survives", ctx do
      stub_head!()

      {:ok, _node} =
        Sixnet.Overlay.revoke_node(
          ctx.scope,
          ctx.node,
          network_of(ctx.scope),
          "the laptop was seized"
        )

      conn = peer(ctx.address)

      assert conn.halted
      assert conn.status == 403
      assert error(conn) == "unknown_peer"
    end
  end

  describe "the peer claim" do
    test "no header at all is a 401 — the gateway is what sets it" do
      conn = call([])

      assert conn.halted
      assert conn.status == 401
      assert error(conn) == "no_overlay_peer"
    end

    test "two headers are a 401 rather than a choice", ctx do
      conn =
        conn(:get, "/overlay/self/config")
        |> put_req_header("x-overlay-peer", ctx.address)
        |> prepend_req_headers([{"x-overlay-peer", "fd06:6e7:0:1::1"}])
        |> OverlayIngress.call(OverlayIngress.init([]))

      assert conn.halted
      assert conn.status == 401
      assert error(conn) == "ambiguous_peer"
    end

    test "every refusal is JSON, because the caller is a program" do
      conn = call([])

      assert get_resp_header(conn, "content-type") == [
               "application/json; charset=utf-8"
             ]
    end
  end

  describe "the verifier seam" do
    defmodule Refusing do
      @moduledoc false
      @behaviour Sixnet.Overlay.Ingress.PeerVerifier

      @impl Sixnet.Overlay.Ingress.PeerVerifier
      def verify(_claim), do: {:error, :peer_unverified}
    end

    defmodule Signature do
      @moduledoc false
      @behaviour Sixnet.Overlay.Ingress.PeerVerifier

      @impl Sixnet.Overlay.Ingress.PeerVerifier
      def verify(_claim), do: {:error, :bad_signature}
    end

    defmodule Recording do
      @moduledoc false
      @behaviour Sixnet.Overlay.Ingress.PeerVerifier

      @impl Sixnet.Overlay.Ingress.PeerVerifier
      def verify(claim) do
        send(self(), {:verified, claim})
        :ok
      end
    end

    test "a verifier that will not believe the header is a 401, not a 403", ctx do
      # What a deployment looks like before S4: nothing believes the header.
      # It is not a resolution failure and does not share resolution's status —
      # a 403 would send an operator looking at grants for a gateway problem.
      conn =
        conn(:get, "/overlay/self/config")
        |> put_req_header("x-overlay-peer", ctx.address)
        |> OverlayIngress.call(OverlayIngress.init(verifier: Refusing))

      assert conn.halted
      assert conn.status == 401
      assert error(conn) == "peer_unverified"
    end

    test "a refusal this slice has never heard of is still the claim's 401", ctx do
      # S4's verifier has a vocabulary of its own — a stale timestamp, a
      # signature that does not check out — and none of those words are in this
      # file. They are still the claim failing rather than the address, so the
      # status is read off the two reasons that ARE about the address and
      # everything else falls to 401. A 403 here would send whoever holds the
      # gateway looking at grants for a signing problem.
      conn =
        conn(:get, "/overlay/self/config")
        |> put_req_header("x-overlay-peer", ctx.address)
        |> OverlayIngress.call(OverlayIngress.init(verifier: Signature))

      assert conn.halted
      assert conn.status == 401
      assert error(conn) == "bad_signature"
    end

    test "the verifier is asked before anything is looked up", ctx do
      # An address that resolves perfectly well. It never gets that far, which
      # is what makes the seam a gate rather than a second opinion.
      conn =
        conn(:get, "/overlay/self/config")
        |> put_req_header("x-overlay-peer", ctx.address)
        |> OverlayIngress.call(OverlayIngress.init(verifier: Refusing))

      assert conn.status == 401
      refute Map.has_key?(conn.assigns, :overlay_node)
    end

    test "the verifier is handed the headers and the socket, and nothing else", ctx do
      conn(:get, "/overlay/self/config")
      |> put_req_header("x-overlay-peer", ctx.address)
      |> put_req_header("x-overlay-peer-sig", "sig-s4-will-check")
      |> put_req_header("x-overlay-peer-ts", "1756000000")
      |> OverlayIngress.call(OverlayIngress.init(verifier: Recording))

      assert_received {:verified, claim}

      assert claim == %{
               address: ctx.address,
               signature: "sig-s4-will-check",
               timestamp: "1756000000",
               remote_ip: {127, 0, 0, 1}
             }
    end

    test "a signature header sent twice is no signature at all", ctx do
      conn(:get, "/overlay/self/config")
      |> put_req_header("x-overlay-peer", ctx.address)
      |> put_req_header("x-overlay-peer-sig", "one")
      |> prepend_req_headers([{"x-overlay-peer-sig", "two"}])
      |> OverlayIngress.call(OverlayIngress.init(verifier: Recording))

      # Handing the verifier the first of two would let a caller send one value
      # for the signature to cover and another for a proxy to read.
      assert_received {:verified, %{signature: nil}}
    end

    test "the signature headers change nothing about resolution", ctx do
      conn =
        call([
          {"x-overlay-peer", ctx.address},
          {"x-overlay-peer-sig", "whatever-s4-will-check"},
          {"x-overlay-peer-ts", "1756000000"}
        ])

      # S3's verifier ignores both. The point of the assertion is that carrying
      # them changes nothing about the half S4 is not allowed to move.
      refute conn.halted
      assert conn.assigns.overlay_node.id == ctx.node.id
    end
  end
end
