defmodule SixnetAccountsWeb.AccountController do
  @moduledoc """
  Where the person is signed in, how to end it everywhere, and deleting the
  account.

  Deleting needs a sign-in within the last ten minutes, so a browser left
  signed in cannot be used for it. It cannot be undone.
  """

  use SixnetAccountsWeb, :controller

  alias SixnetAccounts.Accounts
  alias SixnetAccounts.Accounts.Closing
  alias SixnetAccounts.Control
  alias SixnetAccountsWeb.SignedIn

  @fresh_seconds 600

  def show(conn, _params) do
    %{account: account} = session = conn.assigns.session

    render(conn, :show,
      title: "Your account",
      account: account,
      current: session.id,
      sessions: Accounts.sessions(account)
    )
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

  defp fresh?(session),
    do: DateTime.diff(DateTime.utc_now(), session.authenticated_at) <= @fresh_seconds
end
