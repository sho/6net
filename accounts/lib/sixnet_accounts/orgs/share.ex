defmodule SixnetAccounts.Orgs.Share do
  @moduledoc """
  A port of a device that its owner opened to their other devices in one
  organisation.

  Nothing in the web or a CLI makes these yet. The commands that open and
  close one are here, and an operator's reconciliation reads the ones marked
  removed, so that one which was withdrawn is never left open.
  """

  use SixnetAccounts.Schema

  schema "shares" do
    field :org_id, :binary_id
    field :account_id, :binary_id
    field :node_id, :binary_id
    field :port, :integer
    field :kind, :string
    field :service_id, :binary_id
    field :removed_at, :utc_datetime_usec

    timestamps()
  end
end
