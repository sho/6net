defmodule SixnetAccounts.Repo.Migrations.AddDeviceSignInExpiry do
  @moduledoc """
  A device's sign-in lapses (`SixnetAccounts.Cli.DeviceExpiry`).

  `sign_in_expires_at` is when, and null for a device whose sign-in never
  lapses. `sign_in_expiry_send` says the control API has not been told of it
  yet: `set` for a device that had none there, `extend` for a renewal.

  Every device there is now is given the full period from this migration, and
  marked to be sent. It runs once, so a device is given it once. The period is
  `DEVICE_SIGN_IN_DAYS`, as the release reads it.
  """

  use Ecto.Migration

  def up do
    alter table(:devices) do
      add :sign_in_expires_at, :utc_datetime_usec
      add :sign_in_expiry_send, :text
    end

    create constraint(:devices, :sign_in_expiry_send_is_known,
             check: "sign_in_expiry_send IS NULL OR sign_in_expiry_send IN ('set', 'extend')"
           )

    # What the worker reads each minute.
    create index(:devices, [:updated_at],
             where: "sign_in_expiry_send IS NOT NULL AND removed_at IS NULL",
             name: :devices_sign_in_expiry_unsent_index
           )

    execute(backfill(days()))
  end

  def down do
    drop index(:devices, [:updated_at], name: :devices_sign_in_expiry_unsent_index)
    drop constraint(:devices, :sign_in_expiry_send_is_known)

    alter table(:devices) do
      remove :sign_in_expires_at
      remove :sign_in_expiry_send
    end
  end

  @doc "Gives every device that is not removed `days` from now, to be sent."
  def backfill(days) when is_integer(days) and days > 0 do
    """
    UPDATE devices
    SET sign_in_expires_at = (clock_timestamp() AT TIME ZONE 'UTC') + make_interval(days => #{days}),
        sign_in_expiry_send = 'set'
    WHERE removed_at IS NULL AND sign_in_expires_at IS NULL
    """
  end

  defp days do
    Application.get_env(:sixnet_accounts, SixnetAccounts.Cli.DeviceExpiry, [])[:days] || 180
  end
end
