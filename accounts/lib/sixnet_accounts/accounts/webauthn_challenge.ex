defmodule SixnetAccounts.Accounts.WebauthnChallenge do
  @moduledoc """
  A single-use 32-byte WebAuthn challenge tied to one purpose and one browser,
  valid for 5 minutes and deleted atomically as it is verified.
  """

  use SixnetAccounts.Schema

  alias SixnetAccounts.Accounts.Account
  alias SixnetAccounts.Accounts.Session

  schema "webauthn_challenges" do
    field :challenge, :binary, redact: true
    field :purpose, :string
    field :browser_hash, :binary, redact: true
    belongs_to :account, Account
    belongs_to :session, Session
    field :return_to, :string, default: "home"
    field :expires_at, :utc_datetime_usec

    timestamps(updated_at: false)
  end
end
