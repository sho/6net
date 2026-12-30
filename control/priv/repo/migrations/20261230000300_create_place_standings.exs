defmodule Sixnet.Repo.Migrations.CreatePlaceStandings do
  @moduledoc """
  What a network has for a person's device while its person keeps it out
  (`Sixnet.Overlay.PlaceStanding`): one row for each network and claim, with who
  decided it and when, where somebody did.

  A new table, empty, that no release from before this one reads or writes.
  Making it takes a lock on `networks` and on `node_claims` for an instant, for
  the two keys.

  Going down is refused while there is a row: with the table gone, nothing says
  that a network took a device out, or let one in, while its person kept it out.
  It goes down before the migration that made `node_claims` does.
  """

  use Ecto.Migration

  def up do
    create table(:place_standings, primary_key: false) do
      add :claim_id, references(:node_claims, type: :binary_id, on_delete: :delete_all),
        primary_key: true

      add :organization_id, references(:networks, type: :binary_id, on_delete: :delete_all),
        primary_key: true

      add :standing, :string, null: false
      add :place_seq, :integer, null: false
      add :decided_by, :map
      add :decided_at, :utc_datetime_usec
    end

    create constraint(:place_standings, :place_standings_standing,
             check: "standing IN ('in', 'removed', 'left')"
           )
  end

  def down do
    # No row may come between the count and the drop.
    execute "LOCK TABLE place_standings IN ACCESS EXCLUSIVE MODE"

    execute """
    DO $$
    DECLARE held bigint;
    BEGIN
      SELECT count(*) INTO held FROM place_standings;

      IF held > 0 THEN
        RAISE EXCEPTION
          'cannot roll back place_standings: % row(s), each what a network decided about a device its person keeps out, would be lost, and a device the network took out could be let in again; leave this migration in place, or delete the rows first if that is meant',
          held;
      END IF;
    END $$
    """

    drop table(:place_standings)
  end
end
