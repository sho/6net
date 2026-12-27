defmodule SixnetAccounts.Repo.Migrations.GrandfatherEndedHolds do
  use Ecto.Migration

  # A hold that was over before devices were set against holds is moved aside:
  # it is no longer a hold, so nothing is removed because of it, now or when
  # its account's devices are next read. Its window is kept, for
  # `SixnetAccounts.Release.historical_hold_report/0`.
  #
  # A hold that is still running stays where it is with nothing in
  # `enrolment_hold_assessed_at`, and the devices its account has are set
  # against it at the next poll (`SixnetAccounts.Control.Events`).
  #
  # The columns hold UTC with no zone, and `now()` has the session's. So it is
  # put into UTC before the two are compared: in a session east of Greenwich a
  # bare `now()` reads hours later than the column means, and a hold with time
  # left would be taken for one that is over.
  #
  # Apart from the columns' migration, so that this holds no more than the
  # rows it changes.
  def up, do: execute(grandfather())

  def down do
    execute("""
    UPDATE accounts
    SET enrolment_hold_from = enrolment_hold_historical_from,
        enrolment_hold_until = enrolment_hold_historical_until,
        enrolment_hold_historical_from = NULL,
        enrolment_hold_historical_until = NULL
    WHERE enrolment_hold_historical_until IS NOT NULL
      AND enrolment_hold_until IS NULL
    """)
  end

  @doc false
  def grandfather do
    """
    UPDATE accounts
    SET enrolment_hold_historical_from = enrolment_hold_from,
        enrolment_hold_historical_until = enrolment_hold_until,
        enrolment_hold_from = NULL,
        enrolment_hold_until = NULL
    WHERE enrolment_hold_until IS NOT NULL
      AND enrolment_hold_until < (now() AT TIME ZONE 'UTC')
    """
  end
end
