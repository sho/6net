defmodule SixnetAccounts.Accounts.EmailToken do
  @moduledoc "One sign-in link. An address has at most one that still works."

  use SixnetAccounts.Schema

  schema "email_tokens" do
    field :email, :string
    field :token_hash, :binary, redact: true
    field :return_to, :string
    field :ip, :string
    field :expires_at, :utc_datetime_usec
    field :used_at, :utc_datetime_usec
    field :cancelled_at, :utc_datetime_usec

    timestamps(updated_at: false)
  end
end
