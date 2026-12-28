defmodule SixnetAccounts.Accounts.EnrolmentHold do
  @moduledoc """
  One window in which an account's enrolling was held: a CLI token of its was
  ended while join material it had asked for could still work
  (`SixnetAccounts.Cli.Tokens`). The account cannot enrol until its windows
  are over, and a device that registered in any of them is removed
  (`SixnetAccounts.Control.Events`).

  A window is written once and its times never change. A later hold is
  another row, so the time between two holds, when the account could enrol,
  is in neither, and a device that registered in an earlier one is still
  held however late it is seen.

  `assessed_at` is when the devices the account already had were last set
  against the window, and nil while that has never been done. It is done
  again once the window is over and nothing more can register in it.

  A window is deleted by the events reader, a month after it ended and once
  that last setting-against is done.
  """

  use SixnetAccounts.Schema

  schema "enrolment_holds" do
    field :account_id, Ecto.UUID
    field :held_from, :utc_datetime_usec
    field :held_until, :utc_datetime_usec
    field :assessed_at, :utc_datetime_usec

    timestamps(updated_at: false)
  end
end
