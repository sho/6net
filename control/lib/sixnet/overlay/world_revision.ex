defmodule Sixnet.Overlay.WorldRevision do
  @moduledoc """
  One rendered World document for one node, as the head was served it.

  Master §2.4 is the shape inside `rendered`. This row is the envelope around
  it: which node it is for, which revision of that node's World it is, and
  which renderer produced it.

  Derived state, not a ledger. `Sixnet.Overlay.Render.Store` is the only
  writer, `revision` is dense per node and allocated under the global
  `overlay:render` advisory lock, and every row here is reproducible from the
  ledgers it was rendered from — which is why retention may delete it and why
  it carries no append-only trigger.

  The uniqueness of `(node_id, revision)` is **not** declared as a
  `unique_constraint/3` on the changeset, on purpose. Two revisions numbered
  the same means the render lock did not hold; that is a broken invariant
  rather than a caller's mistake, and it should raise out of the render rather
  than come back as a changeset somebody pattern-matches on.
  """

  use Sixnet.Schema

  import Ecto.Changeset

  alias Sixnet.Overlay.Node

  schema "world_revisions" do
    field :revision, :integer
    field :renderer_version, :integer
    field :rendered, :map

    # The database's clock, read back on write. Retention reads it.
    field :at, :utc_datetime_usec, read_after_writes: true

    belongs_to :node, Node
  end

  @fields [:node_id, :revision, :renderer_version, :rendered]

  @doc false
  def changeset(revision, attrs) do
    revision
    |> cast(attrs, @fields)
    |> validate_required(@fields)
  end
end
