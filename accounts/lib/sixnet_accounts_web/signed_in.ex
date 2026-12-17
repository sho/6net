defmodule SixnetAccountsWeb.SignedIn do
  @moduledoc """
  Who is signed in, from the `__Host-6net_session` cookie.

  As a plug it puts the live session, or `nil`, in `conn.assigns.session`.
  With `:required` it sends anybody else to sign in first.
  """

  @behaviour Plug

  use SixnetAccountsWeb, :verified_routes

  import Phoenix.Controller, only: [redirect: 2]
  import Plug.Conn

  alias SixnetAccounts.Accounts

  @cookie "__Host-6net_session"
  @options [secure: true, http_only: true, same_site: "Lax", path: "/"]

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, :required) do
    if conn.assigns.session do
      conn
    else
      conn |> redirect(to: ~p"/login?#{[return_to: wanted(conn)]}") |> halt()
    end
  end

  def call(conn, :required_json) do
    if conn.assigns.session do
      conn
    else
      conn
      |> put_status(401)
      |> Phoenix.Controller.json(%{error: "unauthorized", message: "Sign in first."})
      |> halt()
    end
  end

  def call(conn, _opts) do
    conn = fetch_cookies(conn)
    assign(conn, :session, Accounts.session(conn.cookies[@cookie]))
  end

  defp wanted(%{request_path: "/account"}), do: "account"
  defp wanted(_conn), do: "home"

  @doc """
  Begins a session in this browser. One it had already is ended, and its form
  token is replaced, so that nothing from before signing in is worth anything
  after it.
  """
  @spec begin(Plug.Conn.t(), String.t()) :: Plug.Conn.t()
  def begin(conn, session_token) do
    if conn.assigns.session, do: Accounts.sign_out(conn.assigns.session)

    conn
    |> forget_browser()
    |> put_resp_cookie(@cookie, session_token, [max_age: Accounts.session_seconds()] ++ @options)
  end

  @doc "Takes the session out of this browser. Ending it is the caller's part."
  @spec forget(Plug.Conn.t()) :: Plug.Conn.t()
  def forget(conn), do: conn |> forget_browser() |> delete_resp_cookie(@cookie, @options)

  defp forget_browser(conn) do
    Plug.CSRFProtection.delete_csrf_token()
    conn |> clear_session() |> configure_session(renew: true)
  end
end
