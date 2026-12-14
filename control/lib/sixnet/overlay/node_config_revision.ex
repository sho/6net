defmodule Sixnet.Overlay.NodeConfigRevision do
  @moduledoc """
  One rendered config document for one node, as the node pulls it.

  Master §2.5 is the shape inside `rendered`: the node's grants and addresses,
  its declared services, its organization's egress, the gateway it dials and
  the internal CA it trusts. A node serves nothing until it holds one.

  Numbered on its own counter, independently of
  `Sixnet.Overlay.WorldRevision`. A render that moves only the config writes
  here and allocates **no** `Sixnet.Overlay.Change`: the change stream is a
  World cursor, the node long-polls its own config, and the head has no
  interest in it.

  Everything `Sixnet.Overlay.WorldRevision`'s moduledoc says about the
  writer, the lock and the undeclared unique constraint holds here too.
  """

  use Sixnet.Schema

  import Ecto.Changeset

  alias Sixnet.Overlay.Node

  schema "node_config_revisions" do
    field :revision, :integer
    field :renderer_version, :integer
    field :rendered, :map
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
