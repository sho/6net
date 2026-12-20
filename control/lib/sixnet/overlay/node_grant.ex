defmodule Sixnet.Overlay.NodeGrant do
  @moduledoc """
  One node's place in one organization: `node × org → address`.

  A node carries no `organization_id` (design §3), so this is the table that
  puts it in a tenant — and the only one. A laptop whose owner belongs to two
  organizations holds two grants, two addresses, both live.

  **The address is not a column.** It is the organization's `/64` plus this
  grant's `host_index`, rendered by `Sixnet.Overlay.Grants.address/1`. An
  org's prefix and a node's address cannot disagree when only one of them is
  written down.

  `host_index` is allocated sequentially from 1 under the organization's
  advisory lock and is **never recycled** (design §2): a grant is deactivated,
  never deleted, so an address never names two nodes in any log or packet
  filter. `dns_label` is the node's name in this organization, unique within
  it, and the label S2's renderer puts in the world document's `names`.

  Every column here is a projection of `Sixnet.Overlay.NodeGrantEvent`.
  Nothing else writes them, and `mix ledger.rebuild --ledger
  overlay_node_grants` rewrites all of them from the stream.
  """

  use Sixnet.Schema

  import Ecto.Changeset

  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.OrgLink

  @statuses [:active, :inactive]

  @doc "Every status a grant can hold — master plan §2.6, exact."
  def statuses, do: @statuses

  schema "node_grants" do
    field :host_index, :integer
    field :dns_label, :string
    field :status, Ecto.Enum, values: @statuses, default: :active
    field :tags, {:array, :string}, default: []

    belongs_to :node, Node
    belongs_to :organization, Network
    belongs_to :link, OrgLink

    timestamps()
  end

  @doc false
  def changeset(node_grant, attrs) do
    node_grant
    |> cast(attrs, [:node_id, :organization_id, :host_index, :dns_label, :status, :tags, :link_id])
    |> validate_required([:node_id, :organization_id, :host_index, :dns_label, :status])
    |> validate_format(:dns_label, ~r/^[a-z0-9-]+(\.[a-z0-9-]+)*\z/)
    |> unique_constraint([:node_id, :organization_id])
    |> unique_constraint([:organization_id, :host_index])
    |> unique_constraint([:organization_id, :dns_label])
    |> foreign_key_constraint(:link_id)
  end
end
