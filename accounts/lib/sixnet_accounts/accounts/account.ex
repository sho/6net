defmodule SixnetAccounts.Accounts.Account do
  @moduledoc """
  One person's account. Its id is also their person id in the control API.

  `label` is the only personal fact the control API is given. It starts as the
  part of the email before the `@`, and appears in the names of the person's
  devices, which fellow members can see.

  `active`, then `closing` and `closed`, and never back
  (`SixnetAccounts.Accounts.Closing`). `close_reason` says whether it was
  deleted, and is erased once closed, or disabled, and keeps its address.

  `enrolment_hold_from`, `enrolment_hold_until` and
  `enrolment_hold_assessed_at` are where an account's one enrolment hold
  used to be kept. Holds are rows of `SixnetAccounts.Accounts.EnrolmentHold`
  now. Nothing writes these, and the only thing that reads them is the events
  reader, taking up a hold that the release before this one wrote after its
  holds were copied (`SixnetAccounts.Control.Events`).

  `enrolment_hold_historical_from` and `enrolment_hold_historical_until` are a
  hold that was over before devices were set against holds at all. It is not
  a hold any more: nothing reads it but
  `SixnetAccounts.Control.HistoricalHolds`, which lists for an operator what
  joined in it, and nothing is removed because of it.
  """

  use SixnetAccounts.Schema

  schema "accounts" do
    field :email, :string
    field :label, :string
    field :state, Ecto.Enum, values: [:active, :closing, :closed], default: :active
    field :close_reason, Ecto.Enum, values: [:deleted, :disabled]
    field :webauthn_handle, :binary
    field :enrolment_hold_from, :utc_datetime_usec
    field :enrolment_hold_until, :utc_datetime_usec
    field :enrolment_hold_assessed_at, :utc_datetime_usec
    field :enrolment_hold_historical_from, :utc_datetime_usec
    field :enrolment_hold_historical_until, :utc_datetime_usec
    field :closed_at, :utc_datetime_usec

    timestamps()
  end
end
