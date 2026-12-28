defmodule Sixnet.Repo.Migrations.StampDefaultTimesInUtc do
  @moduledoc """
  Makes the four time columns a default stamps hold UTC whatever the session's
  time zone is.

  Every time column in this schema is `timestamp without time zone` and means
  UTC. Ecto writes UTC into them. Four are written by a column default
  instead, and the default was `now()`, which a `timestamp` column stores in
  the session's zone: local time, wherever the database's or the role's
  `TimeZone` is not UTC.

    * `overlay_changes.at`
    * `world_revisions.at`
    * `node_config_revisions.at`
    * `node_grant_slots.inserted_at`

  The code compares the first three with UTC values: the cutoff of
  `Sixnet.Overlay.Render.Store.compact_changes/2` and `prune_revisions/2`,
  and a node's `last_seen_at` in `Sixnet.Overlay.Health`. In such a session
  those comparisons were off by the zone's offset.

  The default becomes `now() AT TIME ZONE 'UTC'`. In a UTC session that is
  the value `now()` gave, to the microsecond, so nothing changes there.

  ## What it locks

  `ALTER TABLE ... ALTER COLUMN ... SET DEFAULT` changes the catalog only. It
  rewrites and reads no row. It takes an `ACCESS EXCLUSIVE` lock on the
  table for that instant, which waits for every transaction that has touched
  the table, and everything else that wants the table queues behind it while
  it waits. A render writes three of these tables in one transaction, so the
  statements run one at a time, each in a transaction of its own
  (`@disable_ddl_transaction`): the migration never holds one table while it
  waits for another, and so cannot deadlock with a render. Each statement
  can be run again, so a migration that stops half way is run again whole.

  ## Rows already stored

  In a database whose sessions were UTC there is nothing to repair.

  In one whose sessions were not, the rows these defaults stamped before this
  migration hold local time, and this migration leaves them. Until they are
  repaired they compare and sort against later rows as if they were written
  the offset later (east of UTC) or earlier (west of it). The repair, for a
  database whose sessions were in `zone`, is for each of the four columns

      UPDATE world_revisions
         SET at = (at AT TIME ZONE 'zone') AT TIME ZONE 'UTC'
       WHERE id IN (the rows written before this migration ran)

  with the rows chosen by something that orders them, the `seq` of
  `overlay_changes` or a revision's place before the first row written after
  the migration, and not by `at` itself. The hour a zone repeats when its
  clocks go back cannot be told apart; a zone with no such change, like
  Asia/Bangkok, converts exactly.
  """

  use Ecto.Migration

  @disable_ddl_transaction true

  @columns [
    {"overlay_changes", "at"},
    {"world_revisions", "at"},
    {"node_config_revisions", "at"},
    {"node_grant_slots", "inserted_at"}
  ]

  def up, do: each("(now() AT TIME ZONE 'UTC')")

  def down, do: each("now()")

  defp each(default) do
    for {table, column} <- @columns do
      execute("ALTER TABLE #{table} ALTER COLUMN #{column} SET DEFAULT #{default}")
    end
  end
end
