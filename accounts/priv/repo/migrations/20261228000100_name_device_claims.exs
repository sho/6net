defmodule SixnetAccounts.Repo.Migrations.NameDeviceClaims do
  use Ecto.Migration

  # A device row is one claim on a node: the account's, made by one enrolment
  # at one time, both as the control API says them. They are null on a row
  # written before this, until its organisation is next read.
  #
  # `enrolment_hold_assessed_at` is when the devices an account already had
  # were last set against its hold. A hold that was over before this ran is
  # marked as looked at: its window is long past, and removing today a device
  # that joined in it would surprise its owner more than it would protect them.
  def up do
    alter table(:devices) do
      add :enrollment_id, :binary_id
      add :registered_at, :utc_datetime_usec
    end

    alter table(:accounts) do
      add :enrolment_hold_assessed_at, :utc_datetime_usec
    end

    execute("""
    UPDATE accounts SET enrolment_hold_assessed_at = now()
    WHERE enrolment_hold_until IS NOT NULL AND enrolment_hold_until < now()
    """)
  end

  def down do
    alter table(:accounts) do
      remove :enrolment_hold_assessed_at
    end

    alter table(:devices) do
      remove :registered_at
      remove :enrollment_id
    end
  end
end
