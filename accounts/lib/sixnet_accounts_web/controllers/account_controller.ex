defmodule SixnetAccountsWeb.AccountController do
  @moduledoc """
  Where the person is signed in, from browsers and the CLI, how to end it
  everywhere, and deleting the account.

  Deleting needs a sign-in within the last ten minutes, so a browser left
  signed in cannot be used for it. It cannot be undone.
  """

  use SixnetAccountsWeb, :controller

  alias SixnetAccounts.Accounts
  alias SixnetAccounts.Accounts.Closing
  alias SixnetAccounts.Accounts.GitHub
  alias SixnetAccounts.Accounts.Passkeys
  alias SixnetAccounts.Cli.Tokens
  alias SixnetAccounts.Control
  alias SixnetAccountsWeb.SignedIn

  def show(conn, _params) do
    %{account: account} = session = conn.assigns.session
    github_identity = GitHub.identity(account)
    passkeys = Passkeys.list(account)
    active_passkeys? = Enum.any?(passkeys, &is_nil(&1.suspended_at))

    render(conn, :show,
      title: "Your account",
      account: account,
      current: session.id,
      sessions: Accounts.sessions(account),
      fresh_session: Accounts.fresh_session?(session),
      github_enabled: GitHub.enabled?(),
      github_identity: github_identity,
      passkeys: passkeys,
      cli_tokens: Tokens.list(account),
      max_passkeys: Passkeys.max_passkeys(),
      only_email: is_nil(github_identity) and not active_passkeys?,
      info: Phoenix.Flash.get(conn.assigns.flash, :info),
      error: Phoenix.Flash.get(conn.assigns.flash, :error)
    )
  end

  @doc """
  Ends one CLI token. The device it is bound to stays connected: it has its
  own credential from the control API, and is removed from the home page.
  """
  def revoke_cli_token(conn, %{"id" => id}) do
    account = conn.assigns.session.account

    case Tokens.revoke(account, id) do
      :ok ->
        conn
        |> put_flash(
          :info,
          "The CLI login was ended. Its device stays connected until you remove it."
        )
        |> redirect(to: ~p"/account")

      {:error, :not_found} ->
        conn |> put_flash(:error, "There is no such CLI login.") |> redirect(to: ~p"/account")
    end
  end

  def confirm_delete(conn, _params) do
    %{account: account} = session = conn.assigns.session

    if fresh?(session) do
      render(conn, :delete,
        title: "Delete your account",
        blockers: Closing.blockers(account),
        problem: nil
      )
    else
      render(conn, :sign_in_again, title: "Delete your account", account: account)
    end
  end

  def delete(conn, params) do
    %{account: account} = session = conn.assigns.session

    cond do
      not fresh?(session) ->
        redirect(conn, to: ~p"/account/delete")

      params["confirm"] != "delete" ->
        conn
        |> put_status(422)
        |> render(:delete,
          title: "Delete your account",
          blockers: Closing.blockers(account),
          problem: "Type delete to confirm."
        )

      true ->
        case Closing.close(account.id, :deleted) do
          {:ok, lanes} ->
            Control.deliver(lanes)

            conn
            |> SignedIn.forget()
            |> assign(:session, nil)
            |> render(:deleted,
              title: "Your account is being deleted",
              unfinished: Closing.unfinished(account.id)
            )

          {:error, {:sole_owner, orgs}} ->
            conn
            |> put_status(409)
            |> render(:delete, title: "Delete your account", blockers: orgs, problem: nil)

          {:error, :account_closed} ->
            conn |> SignedIn.forget() |> redirect(to: ~p"/login")
        end
    end
  end

  defp fresh?(session), do: Accounts.fresh_session?(session)
end
