defmodule SixnetAccountsWeb.AccountController do
  @moduledoc "Where the person is signed in, and how to end it everywhere."

  use SixnetAccountsWeb, :controller

  alias SixnetAccounts.Accounts

  def show(conn, _params) do
    %{account: account} = session = conn.assigns.session

    render(conn, :show,
      title: "Your account",
      account: account,
      current: session.id,
      sessions: Accounts.sessions(account)
    )
  end
end
