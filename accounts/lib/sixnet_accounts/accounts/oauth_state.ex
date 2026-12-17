defmodule SixnetAccounts.Accounts.OAuthState do
  @moduledoc """
  A single-use OAuth state bound to one browser, one purpose and one PKCE
  verifier. Deleted as it is read.
  """

  use SixnetAccounts.Schema

  alias SixnetAccounts.Accounts.Account
  alias SixnetAccounts.Accounts.Session

  schema "oauth_states" do
    field :state_hash, :binary, redact: true
    field :purpose, :string
    field :browser_hash, :binary, redact: true
    belongs_to :account, Account
    belongs_to :session, Session
    field :return_to, :string, default: "home"
    field :pkce_verifier, :string, redact: true
    field :expires_at, :utc_datetime_usec

    timestamps(updated_at: false)
  end
end
