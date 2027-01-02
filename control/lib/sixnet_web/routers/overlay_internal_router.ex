defmodule SixnetWeb.OverlayInternalRouter do
  @moduledoc """
  The gateway-facing surface: the one route that is **not** reached over the
  overlay.

  `SixnetWeb.OverlayRouter`'s three routes belong to nodes, which reach them
  through the gateway. This one belongs to the gateway itself, which reaches it
  over the kamal docker network, and it exists because the gateway's TLS
  private key must not travel on the overlay and must not be in a config
  document. So the gateway asks for a leaf here, holding the one secret it
  already has.

  | Route | Who it is | What it answers |
  |---|---|---|
  | `POST /internal/gateway/cert` | `Sixnet.Overlay.InternalToken` | a leaf, its key, and the roots nodes are told to trust |

  It shares a listener with the node-facing router rather than binding a second
  port, because the two are the same container reached from two sides of the
  same network and a second `Bandit` would be a second thing to bind, configure
  and forget to firewall. What separates them is not the port, it is the two
  refusals below.

  ## An overlay peer is never a caller here

  Every request the gateway forwards off the overlay carries
  `X-Overlay-Peer` — the gateway sets it on everything, unconditionally
  (master §2.2). So a request that carries one *arrived through the gateway*,
  which means a node sent it, and no node may ask for the gateway's key. Any of
  the three headers is a **403** before anything else is read, and that check
  is first on purpose: it does not depend on the bearer being wrong, so a node
  that had somehow obtained a valid bearer is still refused.

  A missing or unacceptable bearer is a **401**, the same shape
  `SixnetWeb.Plugs.OverlayIngress` uses for a claim it will not believe. A
  body that is not a list of overlay addresses is a **422**, and so is a list
  with none on it that a gateway's node holds: `invalid_address`. Where some are
  held the certificate names those, and the answer does not say which were left
  out: the certificate does. An issuer that could not read or mint the root is a
  **500** — a clause, not a fall-through.

  ## Every answer is JSON with one key

  The caller is a program — the Go gateway's `certs.go` — so a refusal says on
  the wire what it means. `handle_errors/2` keeps that true for the failures no
  route wrote a clause for.
  """

  use Plug.Router
  use Plug.ErrorHandler

  alias Sixnet.Overlay

  # The gateway's own three, whatever their case: `Plug.Conn` lowercases
  # header names on the way in, so one spelling each is the whole list.
  @peer_headers ["x-overlay-peer", "x-overlay-peer-ts", "x-overlay-peer-sig"]

  plug :refuse_overlay_peer
  plug :authenticate

  # The only body this router reads is the list of addresses a certificate is to
  # name, one for each network the gateway is in. What bounds it is the
  # certificate: a node reads one of at most 256 KB from the gateway (Go's
  # `crypto/tls`, `maxHandshakeCertificateMsg`), and each address is 18 bytes
  # of that. 1 MiB holds as many addresses as such a certificate does with each
  # written in full: eight groups of four digits, its quotes and its comma, 42
  # bytes. The parser runs after the bearer rather than before it: an
  # unauthenticated caller does not get to make this listener buffer.
  plug Plug.Parsers,
    parsers: [:json],
    pass: ["application/json"],
    json_decoder: Jason,
    length: 1_048_576

  plug :match
  plug :dispatch

  post "/internal/gateway/cert" do
    case addresses(conn.body_params) do
      {:ok, addresses} -> issued(conn, Overlay.issue_gateway_cert(addresses))
      :error -> json(conn, 422, %{error: :invalid_request})
    end
  end

  match _ do
    json(conn, 404, %{error: :not_found})
  end

  @impl Plug.ErrorHandler
  def handle_errors(conn, %{reason: reason}) do
    json(conn, status_of(reason), %{error: error_of(reason)})
  end

  defp status_of(%{plug_status: status}), do: status
  defp status_of(_reason), do: 500

  defp error_of(%Plug.Parsers.ParseError{}), do: :invalid_request
  defp error_of(%Plug.Parsers.UnsupportedMediaTypeError{}), do: :invalid_request
  defp error_of(%Plug.Parsers.RequestTooLargeError{}), do: :invalid_request
  defp error_of(_reason), do: :internal_error

  # First, and independent of the bearer: see "An overlay peer is never a
  # caller here". A node with a stolen bearer is still a node.
  defp refuse_overlay_peer(conn, _opts) do
    if Enum.any?(@peer_headers, &(get_req_header(conn, &1) != [])) do
      halt(json(conn, 403, %{error: :overlay_peer_on_internal_surface}))
    else
      conn
    end
  end

  defp authenticate(conn, _opts) do
    with [presented] <- get_req_header(conn, "authorization"),
         "Bearer " <> token <- presented,
         {:ok, :gateway} <- Overlay.admit_internal_bearer(token) do
      conn
    else
      _refused -> halt(json(conn, 401, %{error: :invalid_bearer}))
    end
  end

  # A list of strings and nothing else. Which of them the gateway holds is
  # `Sixnet.Overlay.issue_gateway_cert/1`'s to decide; what this refuses is a
  # body that is not a list of addresses at all, which is a 422 rather than a
  # 400 because the request parsed and the content did not.
  defp addresses(%{"addresses" => addresses}) when is_list(addresses) do
    if Enum.all?(addresses, &is_binary/1), do: {:ok, addresses}, else: :error
  end

  defp addresses(_body), do: :error

  defp issued(conn, {:ok, leaf}) do
    json(conn, 200, %{
      certificate_pem: leaf.certificate_pem,
      private_key_pem: leaf.private_key_pem,
      ca_pem: leaf.ca_pem,
      not_before: leaf.not_before,
      not_after: leaf.not_after
    })
  end

  defp issued(conn, {:error, reason}) when reason in [:invalid_address, :no_addresses],
    do: json(conn, 422, %{error: reason})

  # Anything else the issuer answers is ours, not the caller's: the root could
  # not be read or minted — a writer the advisory lock does not know about beat
  # this transaction to the partial unique index, say. Written as a clause
  # rather than left to `handle_errors/2` because a 500 the gateway can parse
  # and retry is a decision, and falling through a `CaseClauseError` into the
  # same status code would be an accident that happened to land on it. The
  # reason is not put on the wire: the caller can do nothing with it, and the
  # crash report is where an operator looks.
  defp issued(conn, {:error, _reason}), do: json(conn, 500, %{error: :internal_error})

  defp json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end
end
