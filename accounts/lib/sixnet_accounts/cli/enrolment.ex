defmodule SixnetAccounts.Cli.Enrolment do
  @moduledoc """
  One try at enrolling a device, under the CLI's own idempotency key. It
  never holds the join material: only when the control API's key was minted
  and when it stops working.
  """

  use SixnetAccounts.Schema

  schema "enrolments" do
    field :account_id, :binary_id
    field :cli_token_id, :binary_id
    field :key, :string
    field :attempt, :integer
    field :label, :string
    field :started_at, :utc_datetime_usec
    field :minted_at, :utc_datetime_usec
    field :expires_at, :utc_datetime_usec
  end
end
