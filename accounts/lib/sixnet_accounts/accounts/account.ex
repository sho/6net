defmodule SixnetAccounts.Accounts.Account do
  @moduledoc """
  One person's account. Its id is also their person id in the control API.

  `label` is the only personal fact the control API is given. It starts as the
  part of the email before the `@`, and appears in the names of the person's
  devices, which fellow members can see.

  `active`, then `closing` and `closed`, and never back
  (`SixnetAccounts.Accounts.Closing`). `close_reason` says whether it was
  deleted, and is erased once closed, or disabled, and keeps its address.
  """

  use SixnetAccounts.Schema

  schema "accounts" do
    field :email, :string
    field :label, :string
    field :state, Ecto.Enum, values: [:active, :closing, :closed], default: :active
    field :close_reason, Ecto.Enum, values: [:deleted, :disabled]
    field :webauthn_handle, :binary
    field :closed_at, :utc_datetime_usec

    timestamps()
  end
end
