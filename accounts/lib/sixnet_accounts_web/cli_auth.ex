defmodule SixnetAccountsWeb.CliAuth do
  @moduledoc """
  Who a CLI call is from: the live CLI token in `Authorization: Bearer 6nc_…`
  and its account, which must be `active`. Anything else is 401.

  Puts the token in `conn.assigns.cli_token` and the account in
  `conn.assigns.account`.
  """

  @behaviour Plug

  import Plug.Conn

  alias SixnetAccounts.Cli.Tokens

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    case conn |> get_req_header("authorization") |> List.first() |> Tokens.authenticate() do
      {:ok, token, account} ->
        conn |> assign(:cli_token, token) |> assign(:account, account)

      :error ->
        conn
        |> put_resp_header("www-authenticate", ~s(Bearer realm="6net"))
        |> put_status(401)
        |> Phoenix.Controller.json(%{error: "unauthorized"})
        |> halt()
    end
  end
end
