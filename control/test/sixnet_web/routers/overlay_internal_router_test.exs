defmodule SixnetWeb.OverlayInternalRouterTest do
  @moduledoc """
  The gateway's own door, end to end through the router the listener serves.

  Two refusals carry this surface and both are tested through
  `SixnetWeb.OverlayRouter` rather than the internal router alone — the
  ordering *is* the security property. `/internal/*` has to be branched off
  before `SixnetWeb.Plugs.OverlayIngress`, because the gateway has no
  overlay address and the ingress would refuse it; and a request that DOES
  carry an overlay peer header has to be refused here, because the gateway
  stamps that header on everything it forwards, so carrying one means a node
  sent it.

  `async: false`: the bearer is keyed by installation-wide application env, and
  the tests set a known secret.
  """

  use Sixnet.DataCase, async: false

  import Sixnet.CertificateAssertions
  import Sixnet.OverlayFixtures
  import Plug.Conn
  import Plug.Test

  alias Sixnet.Overlay.CA
  alias Sixnet.Overlay.CAKey
  alias Sixnet.Overlay.Ingress
  alias Sixnet.Overlay.InternalToken
  alias Sixnet.Overlay.Prefix
  alias SixnetWeb.OverlayRouter

  @opts OverlayRouter.init([])
  @path "/internal/gateway/cert"
  @address "fd06:6e7:0:1::a"
  @secret "test overlay internal router secret"

  setup do
    configured = Application.get_env(:sixnet, Ingress, [])
    on_exit(fn -> Application.put_env(:sixnet, Ingress, configured) end)

    Application.put_env(
      :sixnet,
      Ingress,
      Keyword.put(configured, :ingress_secret, @secret)
    )

    stub_head!()
    %{node: gateway, grant: grant} = gateway_fixture(overlay_scope_fixture())
    address = grant_address_string(grant)
    Process.put(:held, address)

    %{gateway: gateway, address: address}
  end

  # Asks for the address the gateway holds, unless told another body.
  defp request(opts \\ []) do
    body = Keyword.get(opts, :body, %{addresses: [Process.get(:held)]})

    conn(:post, @path, Jason.encode!(body))
    |> put_req_header("content-type", "application/json")
    |> then(fn conn ->
      case Keyword.get(opts, :bearer, :valid) do
        :valid -> put_req_header(conn, "authorization", "Bearer " <> InternalToken.mint())
        nil -> conn
        bearer -> put_req_header(conn, "authorization", bearer)
      end
    end)
    |> then(fn conn ->
      Enum.reduce(Keyword.get(opts, :headers, []), conn, fn {name, value}, conn ->
        put_req_header(conn, name, value)
      end)
    end)
    |> OverlayRouter.call(@opts)
  end

  defp body(conn), do: Jason.decode!(conn.resp_body)
  defp error(conn), do: body(conn)["error"]

  # A bearer built from a raw secret, the way the Go gateway builds one. Here
  # so a test can mint under a secret this deployment is not configured with.
  defp token(secret, unix_ts) do
    payload = "gateway:#{unix_ts}"
    key = Plug.Crypto.KeyGenerator.generate(secret, "overlay internal bearer v1")

    Base.url_encode64(payload, padding: false) <>
      "." <> Base.url_encode64(:crypto.mac(:hmac, :sha256, key, payload), padding: false)
  end

  describe "POST /internal/gateway/cert" do
    test "a valid bearer gets a certificate, its key, and the root to chain it to" do
      conn = request()

      assert conn.status == 200

      assert %{
               "certificate_pem" => certificate_pem,
               "private_key_pem" => private_key_pem,
               "ca_pem" => ca_pem,
               "not_before" => not_before,
               "not_after" => not_after
             } = body(conn)

      assert certificate_pem =~ "BEGIN CERTIFICATE"
      assert private_key_pem =~ "BEGIN EC PRIVATE KEY"
      assert ca_pem == CA.trust_pem()
      assert {:ok, _, _} = DateTime.from_iso8601(not_before)
      assert {:ok, _, _} = DateTime.from_iso8601(not_after)
    end

    test "the leaf it hands back really chains to the root it hands back" do
      %{"certificate_pem" => certificate_pem, "ca_pem" => ca_pem} = body(request())

      assert_valid_chain(der(ca_pem), [der(certificate_pem)])
    end

    test "it mints the root on the first ask and reuses it after" do
      assert Repo.aggregate(CAKey, :count) == 0

      first = body(request())["ca_pem"]

      assert Repo.aggregate(CAKey, :count) == 1
      assert body(request())["ca_pem"] == first
      assert Repo.aggregate(CAKey, :count) == 1
    end

    test "every call issues a fresh key, so a renewal is just another call" do
      first = body(request())
      second = body(request())

      refute first["private_key_pem"] == second["private_key_pem"]
      refute first["certificate_pem"] == second["certificate_pem"]
      assert first["ca_pem"] == second["ca_pem"]
    end
  end

  describe "the bearer" do
    test "no authorization header is 401" do
      conn = request(bearer: nil)

      assert conn.status == 401
      assert error(conn) == "invalid_bearer"
    end

    test "a bearer signed with the wrong secret is 401" do
      conn = request(bearer: "Bearer " <> token("another secret", System.system_time(:second)))

      assert conn.status == 401
      assert error(conn) == "invalid_bearer"
    end

    test "an expired bearer is 401" do
      conn = request(bearer: "Bearer " <> token(@secret, System.system_time(:second) - 120))

      assert conn.status == 401
      assert error(conn) == "invalid_bearer"
    end

    test "a bearer without the Bearer scheme is 401" do
      conn = request(bearer: InternalToken.mint())

      assert conn.status == 401
    end

    test "nothing is issued for a refused caller" do
      assert request(bearer: nil).status == 401
      assert Repo.aggregate(CAKey, :count) == 0
    end
  end

  describe "an overlay peer is never a caller here" do
    test "X-Overlay-Peer is 403 even WITH a valid bearer" do
      conn = request(headers: [{"x-overlay-peer", @address}])

      assert conn.status == 403
      assert error(conn) == "overlay_peer_on_internal_surface"
    end

    test "the timestamp header alone is 403" do
      conn = request(headers: [{"x-overlay-peer-ts", "1788000000"}])

      assert conn.status == 403
    end

    test "the signature header alone is 403" do
      conn = request(headers: [{"x-overlay-peer-sig", "whatever"}])

      assert conn.status == 403
    end

    test "the peer refusal comes before the bearer, so no bearer is still 403" do
      conn = request(bearer: nil, headers: [{"x-overlay-peer", @address}])

      assert conn.status == 403
      assert error(conn) == "overlay_peer_on_internal_surface"
    end
  end

  describe "the request body" do
    test "a body that is not a list of addresses is 422" do
      assert request(body: %{addresses: "fd06:6e7::1"}).status == 422
      assert request(body: %{addresses: [1, 2]}).status == 422
      assert request(body: %{}).status == 422
    end

    test "an address outside the overlay's own space is refused" do
      conn = request(body: %{addresses: ["2001:db8::1"]})

      assert conn.status == 422
      assert error(conn) == "invalid_address"
    end

    test "an address that is not an address at all is refused" do
      conn = request(body: %{addresses: ["not an address"]})

      assert conn.status == 422
      assert error(conn) == "invalid_address"
    end

    test "the IPv4 spelling of an overlay address is refused" do
      conn = request(body: %{addresses: ["10.0.0.1"]})

      assert conn.status == 422
      assert error(conn) == "invalid_address"
    end

    test "no addresses at all is refused rather than silently issued" do
      conn = request(body: %{addresses: []})

      assert conn.status == 422
      assert error(conn) == "no_addresses"
    end

    # What a node reads from the gateway in one certificate message
    # (`maxHandshakeCertificateMsg` in Go's `crypto/tls`), and what one address
    # is of it: a tag, a length and sixteen octets.
    @certificate_message 262_144
    @address_in_certificate 18

    test "as many addresses as a certificate can carry to a node are all named in it", ctx do
      count = div(@certificate_message - 1_024, @address_in_certificate)
      addresses = held!(ctx.gateway, count)

      conn = request(body: %{addresses: Enum.map(addresses, &in_full/1)})

      assert conn.status == 200
      pem = body(conn)["certificate_pem"]
      certificate = der(pem)
      assert named_addresses(pem) == addresses

      # Another thousand bytes of them would not fit.
      assert byte_size(certificate) in (@certificate_message - 1_024)..@certificate_message
    end

    test "a longer body than any such list is refused, and nothing is issued" do
      addresses = longest(div(1_048_576, byte_size(hd(longest(1))) + 3) + 1)
      assert byte_size(Jason.encode!(%{addresses: addresses})) > 1_048_576

      assert_raise Plug.Parsers.RequestTooLargeError, fn ->
        request(body: %{addresses: addresses})
      end

      # What was sent before the error was raised again for the log.
      assert_received {_ref, {413, _headers, answer}}
      assert Jason.decode!(answer) == %{"error" => "invalid_request"}
      assert Repo.aggregate(CAKey, :count) == 0
    end

    test "a caller with no bearer is refused before its body is read" do
      conn = request(bearer: nil, body: %{addresses: longest(20_000)})

      assert conn.status == 401
      assert error(conn) == "invalid_bearer"
    end
  end

  # Addresses written in full: eight groups of four digits.
  defp longest(count) do
    for host <- 1..count, do: "fd06:06e7:0000:ffff:ffff:0000:ffff:" <> hextet(0x1000 + host)
  end

  defp in_full(address) do
    {:ok, tuple} = address |> String.to_charlist() |> :inet.parse_ipv6strict_address()
    tuple |> Tuple.to_list() |> Enum.map_join(":", &hextet/1)
  end

  defp hextet(number),
    do: number |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(4, "0")

  # So many networks with the gateway in each, and its addresses there. The
  # rows alone: what is asked is the size of the answer.
  defp held!(gateway, count) do
    prefixes = for index <- 1..count, do: Prefix.for_index(0x1000_0000 + index)

    Repo.query!(
      """
      WITH made AS (
        INSERT INTO networks (id, name, slug, overlay_prefix, inserted_at, updated_at)
        SELECT uuidv7(), 'Network', 'held-' || n, prefix, now(), now()
        FROM unnest($1::inet[]) WITH ORDINALITY AS asked (prefix, n)
        RETURNING id
      )
      INSERT INTO node_grants (node_id, organization_id, host_index, dns_label, inserted_at, updated_at)
      SELECT $2, id, 1, 'gateway', now(), now() FROM made
      """,
      [prefixes, Ecto.UUID.dump!(gateway.id)]
    )

    # A table filled in one transaction has no statistics, and a service's
    # tables have.
    for table <- ~w(networks node_grants), do: Repo.query!("ANALYZE #{table}")

    for prefix <- prefixes do
      %Postgrex.INET{address: address} = Prefix.address(prefix, 1)
      address |> :inet.ntoa() |> to_string()
    end
  end

  describe "an issuer that cannot answer" do
    test "a root that cannot be read or minted is a 500, not a crash" do
      refuse_ca_key_inserts()

      conn = request()

      assert conn.status == 500
      assert error(conn) == "internal_error"
    end
  end

  describe "the surface's own shape" do
    test "an unknown path under /internal is 404, not an ingress refusal" do
      conn =
        conn(:post, "/internal/nothing/here", "{}")
        |> put_req_header("content-type", "application/json")
        |> put_req_header("authorization", "Bearer " <> InternalToken.mint())
        |> OverlayRouter.call(@opts)

      assert conn.status == 404
      assert error(conn) == "not_found"
    end

    test "the internal branch runs before the ingress, so no node is ever resolved" do
      conn = request()

      refute conn.assigns[:overlay_node]
      refute conn.assigns[:overlay_peer]
    end

    test "a node-facing route still goes through the ingress and is refused without a peer" do
      conn = conn(:get, "/overlay/self/config") |> OverlayRouter.call(@opts)

      assert conn.status == 401
      assert error(conn) == "no_overlay_peer"
    end
  end

  # The one failure `Sixnet.Overlay.issue_gateway_cert/1` can answer with
  # that is not about the request: the root could not be written, because a
  # writer the advisory lock does not know about reached the partial unique
  # index first. The lock makes that race unreachable from a test, so the index
  # is made to raise the violation it would have raised. The trigger and the
  # function go away with the test's transaction.
  defp refuse_ca_key_inserts do
    Repo.query!("""
    CREATE FUNCTION overlay_ca_keys_refuse_insert() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      RAISE unique_violation USING CONSTRAINT = 'overlay_ca_keys_label_index';
    END;
    $$
    """)

    Repo.query!("""
    CREATE TRIGGER refuse_insert BEFORE INSERT ON overlay_ca_keys
    FOR EACH ROW EXECUTE FUNCTION overlay_ca_keys_refuse_insert()
    """)
  end

  defp der(pem) do
    [{:Certificate, der, :not_encrypted}] = :public_key.pem_decode(pem)
    der
  end
end
