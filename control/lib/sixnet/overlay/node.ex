defmodule Sixnet.Overlay.Node do
  @moduledoc """
  One stable overlay identity, owned by exactly one machine, user or case
  runtime.

  A node's WireGuard key rotates and its addresses come and go; its id does
  not. Customer copy calls the installed product the **Connector** — "node" is
  an internal word and never appears in a user-facing string.

  Every column here is a projection of `Sixnet.Overlay.NodeEvent`. Nothing
  else writes them, and `mix ledger.rebuild --ledger overlay_nodes` rewrites
  all of them from the stream.

  No `organization_id`: a node's tenancy is its grants. One laptop, two orgs,
  two addresses, both live (design §3).
  """

  use Sixnet.Schema

  import Ecto.Changeset

  alias Sixnet.Subjects.Subject
  alias Sixnet.Overlay.NodeKey

  @statuses [:active, :revoked]

  @doc "Every status a node row can hold."
  def statuses, do: @statuses

  schema "nodes" do
    field :name, :string
    field :head_node_id, :string
    field :node_credential_hash, :string, redact: true
    field :status, Ecto.Enum, values: @statuses, default: :active
    field :version, :string
    field :last_update_failure, :map

    belongs_to :machine, Subject
    belongs_to :user, Subject
    belongs_to :case_runtime, Subject

    has_many :node_keys, NodeKey

    timestamps()
  end

  @doc false
  def changeset(node, attrs) do
    node
    |> cast(attrs, [
      :name,
      :head_node_id,
      :node_credential_hash,
      :status,
      :version,
      :last_update_failure,
      :machine_id,
      :user_id,
      :case_runtime_id
    ])
    |> validate_required([:name, :status])
    |> unique_constraint(:head_node_id)
    |> check_constraint(:machine_id,
      name: :nodes_exactly_one_owner,
      message: "a node is owned by exactly one machine, user or case runtime"
    )
  end
end
