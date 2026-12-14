defmodule Sixnet.Overlay.Change do
  @moduledoc """
  One entry in the commit-ordered outbox the head's cursor walks.

  A `world` change says that a node's World moved to a revision; the head
  fetches that document. A `removed` change says to deregister the node and
  close its session. Neither carries a document. Older readers ignore kind
  and invalidate their cache, but do not provide durable deregistration.

  ## Why `seq` is the primary key, and why it is not a sequence

  `seq` is allocated by `Sixnet.Overlay.Render.Store.next_seq/1`, inside
  `pg_advisory_xact_lock(hashtextextended('overlay:render', 0))`, and the row
  commits before that lock is released. A Postgres sequence would hand out its
  number *before* the transaction commits, so a reader walking the cursor could
  see seq 7 while 6 was still in flight, take 7 as its cursor, and skip 6
  forever. One global lock is what makes the numbers a reader sees the numbers
  that were written — and at our render volumes it is free.

  It is the primary key because it IS this row's identity: the head addresses
  changes by nothing else, and a second surrogate id would be a second answer
  to "which change is this".

  Nothing declares a `unique_constraint/3` for it. A duplicate `seq` means the
  render lock did not hold, which is a broken invariant rather than a caller's
  mistake, and it should raise.

  ## The compaction horizon

  `overlay_changes` compacts to the latest `seq` per node
  (`Sixnet.Overlay.Render.Store.compact_changes/2`), so the stream has a
  floor that rises over time. A head whose cursor is below that floor has
  missed an event that no longer exists and must full-refresh — the 410 in
  master §2.3, decided in one place:
  `Sixnet.Overlay.Render.Store.changes_since/2`.
  """

  use Sixnet.Schema

  import Ecto.Changeset

  alias Sixnet.Overlay.Node

  @primary_key {:seq, :integer, autogenerate: false}

  schema "overlay_changes" do
    field :world_revision, :integer
    field :kind, :string, default: "world"
    field :at, :utc_datetime_usec, read_after_writes: true

    belongs_to :node, Node
  end

  @fields [:seq, :node_id, :world_revision, :kind]

  @doc false
  def changeset(change, attrs) do
    change
    |> cast(attrs, @fields)
    |> validate_required(@fields)
    |> validate_inclusion(:kind, ["world", "removed"])
  end
end
