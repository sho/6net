defmodule SixnetAccounts.Repo.Migrations.NameDeviceClaims do
  use Ecto.Migration

  # A device row is one claim on a node: the account's, made by one enrolment
  # at one time, both as the control API says them. They are null on a row
  # written before this, until its organisation is next read.
  #
  # `enrolment_hold_assessed_at` is when the devices an account already had
  # were last set against its hold.
  #
  # `enrolment_hold_historical_from` and `_until` are a hold that was over
  # before any of this ran, kept so that a person can look at what joined in
  # it. Nothing is removed because of one. The next migration fills them.
  #
  # Columns only, each nullable and with no default, so the tables are locked
  # for no longer than it takes to change the catalogue.
  def change do
    alter table(:devices) do
      add :enrollment_id, :binary_id
      add :registered_at, :utc_datetime_usec
    end

    alter table(:accounts) do
      add :enrolment_hold_assessed_at, :utc_datetime_usec
      add :enrolment_hold_historical_from, :utc_datetime_usec
      add :enrolment_hold_historical_until, :utc_datetime_usec
    end
  end
end
