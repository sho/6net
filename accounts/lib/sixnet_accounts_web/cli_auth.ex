defmodule SixnetAccountsWeb.CliAuth do
  @moduledoc """
  Who a CLI call is from: the live CLI token in `Authorization: Bearer 6nc_…`
  and its account, which must be `active`. Anything else is 401
  `unauthorized`.

  A token whose device's sign-in has lapsed is 401 `device_expired`
  (`SixnetAccounts.Cli.DeviceExpiry`): the CLI tells its person to sign in
  again with `6net login`, which needs no token. Two calls are let through,
  because a person must always be able to take their credentials off their
  own machine: `DELETE /cli/v1/device`, which removes the token's own device,
  and `DELETE /cli/v1/token`, which ends the token. Neither reads the account
  or changes anything else in it, so `6net logout` works on a lapsed device.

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

      {:lapsed, token, account} ->
        if own_credentials?(conn),
          do: conn |> assign(:cli_token, token) |> assign(:account, account),
          else: refuse(conn, "device_expired")

      :error ->
        refuse(conn, "unauthorized")
    end
  end

  defp own_credentials?(%Plug.Conn{method: "DELETE", path_info: ["cli", "v1", last]}),
    do: last in ["device", "token"]

  defp own_credentials?(_conn), do: false

  defp refuse(conn, error) do
    conn
    |> put_resp_header("www-authenticate", ~s(Bearer realm="6net"))
    |> put_status(401)
    |> Phoenix.Controller.json(%{error: error})
    |> halt()
  end
end
