defmodule SixnetAccounts.Orgs.Device do
  @moduledoc """
  A device of a person's, under the node id the control API gave it.

  The events consumer writes one when it first sees a device
  (`SixnetAccounts.Control.Events`). It is marked removed when our own
  removal of it was delivered, or when it is in none of its owner's
  organisations any more. An operator's reconciliation reads the ones marked
  removed.
  """

  use SixnetAccounts.Schema

  @primary_key {:node_id, Ecto.UUID, autogenerate: false}

  schema "devices" do
    field :account_id, :binary_id
    field :name, :string
    field :first_seen_at, :utc_datetime_usec
    field :removed_at, :utc_datetime_usec

    timestamps()
  end
end
