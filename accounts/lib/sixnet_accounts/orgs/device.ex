defmodule SixnetAccounts.Orgs.Device do
  @moduledoc """
  A device of a person's, under the node id the control API gave it.

  Nothing writes these yet: the events consumer will, when it first sees a
  device. An operator's reconciliation reads the ones marked removed.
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
