defmodule SixnetAccountsWeb.BrowserBinding do
  @moduledoc """
  Binds OAuth states and WebAuthn challenges to one browser via a secret kept in
  the encrypted `__Host-6net_browser` session cookie.

  `SignedIn.begin/2` clears and renews the browser session after sign-in, so
  nothing bound before sign-in survives into the new session.
  """

  import Plug.Conn

  alias SixnetAccounts.SecretToken

  @session_key "browser_binding"

  @doc "Returns `{conn, browser_hash}`, minting a binding secret for this browser if absent."
  @spec ensure(Plug.Conn.t()) :: {Plug.Conn.t(), binary()}
  def ensure(conn) do
    case current(conn) do
      nil ->
        {token, hash} = SecretToken.new()
        {put_session(conn, @session_key, token), hash}

      hash ->
        {conn, hash}
    end
  end

  @doc "The browser's current binding hash, or `nil` when none has been set."
  @spec current(Plug.Conn.t()) :: binary() | nil
  def current(conn) do
    case SecretToken.hash_of(get_session(conn, @session_key)) do
      {:ok, hash} -> hash
      :error -> nil
    end
  end
end
