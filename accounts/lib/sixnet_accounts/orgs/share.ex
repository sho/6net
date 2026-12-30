defmodule SixnetAccounts.Orgs.Share do
  @moduledoc """
  A port of a device that its owner opened to their other devices in one
  organisation.

  `6net share` makes one and `6net unshare` marks it removed
  (`SixnetAccounts.Cli.Shares`). So do leaving the organisation, being removed
  from it, removing the device and closing the account, and the control API
  refusing it. What is in force is read from the control API, not from here:
  these rows say what was asked for, and `updated_at`, of a live one, when that
  last was. An operator's reconciliation closes the withdrawn ones, and what it
  does with a live one is in `SixnetAccounts.Control.Reconcile`.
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
