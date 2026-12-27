defmodule SixnetWeb.RelayBody do
  @moduledoc """
  Reads a request's body for `Plug.Parsers`, and keeps the bytes of a call to
  `/overlay/derp/*` on `conn.private.relay_body`.

  A parsed body says what a key came to, not how often it was sent: of two
  `region_id`s the parser keeps one. `SixnetWeb.Overlay.DerpController`
  refuses a call that names its region twice, which it can only see in the
  bytes. No other route's body is kept.
  """

  @doc "`Plug.Conn.read_body/2`, keeping what it read of a relay's call."
  @spec read_body(Plug.Conn.t(), keyword()) ::
          {:ok, binary(), Plug.Conn.t()} | {:more, binary(), Plug.Conn.t()} | {:error, term()}
  def read_body(conn, opts) do
    case Plug.Conn.read_body(conn, opts) do
      {status, body, conn} -> {status, body, keep(conn, body)}
      {:error, _reason} = error -> error
    end
  end

  defp keep(conn, body) do
    if relay_route?(conn.path_info),
      do: Plug.Conn.put_private(conn, :relay_body, [conn.private[:relay_body] || [], body]),
      else: conn
  end

  # The path as the router will match it. This runs before the router, which
  # decodes each segment, so `/overlay/%64erp/authorize` is a relay's route
  # there and must be one here.
  defp relay_route?(path_info) do
    match?(["overlay", "derp" | _route], Enum.map(path_info, &URI.decode/1))
  rescue
    # A segment that does not decode matches no route.
    ArgumentError -> false
  end
end
