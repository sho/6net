defmodule SixnetAccounts.Orgs.DeviceAddress do
  @moduledoc """
  A device's address in one organisation, as the control API last listed it.
  The events consumer replaces an organisation's rows each time it reads them.
  """

  use Ecto.Schema

  @primary_key false
  @timestamps_opts [type: :utc_datetime_usec]

  @type t :: %__MODULE__{}

  schema "device_addresses" do
    field :node_id, Ecto.UUID
    field :org_id, Ecto.UUID
    field :address, :string

    timestamps()
  end
end
