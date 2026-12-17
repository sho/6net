defmodule SixnetAccounts.Accounts.Session do
  @moduledoc "One browser signed in to one account."

  use SixnetAccounts.Schema

  alias SixnetAccounts.Accounts.Account

  schema "sessions" do
    belongs_to :account, Account
    field :token_hash, :binary, redact: true
    field :method, :string
    field :authenticated_at, :utc_datetime_usec
    field :last_used_at, :utc_datetime_usec
    field :expires_at, :utc_datetime_usec
    field :revoked_at, :utc_datetime_usec

    timestamps(updated_at: false)
  end
end
