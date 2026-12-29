defmodule Sixnet.Repo.Migrations.KeepALinkWhileItHasGuestPlaces do
  @moduledoc """
  A link that still has guest places cannot be deleted.

  `node_grants.link_id` says a place is a link's and not its node's own, for
  as long as the row stands and whatever has become of the link: a revoked
  link is a row with a status, not a missing one. Every reader that asks how a
  device comes to be in an organization reads that column. The foreign key
  behind it was `ON DELETE SET NULL`, which would let the deletion of a link
  rewrite the answer on every place the link made. It becomes the default, no
  action: the database refuses to delete an `org_links` row that a
  `node_grants` row names.

  Nothing deletes a link, or a network, which would take its links with it:
  links end by `status`. This is the database holding what the code already
  does.

  ## What it locks

  Two statements, each in a transaction of its own
  (`@disable_ddl_transaction`).

  The first swaps the constraint in one `ALTER TABLE`, so there is no moment
  with none, and adds the new one `NOT VALID`, which reads no row. It takes an
  `ACCESS EXCLUSIVE` lock on `node_grants` and a `SHARE ROW EXCLUSIVE` lock on
  `org_links` for that instant; like any such lock it waits for the
  transactions that hold the tables and everything else queues behind it
  while it waits.

  The second validates it. `VALIDATE CONSTRAINT` takes `SHARE UPDATE
  EXCLUSIVE` on `node_grants` and `ROW SHARE` on `org_links`: reads and
  writes of both go on, and only another schema change, a `VACUUM` or an
  `ANALYZE` of `node_grants` waits. It reads every `node_grants` row once;
  rows with no `link_id` are not looked up. Measured on a developer's machine
  with 100,000 places, every one of them a link's, across 1,000 links: 19 ms
  for the validation and 3 ms for the swap; 15 ms with a third of them a
  link's.

  Each statement can be run again, so a migration that stops between them is
  run again whole. The old constraint never let a place name a link that was
  not there, so validation finds nothing.
  """

  use Ecto.Migration

  @disable_ddl_transaction true

  @constraint "node_grants_link_id_fkey"
  @references "FOREIGN KEY (link_id) REFERENCES org_links(id)"

  def up, do: swap("")

  def down, do: swap(" ON DELETE SET NULL")

  defp swap(on_delete) do
    execute("""
    ALTER TABLE node_grants
      DROP CONSTRAINT IF EXISTS #{@constraint},
      ADD CONSTRAINT #{@constraint} #{@references}#{on_delete} NOT VALID
    """)

    execute("ALTER TABLE node_grants VALIDATE CONSTRAINT #{@constraint}")
  end
end
