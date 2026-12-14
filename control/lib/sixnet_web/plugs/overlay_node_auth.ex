defmodule SixnetWeb.Plugs.OverlayNodeAuth do
  @moduledoc """
  The second plug on an overlay listener route: the node credential, and the
  `node_capver` the caller speaks (master §2.1, §2.2).

  It runs **after** `SixnetWeb.Plugs.OverlayIngress` and reads
  `conn.assigns.overlay_node` — a pipeline that reaches here without one is a
  wiring mistake and raises rather than inventing an answer. That order is the
  whole security story: master §2.8 needs the credential and the attributed
  address to agree, and a credential presented for a DIFFERENT node than the
  address resolved to is refused however valid it is on its own. Off the
  overlay there is no attributed address at all, so a leaked credential buys
  nothing.

  The comparison itself is `Sixnet.Overlay.Ingress.admit_credential/2` —
  hashes, constant time, and nothing matching a node that has never been issued
  one.

  ## The capver comes after, and comes from one place

  Every node → Sixnet request carries `X-Node-Capver` (master §2.1), and
  what each refusal is worth on the wire is
  `SixnetWeb.Plugs.OverlayCapver` — which the exchange route runs as a plug
  on its own, having no credential to present. This plug folds
  `OverlayCapver.admit/1` into its own `with` rather than repeating the
  mapping, so the credential stays ahead of the capver and there is still only
  one spelling of either.

  The order is the point, and it is why `OverlayCapver` is **not** in the
  router's pipeline: run there it would answer an unauthenticated caller a 426
  naming this deploy's floor. Folded here, a request with a bad credential and
  a bad capver is a 401, and a caller who cannot prove who it is learns
  nothing about which versions this deploy will talk to.

  Assigns `:node_capver`, which is what a route reads to decide whether an
  additive field may be sent.
  """

  @behaviour Plug

  import Plug.Conn

  alias Sixnet.Overlay
  alias SixnetWeb.Plugs.OverlayCapver

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    with {:ok, credential} <- bearer(conn),
         :ok <- Overlay.admit_node_credential(conn.assigns.overlay_node, credential),
         {:ok, capver} <- OverlayCapver.admit(conn) do
      assign(conn, :node_capver, capver)
    else
      {:error, {:capver_below_floor, %{floor: floor}}} ->
        refuse(conn, 426, %{error: :capver_below_floor, floor: floor})

      {:error, {:capver_malformed, _value}} ->
        refuse(conn, 400, %{error: :capver_malformed})

      {:error, :capver_required} ->
        refuse(conn, 400, %{error: :capver_required})

      {:error, reason} ->
        refuse(conn, 401, %{error: reason})
    end
  end

  defp bearer(conn) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> credential] when credential != "" -> {:ok, credential}
      _missing_or_malformed -> {:error, :no_credential}
    end
  end

  defp refuse(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
    |> halt()
  end
end
