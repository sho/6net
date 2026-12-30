defmodule Sixnet.Repo.Migrations.CreatePlaceAbsences do
  @moduledoc """
  The networks a person keeps a device of theirs out of
  (`Sixnet.Overlay.PlaceAbsence`): one row for each network and claim.

  A new table, empty, that no release from before this one reads or writes.
  Making it takes a lock on `networks` and on `node_claims` for an instant, for
  the two keys.

  Going down is refused while there is a row: with the table gone, nothing says
  that a person chose to keep a device out, and it would be let in again. It goes
  down before the migration that made `node_claims` does.
  """

  use Ecto.Migration

  def up do
    create table(:place_absences, primary_key: false) do
      add :claim_id, references(:node_claims, type: :binary_id, on_delete: :delete_all),
        primary_key: true

      add :organization_id, references(:networks, type: :binary_id, on_delete: :delete_all),
        primary_key: true

      add :inserted_at, :utc_datetime_usec, null: false
    end
  end

  def down do
    # No row may come between the count and the drop.
    execute "LOCK TABLE place_absences IN ACCESS EXCLUSIVE MODE"

    execute """
    DO $$
    DECLARE kept bigint;
    BEGIN
      SELECT count(*) INTO kept FROM place_absences;

      IF kept > 0 THEN
        RAISE EXCEPTION
          'cannot roll back place_absences: % row(s), each a person''s choice to keep a device out of a network, would be lost, and the devices let in again; leave this migration in place, or delete the rows first if that is meant',
          kept;
      END IF;
    END $$
    """

    drop table(:place_absences)
  end
end
