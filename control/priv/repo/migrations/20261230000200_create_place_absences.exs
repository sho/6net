defmodule Sixnet.Repo.Migrations.CreatePlaceAbsences do
  @moduledoc """
  The networks a person keeps a device of theirs out of
  (`Sixnet.Overlay.PlaceAbsence`): one row for each network and claim.

  A new table, empty, that no release from before this one reads or writes.
  Making it takes a lock on `networks` and on `node_claims` for an instant, for
  the two keys.

  Going down forgets every absence. It gives no device a place, and what then
  does is up to the release that runs. It goes down before the migration that
  made `node_claims` does.
  """

  use Ecto.Migration

  def change do
    create table(:place_absences, primary_key: false) do
      add :claim_id, references(:node_claims, type: :binary_id, on_delete: :delete_all),
        primary_key: true

      add :organization_id, references(:networks, type: :binary_id, on_delete: :delete_all),
        primary_key: true

      add :inserted_at, :utc_datetime_usec, null: false
    end
  end
end
