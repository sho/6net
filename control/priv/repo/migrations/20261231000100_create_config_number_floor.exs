defmodule Sixnet.Repo.Migrations.CreateConfigNumberFloor do
  @moduledoc """
  The number every config document stored from here on is numbered past
  (`Sixnet.Overlay.ConfigFloor`). One row at most, and none until
  `Sixnet.Release.restored/0` is run.

  A new table and nothing else, so no existing table is locked. A release from
  before this one neither reads nor writes it.

  Going down is refused while there is a row: with it gone, a config could be
  given a number at or below it.
  """

  use Ecto.Migration

  def up do
    create table(:overlay_config_floor, primary_key: false) do
      add :id, :integer, primary_key: true, default: 1
      add :number, :integer, null: false
      add :raised_at, :utc_datetime_usec, null: false
    end

    create constraint(:overlay_config_floor, :overlay_config_floor_one_row, check: "id = 1")

    create constraint(:overlay_config_floor, :overlay_config_floor_positive, check: "number > 0")
  end

  def down do
    # No row may come between the look and the drop.
    execute "LOCK TABLE overlay_config_floor IN ACCESS EXCLUSIVE MODE"

    execute """
    DO $$
    BEGIN
      IF EXISTS (SELECT 1 FROM overlay_config_floor) THEN
        RAISE EXCEPTION
          'cannot roll back overlay_config_floor: it holds the number that every config is numbered past since a restore; leave this migration in place';
      END IF;
    END $$
    """

    drop table(:overlay_config_floor)
  end
end
