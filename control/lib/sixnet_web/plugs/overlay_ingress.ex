defmodule SixnetWeb.Plugs.OverlayIngress do
  @moduledoc """
  The first plug on every overlay listener route: who is on the other end of
  this connection (master §2.2).

  The gateway is the only thing that can know that. It reads the peer's overlay
  address off the tsnet connection and sets `X-Overlay-Peer`; S4 will sign it
  as `X-Overlay-Peer-Sig` over `peer ‖ unix-ts`. This plug reads those three
  headers and the socket's remote address, and hands them to
  `Sixnet.Overlay` — it decides nothing itself. Which addresses may be
  believed is `Sixnet.Overlay.Ingress.PeerVerifier`; which node an address
  names is `Sixnet.Overlay.Ingress`. Surfaces do not contain logic, and
  identity is the last place to start.

  On success four assigns, and every later plug and route reads the node from
  them rather than from anything in the request:

    * `:overlay_peer` — the address, as presented
    * `:overlay_node` — the live `Sixnet.Overlay.Node` it resolved to
    * `:overlay_grant` — the active `Sixnet.Overlay.NodeGrant` that placed it
    * `:overlay_org` — the organization that grant belongs to

  ## 401 is about the claim, 403 is about the address

  Two codes because they are two different things for the gateway's operator to
  read. A **401** means the peer identity itself was not established — no
  header, two headers, or a verifier that would not believe the one there was —
  and it is the gateway that is misconfigured. A **403** means a perfectly good
  claim that names nothing here: an address outside the scheme, or one whose
  grant or node is no longer live. That is a node's problem, and its answer is
  to enrol again rather than to retry.

  `:invalid_peer` and `:unknown_peer` stay distinct in the body while sharing a
  status, because "not an overlay address at all" and "an overlay address
  nobody holds" send an operator to different places.

  Those two are also the whole of the 403 list, named rather than derived.
  Every other refusal is a 401, including one from a verifier this slice has
  never seen: S4's HMAC verifier refuses a stale timestamp and a signature that
  does not check out, and both of those are the claim failing, not the address.
  Reading the list the other way round — 403 unless the reason is one 401 this
  file knows — would answer a future verifier's refusals with the status that
  says "your grant is wrong", and send whoever is holding the gateway looking
  in the wrong place.

  A closed organization's node is a 401 `organization_closed`, never a 403.
  The address and the grant are good, and a reopen admits the same node with
  the same credential, so the answer must be one the Connector retries: it
  exits on any 403, and treats a 401 whose code it does not know as
  retryable, with backoff.

  A device whose claim has lapsed is a 401 `claim_expired` for the same
  reason: nothing was ended, and the same device is admitted again once the
  claim is renewed. A Connector that does not know the word retries it.

  Every refusal is JSON with one key, because the caller is a program: a node
  cannot be shown a page, and the body is the only place to say what to do
  next.

  `init/1` takes `:verifier`, which overrides the configured
  `Sixnet.Overlay.Ingress.PeerVerifier`. The listener's pipeline names none
  and gets the configured one; it exists so a pipeline can be built with an
  explicit verifier rather than by writing application env every other test
  shares.
  """

  @behaviour Plug

  import Plug.Conn

  alias Sixnet.Overlay

  @impl Plug
  def init(opts), do: Keyword.take(opts, [:verifier])

  @impl Plug
  def call(conn, opts) do
    case get_req_header(conn, "x-overlay-peer") do
      [address] -> admit(conn, address, opts)
      [] -> refuse(conn, 401, :no_overlay_peer)
      _several -> refuse(conn, 401, :ambiguous_peer)
    end
  end

  defp admit(conn, address, opts) do
    claim = %{
      address: address,
      signature: single(conn, "x-overlay-peer-sig"),
      timestamp: single(conn, "x-overlay-peer-ts"),
      remote_ip: conn.remote_ip
    }

    case Overlay.admit_peer(claim, opts) do
      {:ok, peer} ->
        conn
        |> assign(:overlay_peer, peer.address)
        |> assign(:overlay_node, peer.node)
        |> assign(:overlay_grant, peer.grant)
        |> assign(:overlay_org, peer.organization)

      {:error, reason} when reason in [:invalid_peer, :unknown_peer] ->
        refuse(conn, 403, reason)

      {:error, :organization_closed} ->
        refuse(conn, 401, :organization_closed)

      {:error, reason} ->
        refuse(conn, 401, reason)
    end
  end

  # A header sent twice is not a header. The verifier compares what it is
  # given, so handing it the first of two would let a caller send one value for
  # the signature to cover and another for a proxy to read.
  defp single(conn, header) do
    case get_req_header(conn, header) do
      [value] -> value
      _none_or_several -> nil
    end
  end

  defp refuse(conn, status, reason) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(%{error: reason}))
    |> halt()
  end
end
