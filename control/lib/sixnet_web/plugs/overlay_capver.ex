defmodule SixnetWeb.Plugs.OverlayCapver do
  @moduledoc """
  The `node_capver` a caller speaks, on every node → Sixnet request
  (master §2.1).

  Every route on the overlay listener reaches this decision, the exchange
  included — it carries no bearer, because the nonce is its authentication,
  but it is still a Connector talking to a mothership that has a floor. A node
  that cannot say which version it speaks is one this deploy cannot render
  for.

  Only the exchange runs it **as a plug**, though. It is not in the router's
  pipeline: the two credentialled routes reach `admit/1` through
  `SixnetWeb.Plugs.OverlayNodeAuth`, after the credential, so a caller who
  cannot prove who it is is never told which versions this deploy will talk
  to.

  ## A refusal, not a default

  A missing header is refused rather than assumed. Defaulting it would mean
  answering an old Connector in a dialect it does not have, and the whole point
  of a capver register is that both ends know which one is in use.

  Below the floor is a **426 Upgrade Required** and the body carries the floor,
  because that is the one refusal the node can actually act on. A missing
  header and an unreadable one are told apart — 400 either way, but different
  words — because they send whoever is holding the Connector to different
  places: one is a binary that predates the header, the other is a proxy
  rewriting it.

  The decision itself is `Sixnet.Overlay.Capver`; this is the status code
  and nothing else. `SixnetWeb.Plugs.OverlayNodeAuth` folds `admit/1` into
  its own `with` rather than repeating the mapping, so there is one spelling
  of what each refusal is worth on the wire.

  Assigns `:node_capver`, which is what a route reads to decide whether an
  additive field may be sent.
  """

  @behaviour Plug

  import Plug.Conn

  alias Sixnet.Overlay.Capver

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    case admit(conn) do
      {:ok, capver} ->
        assign(conn, :node_capver, capver)

      {:error, {:capver_below_floor, %{floor: floor}}} ->
        refuse(conn, 426, %{error: :capver_below_floor, floor: floor})

      {:error, {:capver_malformed, _value}} ->
        refuse(conn, 400, %{error: :capver_malformed})

      {:error, :capver_required} ->
        refuse(conn, 400, %{error: :capver_required})
    end
  end

  @doc """
  The capver this request declared, or why it will not do.

  Exposed so `SixnetWeb.Plugs.OverlayNodeAuth` can fold this into its own
  `with` and keep the credential ahead of it.
  """
  @spec admit(Plug.Conn.t()) ::
          {:ok, pos_integer()}
          | {:error,
             :capver_required | {:capver_malformed, term()} | {:capver_below_floor, map()}}
  def admit(conn) do
    case get_req_header(conn, "x-node-capver") do
      [] -> {:error, :capver_required}
      [declared] -> admit_declared(declared)
      _several -> {:error, {:capver_malformed, :ambiguous}}
    end
  end

  defp admit_declared(declared) do
    with {:ok, capver} <- Capver.parse(declared),
         :ok <- Capver.admit(capver) do
      {:ok, capver}
    end
  end

  defp refuse(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
    |> halt()
  end
end
