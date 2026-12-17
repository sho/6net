defmodule SixnetAccountsWeb.LoginController do
  @moduledoc """
  Signing in with a link sent by email, and signing out.

  Opening the link only shows a page. Its token is in the URL's fragment,
  which the browser keeps to itself, and the page sends it in a form when the
  person presses the button. So a mail scanner that opens every link uses none
  of them up, and the token is in no log.
  """

  use SixnetAccountsWeb, :controller

  alias SixnetAccounts.Accounts
  alias SixnetAccounts.Accounts.GitHub
  alias SixnetAccountsWeb.ClientAddress
  alias SixnetAccountsWeb.ReturnTo
  alias SixnetAccountsWeb.SignedIn

  def new(conn, params) do
    return_to = ReturnTo.name(params["return_to"])
    reauth = params["reauth"] == "1"

    if conn.assigns.session && not reauth do
      redirect(conn, to: ReturnTo.path(return_to))
    else
      render(conn, :new,
        title: "Sign in",
        return_to: return_to,
        problem: nil,
        github_enabled: GitHub.enabled?(),
        reauth: reauth
      )
    end
  end

  def create(conn, params) do
    return_to = ReturnTo.name(params["return_to"])

    case Accounts.request_link(params["email"], return_to, ClientAddress.caller(conn)) do
      :ok ->
        render(conn, :sent, title: "Check your mail", minutes: Accounts.link_minutes())

      {:error, :invalid_email} ->
        conn
        |> put_status(422)
        |> render(:new,
          title: "Sign in",
          return_to: return_to,
          problem: "That is not an email address.",
          github_enabled: GitHub.enabled?(),
          reauth: false
        )

      {:error, {:rate_limited, seconds}} ->
        too_many(conn, seconds)
    end
  end

  def link(conn, _params), do: render(conn, :link, title: "Sign in")

  def use_link(conn, params) do
    case Accounts.sign_in_with_link(params["token"], ClientAddress.caller(conn)) do
      {:ok, %{session_token: token, return_to: return_to}} ->
        conn |> SignedIn.begin(token) |> redirect(to: ReturnTo.path(return_to))

      {:error, :invalid_link} ->
        problem(conn, 422, "This link does not work any more.", """
        A link works once, for #{Accounts.link_minutes()} minutes, and only until you ask for \
        another.
        """)

      {:error, :account_closed} ->
        problem(conn, 403, "This account is closed.", "Nobody can sign in to it.")

      {:error, {:rate_limited, seconds}} ->
        too_many(conn, seconds)
    end
  end

  def sign_out(conn, _params) do
    if conn.assigns.session, do: Accounts.sign_out(conn.assigns.session)
    conn |> SignedIn.forget() |> redirect(to: ~p"/login")
  end

  def sign_out_everywhere(conn, _params) do
    Accounts.sign_out_everywhere(conn.assigns.session.account)
    conn |> SignedIn.forget() |> redirect(to: ~p"/login")
  end

  defp too_many(conn, seconds) do
    conn
    |> put_resp_header("retry-after", to_string(seconds))
    |> problem(429, "Too many tries.", "Try again in #{minutes(seconds)}.")
  end

  defp minutes(seconds) when seconds <= 60, do: "a minute"
  defp minutes(seconds), do: "#{ceil(seconds / 60)} minutes"

  defp problem(conn, status, title, detail) do
    conn
    |> put_status(status)
    |> render(:problem, title: title, detail: detail, back_path: nil, back_label: nil)
  end
end
