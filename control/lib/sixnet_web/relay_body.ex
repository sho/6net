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

  defp keep(%Plug.Conn{path_info: ["overlay", "derp" | _route]} = conn, body) do
    Plug.Conn.put_private(conn, :relay_body, [conn.private[:relay_body] || [], body])
  end

  defp keep(conn, _body), do: conn
end
