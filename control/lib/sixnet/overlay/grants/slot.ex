defmodule Sixnet.Overlay.Grants.Slot do
  @moduledoc """
  One host index in one organization, spent. The `node_grant_slots` high-water
  table, and the per-org twin of `Sixnet.Overlay.Prefix.Slot`.

  `(organization_id, host_index)` is the primary key, so the same slot cannot
  be issued twice, and the row **outlives the node that took it**:
  `node_grants` is deleted with its node — the FK cascades, and dev really does
  delete nodes — so a high-water mark read from that table would hand the next
  arrival an address a log or a packet filter still remembers. Reading
  `max(host_index)` here instead is what makes design §2's "never recycled"
  literally true rather than a property of nobody having written the deletion
  yet.

  `node_id` is nilified rather than deleted for exactly that reason: a spent
  slot naming no node is the point of the table, not a broken row.

  Written only by `Sixnet.Overlay.Grants`, under that ledger's org lock.
  """

  use Sixnet.Schema

  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node

  # The org and the index together ARE the identity — this table exists to make
  # the pair unrepeatable.
  @primary_key false

  schema "node_grant_slots" do
    belongs_to :organization, Network, primary_key: true
    field :host_index, :integer, primary_key: true

    belongs_to :node, Node

    timestamps(updated_at: false)
  end
end
