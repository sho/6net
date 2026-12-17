defmodule SixnetAccounts.Orgs.Invite do
  @moduledoc """
  An invitation to an organisation, as a member. It works once and for seven
  days. With an `email` only the account with that address may accept it;
  without one, anybody signed in who holds the link may.

  The token is given out once, in a mail or on the owner's page, and only its
  hash is kept.
  """

  use SixnetAccounts.Schema

  schema "invites" do
    field :org_id, :binary_id
    field :invited_by, :binary_id
    field :email, :string
    field :token_hash, :binary, redact: true
    field :expires_at, :utc_datetime_usec
    field :accepted_by, :binary_id
    field :accepted_at, :utc_datetime_usec
    field :revoked_at, :utc_datetime_usec

    timestamps(updated_at: false)
  end
end
