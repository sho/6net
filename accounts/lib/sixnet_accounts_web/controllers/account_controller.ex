defmodule SixnetAccountsWeb.AccountController do
  @moduledoc "Where the person is signed in, and how to end it everywhere."

  use SixnetAccountsWeb, :controller

  alias SixnetAccounts.Accounts
  alias SixnetAccounts.Accounts.GitHub
  alias SixnetAccounts.Accounts.Passkeys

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
      max_passkeys: Passkeys.max_passkeys(),
      only_email: is_nil(github_identity) and not active_passkeys?,
      info: Phoenix.Flash.get(conn.assigns.flash, :info),
      error: Phoenix.Flash.get(conn.assigns.flash, :error)
    )
  end
end
