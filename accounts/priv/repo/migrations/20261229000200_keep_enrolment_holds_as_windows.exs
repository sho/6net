defmodule SixnetAccounts.Repo.Migrations.KeepEnrolmentHoldsAsWindows do
  use Ecto.Migration

  # An account had one enrolment hold, on its own row, and a later hold took
  # the place of an earlier one or was joined to it. Either lost something: a
  # device that registered in the earlier hold and was seen afterwards was
  # taken for one that joined freely, or the time between the two, when the
  # account could enrol, was held as well.
  #
  # Each hold is a row of its own here, and none is changed once written.
  #
  # The hold each account has now is copied, with when its devices were set
  # against it. The columns it was in stay, for the release that is running
  # while this one is put out: it still reads and writes them. A hold it
  # writes after this has run is taken up by the events reader
  # (`SixnetAccounts.Control.Events`). The columns are to be dropped by a
  # later release.
  #
  # A new table and one read of `accounts`. Making the table's reference to
  # `accounts` takes a SHARE ROW EXCLUSIVE lock on `accounts` until the
  # migration's transaction ends: reads go on, and writes to an account wait
  # for it, which is the time the copy takes. Undoing it takes an ACCESS
  # EXCLUSIVE lock on `accounts` for the drop.
  def up do
    create table(:enrolment_holds, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :account_id, references(:accounts, type: :uuid), null: false
      add :held_from, :utc_datetime_usec, null: false
      add :held_until, :utc_datetime_usec, null: false
      add :assessed_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create index(:enrolment_holds, [:account_id])

    execute(copy())
  end

  @doc false
  def copy do
    """
    INSERT INTO enrolment_holds (id, account_id, held_from, held_until, assessed_at, inserted_at)
    SELECT gen_random_uuid(), id, enrolment_hold_from, enrolment_hold_until,
           enrolment_hold_assessed_at, (now() AT TIME ZONE 'UTC')
    FROM accounts
    WHERE enrolment_hold_from IS NOT NULL AND enrolment_hold_until IS NOT NULL
    """
  end

  def down do
    drop table(:enrolment_holds)
  end
end
