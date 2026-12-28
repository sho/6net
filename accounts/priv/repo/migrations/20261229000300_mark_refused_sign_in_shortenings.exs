defmodule SixnetAccounts.Repo.Migrations.MarkRefusedSignInShortenings do
  use Ecto.Migration

  # When the control API was asked to bring a device's claim down to the
  # sign-in expiry kept here and did not: it kept a later one, or could not be
  # asked. An operator has been told once
  # (`SixnetAccounts.Cli.DeviceExpiry`). It is cleared when the control API
  # next confirms the device's expiry.
  #
  # One nullable column with no default, so the table is locked for no longer
  # than it takes to change the catalogue.
  def change do
    alter table(:devices) do
      add :sign_in_shorten_refused_at, :utc_datetime_usec
    end
  end
end
