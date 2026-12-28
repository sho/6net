defmodule SixnetAccounts.Orgs.Device do
  @moduledoc """
  A device of a person's, under the node id the control API gave it.

  The events consumer writes one when it first sees a device
  (`SixnetAccounts.Control.Events`). It is marked removed when our own
  removal of it was delivered, or when it is in none of its owner's
  organisations any more. An operator's reconciliation reads the ones marked
  removed.

  A row is one claim on the node: the account's, made by one enrolment
  (`enrollment_id`) at one time (`registered_at`), both as the control API
  says them. The same node given to the account again is another claim, and
  so is the node given to another account. A removal names the claim it
  means, and ends no other. Both are nil on a row written before they were
  kept, until its organisation is next read.

  `removal_refused_at` is when a removal of this claim was refused, because
  the control API did not say which enrolment made it. The device is still
  there. It is cleared when a removal of the claim is written or takes
  effect, when the row is marked removed, when the control API names the
  claim's enrolment, and when the last hold the claim was made in is deleted
  (`SixnetAccounts.Control.Events`). A new claim on the node starts without
  it.

  `sign_in_expires_at` is when its sign-in lapses, `sign_in_expiry_send` that
  the control API has yet to be told, and `sign_in_expiry_call` how many of
  its answers have not confirmed it (`SixnetAccounts.Cli.DeviceExpiry`).
  `sign_in_shorten_refused_at` is when the control API, holding a later
  expiry than this, was asked to bring it down and did not. It is cleared when
  the control API next confirms the expiry.
  """

  use SixnetAccounts.Schema

  @primary_key {:node_id, Ecto.UUID, autogenerate: false}

  schema "devices" do
    field :account_id, :binary_id
    field :name, :string
    field :enrollment_id, :binary_id
    field :registered_at, :utc_datetime_usec
    field :first_seen_at, :utc_datetime_usec
    field :removed_at, :utc_datetime_usec
    field :removal_refused_at, :utc_datetime_usec
    field :sign_in_expires_at, :utc_datetime_usec
    field :sign_in_expiry_send, Ecto.Enum, values: [:set, :extend]
    field :sign_in_expiry_call, :integer, default: 0
    field :sign_in_shorten_refused_at, :utc_datetime_usec

    timestamps()
  end
end
