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
  @invite :invite
  @user_code :user_code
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
  defp wanted(%{request_path: "/account/delete"}), do: "delete"
  defp wanted(%{request_path: "/invites/" <> _rest}), do: "invites"
  defp wanted(%{request_path: "/device" <> _rest}), do: "device"
  defp wanted(_conn), do: "home"

  @doc """
  Begins a session in this browser. One it had already is ended, and its form
  token is replaced, so that nothing from before signing in is worth anything
  after it, except an invitation the person came with, which is what they
  signed in for, and the code of a CLI login they came to approve.
  """
  @spec begin(Plug.Conn.t(), String.t()) :: Plug.Conn.t()
  def begin(conn, session_token) do
    if conn.assigns.session, do: Accounts.sign_out(conn.assigns.session)
    invite = get_session(conn, @invite)
    user_code = get_session(conn, @user_code)

    conn
    |> forget_browser()
    |> then(&if(invite, do: put_session(&1, @invite, invite), else: &1))
    |> then(&if(user_code, do: put_session(&1, @user_code, user_code), else: &1))
    |> put_resp_cookie(@cookie, session_token, [max_age: Accounts.session_seconds()] ++ @options)
  end

  @doc """
  Keeps an invitation's token in this browser's session, which is encrypted,
  until it is accepted or declined, or an hour has passed.
  """
  @spec hold_invite(Plug.Conn.t(), String.t()) :: Plug.Conn.t()
  def hold_invite(conn, token),
    do: put_session(conn, @invite, %{"token" => token, "at" => System.system_time(:second)})

  @doc "The invitation this browser holds, if it is under an hour old."
  @spec held_invite(Plug.Conn.t()) :: String.t() | nil
  def held_invite(conn) do
    case get_session(conn, @invite) do
      %{"token" => token, "at" => at} when is_binary(token) and is_integer(at) ->
        if System.system_time(:second) - at < 3_600, do: token

      _none ->
        nil
    end
  end

  @spec drop_invite(Plug.Conn.t()) :: Plug.Conn.t()
  def drop_invite(conn), do: delete_session(conn, @invite)

  @doc """
  Keeps the user code of a CLI login in this browser's session while the
  person signs in, for ten minutes, as long as a login lasts. It only fills
  in a form: approving needs the code entered and confirmed.
  """
  @spec hold_user_code(Plug.Conn.t(), String.t()) :: Plug.Conn.t()
  def hold_user_code(conn, code) when byte_size(code) <= 20,
    do: put_session(conn, @user_code, %{"code" => code, "at" => System.system_time(:second)})

  def hold_user_code(conn, _too_long), do: conn

  @spec held_user_code(Plug.Conn.t()) :: String.t() | nil
  def held_user_code(conn) do
    case get_session(conn, @user_code) do
      %{"code" => code, "at" => at} when is_binary(code) and is_integer(at) ->
        if System.system_time(:second) - at < 600, do: code

      _none ->
        nil
    end
  end

  @spec drop_user_code(Plug.Conn.t()) :: Plug.Conn.t()
  def drop_user_code(conn), do: delete_session(conn, @user_code)

  @doc "Takes the session out of this browser. Ending it is the caller's part."
  @spec forget(Plug.Conn.t()) :: Plug.Conn.t()
  def forget(conn), do: conn |> forget_browser() |> delete_resp_cookie(@cookie, @options)

  defp forget_browser(conn) do
    Plug.CSRFProtection.delete_csrf_token()
    conn |> clear_session() |> configure_session(renew: true)
  end
end
