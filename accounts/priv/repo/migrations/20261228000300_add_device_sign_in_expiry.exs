defmodule SixnetAccounts.Repo.Migrations.AddDeviceSignInExpiry do
  @moduledoc """
  A device's sign-in lapses (`SixnetAccounts.Cli.DeviceExpiry`).

  `sign_in_expires_at` is when. `sign_in_expiry_send` says the control API has
  not confirmed it yet: `set` for a device that had none there, `extend` for a
  renewal. `sign_in_expiry_call` counts the answers that did not confirm it,
  and is part of the next call's idempotency key.

  Each column has a default, and that is the whole of it:

    * Every device there is now is given the full period from this migration,
      and `set`, so the control API is told of each. PostgreSQL keeps a
      default that does not vary within a statement as the column's value for
      the rows that exist, without writing them, so the table is not locked
      for an update of every row.
    * A row written by a release that does not know the columns, while the old
      and the new run side by side, is given the full period from when it is
      written, and `set`. No device can be without an expiry: the column takes
      no null.

  The period is `DEVICE_SIGN_IN_DAYS` as the release reads it when it
  migrates. This service writes both columns itself from then on, so a later
  change to the setting does not need the default changed.

  ## What it locks

  Adding a column locks the table against every reader and writer until this
  migration's transaction ends, so nothing here may take long. The check is
  therefore added `NOT VALID`, which reads no row: it holds for every row
  written from now on. Checking the rows there already were, and building the
  index the worker reads, are the next migration's
  (`FinishDeviceSignInExpiry`), which does both without that lock.
  """

  use Ecto.Migration

  def up do
    alter table(:devices) do
      add :sign_in_expires_at, :utc_datetime_usec,
        null: false,
        default: fragment("((now() AT TIME ZONE 'UTC') + make_interval(days => #{days()}))")

      add :sign_in_expiry_send, :text, default: "set"
      add :sign_in_expiry_call, :integer, null: false, default: 0
    end

    create constraint(:devices, :sign_in_expiry_send_is_known,
             check: "sign_in_expiry_send IS NULL OR sign_in_expiry_send IN ('set', 'extend')",
             validate: false
           )
  end

  def down do
    drop constraint(:devices, :sign_in_expiry_send_is_known)

    alter table(:devices) do
      remove :sign_in_expires_at
      remove :sign_in_expiry_send
      remove :sign_in_expiry_call
    end
  end

  defp days do
    days =
      Application.get_env(:sixnet_accounts, SixnetAccounts.Cli.DeviceExpiry, [])[:days] || 180

    true = is_integer(days) and days > 0
    days
  end
end
