defmodule Sixnet.Overlay.Traffic.Bucket do
  @moduledoc """
  One reporter's bytes to and from one peer address over one bucket: a minute
  (`bucket_seconds: 60`, kept seven days) or an hour (`3600`, kept thirteen
  months).

  **Metrics, outside the Tao's fact rule** (design decision 5): a row is a
  lossy summary that merges — a second write to the same bucket adds — never a
  fact whose history is the truth. Nothing bills from it or decides on it.
  Written only by `Sixnet.Overlay.Traffic.Store`, through `insert_all` and
  the rollup's INSERT … SELECT, so the table has a database id default and
  this schema has no changeset.

  Only a peer that resolved to a node with an active grant is stored, so
  `peer_node_id` is nil only once that node is deleted (`nilify_all`);
  `peer_address` is the canonical spelling and is part of the unique key.
  """

  use Sixnet.Schema

  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node

  schema "overlay_traffic" do
    field :bucket_start, :utc_datetime_usec
    field :bucket_seconds, :integer
    field :peer_address, :string
    field :rx_bytes, :integer
    field :tx_bytes, :integer
    field :seconds_seen, :integer
    field :last_handshake_at, :utc_datetime_usec

    belongs_to :organization, Network
    belongs_to :reporter_node, Node
    belongs_to :peer_node, Node
  end
end
