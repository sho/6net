defmodule SixnetAccounts.Repo.Migrations.MarkRefusedDeviceRemovals do
  use Ecto.Migration

  # When a removal of this claim was refused: the control API did not say
  # which enrolment made it, and a claim is let go of in no other way. The
  # device is still there, and its owner and an operator have been told once.
  #
  # One nullable column with no default, so the table is locked for no longer
  # than it takes to change the catalogue.
  def change do
    alter table(:devices) do
      add :removal_refused_at, :utc_datetime_usec
    end
  end
end
