defmodule SixnetAccounts.Cli.CliToken do
  @moduledoc """
  The token a CLI login gives: `6nc_` and 32 random bytes, given once and
  kept only as a hash.

  It belongs to one device. `node_id` is set once and never changes. A token
  ends when it is revoked, when it was never used within ten minutes of its
  issue, when it has no device an hour after its issue, and after 90 days
  unused unless it is bound to a device its account has, which it then lasts
  as long as the sign-in of (`SixnetAccounts.Cli.Tokens.live/0`).
  """

  use SixnetAccounts.Schema

  schema "cli_tokens" do
    field :account_id, :binary_id
    field :token_hash, :binary, redact: true
    field :authorization_id, :binary_id
    field :device_label, :string
    field :node_id, Ecto.UUID
    field :last_used_at, :utc_datetime_usec
    field :revoked_at, :utc_datetime_usec

    timestamps(updated_at: false)
  end
end
