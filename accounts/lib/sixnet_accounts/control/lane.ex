defmodule SixnetAccounts.Control.Lane do
  @moduledoc """
  One line of commands, delivered strictly in order by one worker at a time.

  An organisation has a lane, under its own id. So does an account whose
  person is being removed, under the account's. The worker holds a lease: a
  random token with an expiry. A lane that is stopped is not worked on until an
  operator reconciles.
  """

  use Ecto.Schema

  @primary_key {:lane, Ecto.UUID, autogenerate: false}

  @type t :: %__MODULE__{}

  schema "control_lanes" do
    field :next_seq, :integer, default: 1
    field :lease_token, Ecto.UUID
    field :lease_expires_at, :utc_datetime_usec
    field :stopped_at, :utc_datetime_usec
    field :stopped_reason, :string
  end
end
