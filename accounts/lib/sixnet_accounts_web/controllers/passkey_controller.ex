defmodule SixnetAccountsWeb.PasskeyController do
  @moduledoc """
  WebAuthn passkey registration, sign-in and removal endpoints.
  """

  use SixnetAccountsWeb, :controller

  alias SixnetAccounts.Accounts.Passkeys
  alias SixnetAccountsWeb.BrowserBinding
  alias SixnetAccountsWeb.ClientAddress
  alias SixnetAccountsWeb.LoginHTML
  alias SixnetAccountsWeb.ReturnTo
  alias SixnetAccountsWeb.SignedIn

  def sign_in_options(conn, params) do
    return_to = ReturnTo.name(params["return_to"])
    {conn, browser_hash} = BrowserBinding.ensure(conn)

    case Passkeys.start_authentication(browser_hash, return_to, ClientAddress.caller(conn)) do
      {:ok, options} ->
        json(conn, options)

      {:error, {:rate_limited, seconds}} ->
        json_rate_limited(conn, seconds)
    end
  end

  def sign_in(conn, params) do
    browser_hash = BrowserBinding.current(conn)

    case Passkeys.finish_authentication(browser_hash, params, ClientAddress.caller(conn)) do
      {:ok, %{session_token: token, return_to: return_to}} ->
        conn
        |> SignedIn.begin(token)
        |> json(%{redirect_to: ReturnTo.path(return_to)})

      {:error, :account_closed} ->
        json_error(conn, 403, "account_closed", "This account is closed.")

      {:error, :passkey_suspended} ->
        json_error(
          conn,
          403,
          "passkey_suspended",
          "This passkey has been suspended. Sign in another way."
        )

      {:error, :sign_count_mismatch} ->
        json_error(
          conn,
          403,
          "sign_count_mismatch",
          "This passkey sign-in was refused because its counter did not rise. Try again or sign in another way."
        )

      {:error, :invalid_passkey} ->
        json_error(
          conn,
          422,
          "invalid_passkey",
          "That passkey did not work. Try again or sign in another way."
        )

      {:error, {:rate_limited, seconds}} ->
        json_rate_limited(conn, seconds)
    end
  end

  def register_options(conn, _params) do
    {conn, browser_hash} = BrowserBinding.ensure(conn)

    case Passkeys.start_registration(conn.assigns.session, browser_hash) do
      {:ok, options} ->
        json(conn, options)

      {:error, :reauth_required} ->
        json_error(
          conn,
          403,
          "reauth_required",
          "Adding a passkey needs a sign-in within the last 10 minutes. Sign in again first."
        )

      {:error, :passkey_limit} ->
        json_error(
          conn,
          422,
          "passkey_limit",
          "You already have the maximum of #{Passkeys.max_passkeys()} passkeys."
        )

      {:error, :account_closed} ->
        json_error(conn, 403, "account_closed", "This account is closed.")
    end
  end

  def register(conn, params) do
    browser_hash = BrowserBinding.current(conn)

    case Passkeys.finish_registration(
           conn.assigns.session,
           browser_hash,
           params,
           ClientAddress.caller(conn)
         ) do
      {:ok, passkey} ->
        conn
        |> put_status(201)
        |> json(%{id: passkey.id, name: passkey.name})

      {:error, :reauth_required} ->
        json_error(
          conn,
          403,
          "reauth_required",
          "Adding a passkey needs a sign-in within the last 10 minutes. Sign in again first."
        )

      {:error, :invalid_name} ->
        json_error(
          conn,
          422,
          "invalid_name",
          "Enter a label of 1 to 64 characters for this passkey."
        )

      {:error, :passkey_limit} ->
        json_error(
          conn,
          422,
          "passkey_limit",
          "You already have the maximum of #{Passkeys.max_passkeys()} passkeys."
        )

      {:error, :credential_already_registered} ->
        json_error(
          conn,
          409,
          "credential_already_registered",
          "That passkey is already registered."
        )

      {:error, reason} when reason in [:invalid_challenge, :invalid_registration] ->
        json_error(
          conn,
          422,
          "invalid_registration",
          "Could not register that passkey. Try again."
        )

      {:error, reason} when reason in [:account_closed, :session_mismatch] ->
        json_error(
          conn,
          403,
          "session_invalid",
          "Your session is no longer valid. Sign in again."
        )

      {:error, {:rate_limited, seconds}} ->
        json_rate_limited(conn, seconds)
    end
  end

  def delete(conn, %{"id" => id}) do
    case Passkeys.remove(conn.assigns.session, id) do
      :ok ->
        conn
        |> put_flash(:info, "Passkey removed.")
        |> redirect(to: ~p"/account")

      {:error, :reauth_required} ->
        conn
        |> put_status(403)
        |> put_view(html: LoginHTML)
        |> render(:problem,
          title: "Sign in again first.",
          detail:
            "For your security, removing a passkey needs a sign-in within the last 10 minutes.",
          back_path: ~p"/login?return_to=account&reauth=1",
          back_label: "Sign in again"
        )

      {:error, :not_found} ->
        conn
        |> put_status(404)
        |> put_view(html: LoginHTML)
        |> render(:problem,
          title: "Passkey not found.",
          detail: "That passkey is no longer on your account.",
          back_path: ~p"/account",
          back_label: "Back to your account"
        )

      {:error, reason} when reason in [:account_closed, :session_mismatch] ->
        conn |> SignedIn.forget() |> redirect(to: ~p"/login")
    end
  end

  defp json_error(conn, status, code, message) do
    conn |> put_status(status) |> json(%{error: code, message: message})
  end

  defp json_rate_limited(conn, seconds) do
    conn
    |> put_resp_header("retry-after", to_string(seconds))
    |> json_error(429, "rate_limited", "Too many tries. Try again later.")
  end
end
