defmodule SixnetAccounts.Cli.DeviceAuthorization do
  @moduledoc """
  One `6net login`: the OAuth device authorisation (RFC 8628) from the CLI's
  first call to its token.

  `pending`, then `approved` or `denied` by the person whose account entered
  the code, then `consumed` when the CLI picks its token up. Each step is one
  `UPDATE` that names the state it leaves and requires `expires_at > now()`.
  """

  use SixnetAccounts.Schema

  schema "device_authorizations" do
    field :device_code_hash, :binary, redact: true
    field :user_code, :string
    field :client_id, :string
    field :device_label, :string
    field :node_id, Ecto.UUID
    field :ip, :string

    field :state, Ecto.Enum,
      values: [:pending, :approved, :denied, :consumed],
      default: :pending

    field :account_id, :binary_id
    field :expires_at, :utc_datetime_usec
    field :interval, :integer, default: 5
    field :last_polled_at, :utc_datetime_usec
    field :decided_at, :utc_datetime_usec
    field :swept_at, :utc_datetime_usec

    timestamps(updated_at: false)
  end
end
