defmodule SixnetAccounts.Orgs.Org do
  @moduledoc """
  An organisation. Its id is its network's id in the control API.

  `network_requested_at` is when that network was asked for, and is empty
  while there is none to ask about. `prefix` is the network's `/64`, known
  once the control API has made it.
  """

  use SixnetAccounts.Schema

  schema "orgs" do
    field :name, :string
    field :slug, :string
    field :personal, :boolean, default: false
    field :network_requested_at, :utc_datetime_usec
    field :prefix, :string
    field :closed_at, :utc_datetime_usec

    timestamps()
  end
end
