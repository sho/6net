defmodule Sixnet.Overlay.NodeGrant do
  @moduledoc """
  One node's place in one organization: `node × org → address`.

  A node carries no `organization_id` (design §3), so this is the table that
  puts it in a tenant — and the only one. A laptop whose owner belongs to two
  organizations holds two grants, two addresses, both live.

  **The address is not a column.** It is the organization's `/80` plus this
  grant's `host_index`, rendered by `Sixnet.Overlay.Grants.address/1`. An
  org's prefix and a node's address cannot disagree when only one of them is
  written down.

  `host_index` is allocated sequentially from 1 under the organization's
  advisory lock and is **never recycled** (design §2): a grant is deactivated,
  never deleted, so an address never names two nodes in any log or packet
  filter. `dns_label` is the node's name in this organization, unique within
  it, and the label S2's renderer puts in the world document's `names`.

  `link_id` is how the node comes to be there: by a link another organization
  exports it over, or, where it is nil, in its own right
  (`Sixnet.Overlay.Grants`, "A place is its device's own or a link's").

  Every column here is a projection of `Sixnet.Overlay.NodeGrantEvent`.
  Nothing else writes them, and `mix ledger.rebuild --ledger
  overlay_node_grants` rewrites all of them from the stream.
  """

  use Sixnet.Schema

  import Ecto.Changeset

  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.OrgLink
  alias Sixnet.Slug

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

  @doc """
  The tags the node has in this organization, for whatever reads them. A place
  that is a link's has none: the row may hold some from when the node was there
  in its own right, and they are what it has when it is so again.
  """
  @spec tags(t()) :: [String.t()]
  def tags(%__MODULE__{link_id: nil, tags: tags}), do: tags || []
  def tags(%__MODULE__{}), do: []

  @doc """
  A provider's slug as it ends the name of a place its link brings,
  `<name>.<provider-slug>`: exactly as it is, where it has the format of a slug
  (`Network.slug_format/0`), as a `link:` rule and a DNS name have it.

  An imported network may have a slug that is not of that format, which a name
  cannot carry and no `link:` rule can say. It is slugged, one segment at a
  time, so that its devices have a place all the same.
  """
  @spec provider_part(String.t()) :: String.t()
  def provider_part(provider_slug) do
    if provider_slug =~ Network.slug_format() do
      provider_slug
    else
      provider_slug |> String.split(".") |> Enum.map_join(".", &Slug.slugify/1)
    end
  end

  @doc "Whether a link's place has the name of one from this provider."
  @spec named_for?(t(), String.t()) :: boolean()
  def named_for?(%__MODULE__{dns_label: label}, provider_slug),
    do: String.ends_with?(label, "." <> provider_part(provider_slug))

  @doc """
  The name a `link:<provider-slug>/<name>` rule or test has for a link's place:
  its label without the provider's slug at the end. The slug is taken off once,
  since a device's own name may end in it too: `harbor.ada` of the provider
  `ada` is `harbor.ada.ada` in the consumer.
  """
  @spec source_label(t(), String.t()) :: String.t()
  def source_label(%__MODULE__{dns_label: label}, provider_slug),
    do: String.replace_suffix(label, "." <> provider_part(provider_slug), "")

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
