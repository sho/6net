defmodule SixnetAccountsWeb.OAuthController do
  @moduledoc """
  The two calls of OAuth device authorisation (RFC 8628) that the CLI makes:
  starting a login, and polling for its token. Both take a form or JSON, and
  answer JSON. The device code and the token are in no log: their parameters
  are filtered, and nothing here logs a body.
  """

  use SixnetAccountsWeb, :controller

  alias SixnetAccounts.Cli.DeviceAuth
  alias SixnetAccountsWeb.ClientAddress

  def device_authorization(conn, params) do
    case DeviceAuth.start(params, ClientAddress.caller(conn)) do
      {:ok, started} ->
        json(conn, started)

      {:error, :invalid_client} ->
        error(conn, 401, "invalid_client")

      {:error, :invalid_request} ->
        error(conn, 400, "invalid_request")

      {:error, :too_many_waiting} ->
        conn |> put_resp_header("retry-after", "60") |> error(503, "temporarily_unavailable")

      {:error, {:rate_limited, seconds}} ->
        conn |> put_resp_header("retry-after", to_string(seconds)) |> error(429, "rate_limited")
    end
  end

  def token(conn, params) do
    case DeviceAuth.poll(params) do
      {:ok, token} -> json(conn, token)
      {:error, :invalid_client} -> error(conn, 401, "invalid_client")
      {:error, reason} -> error(conn, 400, Atom.to_string(reason))
    end
  end

  defp error(conn, status, name), do: conn |> put_status(status) |> json(%{error: name})
end
