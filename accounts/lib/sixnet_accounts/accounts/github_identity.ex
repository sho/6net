defmodule SixnetAccounts.Accounts.GitHubIdentity do
  @moduledoc """
  One GitHub user connected to one 6net account.

  GitHub's numeric user id is the identity; a login name never is. Both
  `github_user_id` and `account_id` are unique, so one GitHub user belongs to
  at most one account and an account connects at most one GitHub user.
  """

  use SixnetAccounts.Schema

  alias SixnetAccounts.Accounts.Account

  schema "github_identities" do
    belongs_to :account, Account
    field :github_user_id, :integer

    timestamps(updated_at: false)
  end
end
