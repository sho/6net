defmodule SixnetAccountsWeb.GitHubController do
  @moduledoc """
  GitHub OAuth sign-in, connecting and disconnecting.
  """

  use SixnetAccountsWeb, :controller

  alias SixnetAccounts.Accounts.GitHub
  alias SixnetAccountsWeb.BrowserBinding
  alias SixnetAccountsWeb.ClientAddress
  alias SixnetAccountsWeb.LoginHTML
  alias SixnetAccountsWeb.ReturnTo
  alias SixnetAccountsWeb.SignedIn

  def start_sign_in(conn, params) do
    return_to = ReturnTo.name(params["return_to"])
    {conn, browser_hash} = BrowserBinding.ensure(conn)

    case GitHub.start_sign_in(browser_hash, return_to, callback_url()) do
      {:ok, url} ->
        redirect(conn, external: url)

      {:error, :disabled} ->
        not_found(conn)
    end
  end

  def start_connect(conn, _params) do
    {conn, browser_hash} = BrowserBinding.ensure(conn)

    case GitHub.start_connect(conn.assigns.session, browser_hash, callback_url()) do
      {:ok, url} ->
        redirect(conn, external: url)

      {:error, :disabled} ->
        not_found(conn)

      {:error, :reauth_required} ->
        reauth_problem(conn, "connecting GitHub")

      {:error, :account_closed} ->
        problem(conn, 403, "This account is closed.", "Nobody can change it.")

      {:error, :session_mismatch} ->
        conn |> SignedIn.forget() |> redirect(to: ~p"/login?return_to=account")
    end
  end

  def callback(conn, params) do
    browser_hash = BrowserBinding.current(conn)
    caller = ClientAddress.caller(conn)

    case GitHub.handle_callback(
           params,
           browser_hash,
           conn.assigns.session,
           callback_url(),
           caller
         ) do
      {:ok, {:signed_in, %{session_token: token, return_to: return_to}}} ->
        conn |> SignedIn.begin(token) |> redirect(to: ReturnTo.path(return_to))

      {:ok, {:connected, _account}} ->
        conn
        |> put_flash(:info, "GitHub is now connected to your account.")
        |> redirect(to: ~p"/account")

      {:error, :disabled} ->
        not_found(conn)

      {:error, :email_already_registered} ->
        problem(
          conn,
          409,
          "This address already has a 6net account.",
          "This address already has a 6net account. Sign in with an email link or a passkey, " <>
            "then connect GitHub from your account page."
        )

      {:error, :unverified_email} ->
        problem(
          conn,
          422,
          "GitHub has not verified your primary email.",
          "GitHub has not verified your primary email. Sign in with an email link instead."
        )

      {:error, :account_closed} ->
        problem(conn, 403, "This account is closed.", "Nobody can sign in to it.")

      {:error, :github_already_linked} ->
        account_problem(
          conn,
          409,
          "GitHub could not be connected.",
          "That GitHub account is already connected to another 6net account."
        )

      {:error, :account_already_linked} ->
        account_problem(
          conn,
          409,
          "GitHub could not be connected.",
          "This account already has a GitHub account connected."
        )

      {:error, :session_mismatch} ->
        account_problem(
          conn,
          403,
          "GitHub could not be connected.",
          "Your session changed before GitHub finished connecting. Reload your account page and try again."
        )

      {:error, :oauth_denied} ->
        problem(
          conn,
          400,
          "GitHub sign-in was cancelled.",
          "Nothing was changed. You can try again or sign in another way."
        )

      {:error, reason} when reason in [:invalid_state, :invalid_code] ->
        problem(
          conn,
          422,
          "This GitHub sign-in attempt did not work.",
          "It may have expired or been opened in another browser. Try again."
        )

      {:error, reason} when reason in [:oauth_exchange_failed, :github_api_failed] ->
        problem(
          conn,
          502,
          "GitHub did not answer as expected.",
          "Try again in a moment, or sign in another way."
        )

      {:error, {:rate_limited, seconds}} ->
        conn
        |> put_resp_header("retry-after", to_string(seconds))
        |> problem(429, "Too many tries.", "Try again in #{minutes(seconds)}.")
    end
  end

  def disconnect(conn, _params) do
    case GitHub.disconnect(conn.assigns.session) do
      {:ok, %{current_session_revoked: true}} ->
        conn |> SignedIn.forget() |> redirect(to: ~p"/login")

      {:ok, %{current_session_revoked: false}} ->
        conn
        |> put_flash(:info, "GitHub has been disconnected from your account.")
        |> redirect(to: ~p"/account")

      {:error, :reauth_required} ->
        reauth_problem(conn, "disconnecting GitHub")

      {:error, :not_connected} ->
        conn
        |> put_flash(:error, "No GitHub account is connected.")
        |> redirect(to: ~p"/account")

      {:error, :account_closed} ->
        conn |> SignedIn.forget() |> redirect(to: ~p"/login")

      {:error, :session_mismatch} ->
        conn |> SignedIn.forget() |> redirect(to: ~p"/login?return_to=account")
    end
  end

  defp callback_url do
    String.trim_trailing(SixnetAccountsWeb.Endpoint.url(), "/") <> ~p"/auth/github/callback"
  end

  defp not_found(conn) do
    conn
    |> put_status(404)
    |> put_view(html: SixnetAccountsWeb.ErrorHTML)
    |> put_root_layout(false)
    |> put_layout(false)
    |> render("404.html")
  end

  defp reauth_problem(conn, action) do
    conn
    |> put_status(403)
    |> put_view(html: LoginHTML)
    |> render(:problem,
      title: "Sign in again first.",
      detail: "For your security, #{action} needs a sign-in within the last 10 minutes.",
      back_path: ~p"/login?return_to=account&reauth=1",
      back_label: "Sign in again"
    )
  end

  defp account_problem(conn, status, title, detail) do
    conn
    |> put_status(status)
    |> put_view(html: LoginHTML)
    |> render(:problem,
      title: title,
      detail: detail,
      back_path: ~p"/account",
      back_label: "Back to your account"
    )
  end

  defp problem(conn, status, title, detail) do
    conn
    |> put_status(status)
    |> put_view(html: LoginHTML)
    |> render(:problem, title: title, detail: detail, back_path: nil, back_label: nil)
  end

  defp minutes(seconds) when seconds <= 60, do: "a minute"
  defp minutes(seconds), do: "#{ceil(seconds / 60)} minutes"
end
