defmodule Sixnet.Overlay.NodeClaim do
  @moduledoc """
  Whose a node is, to one tenant.

  A device is one key and one node however many tenants it is used with, so
  its owner is a question with one answer per tenant: the person, machine or
  runtime of theirs that enrolled it or attached it. A tenant has at most one
  live claim on a node, and an ended one stays for the record.

  `name` is what the node is called there. It is made from the tenant's own
  label for the owner, so it is as private to the tenant as the owner is.

  `tenant_id` is nil on the platform's own nodes, as it is on the platform's
  network.

  `expires_at` is when the claim lapses, and nil for one that never does. A
  lapsed claim is still live: it keeps the device's addresses, names, services
  and paths, and the network carries none of them until the tenant renews it
  (`Sixnet.Overlay.ClaimExpiry`). `lapsed_at` is when the sweep recorded the
  lapse, and is cleared by a renewal.

  A projection of `claimed`, `claim_expiry_set`, `claim_lapsed`, `claim_ended`
  and `revoked` in `Sixnet.Overlay.NodeEvent`. `Sixnet.Overlay.NodeClaims`
  reads it.
  """

  use Sixnet.Schema

  import Ecto.Changeset

  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Overlay.Node
  alias Sixnet.Subjects.Subject
  alias Sixnet.Tenants.Tenant

  @primary_key {:id, Ecto.UUID, autogenerate: false}

  schema "node_claims" do
    field :name, :string
    field :claimed_at, :utc_datetime_usec
    field :ended_at, :utc_datetime_usec
    field :expires_at, :utc_datetime_usec
    field :lapsed_at, :utc_datetime_usec
    # The node's newest stored World and config when the claim was made, for
    # a claim on a node that was already on the network. See
    # `Sixnet.Overlay.Nodes.claim/3`.
    field :stored_world, :integer
    field :stored_config, :integer

    belongs_to :node, Node
    belongs_to :tenant, Tenant
    belongs_to :machine, Subject
    belongs_to :user, Subject
    belongs_to :case_runtime, Subject
    belongs_to :enrollment, Enrollment

    timestamps()
  end

  @fields [
    :id,
    :node_id,
    :tenant_id,
    :name,
    :machine_id,
    :user_id,
    :case_runtime_id,
    :enrollment_id,
    :claimed_at,
    :ended_at,
    :expires_at,
    :lapsed_at,
    :stored_world,
    :stored_config
  ]

  @doc false
  def changeset(claim, attrs) do
    claim
    |> cast(attrs, @fields)
    |> validate_required([:id, :node_id, :name, :claimed_at])
    |> unique_constraint(:tenant_id, name: :node_claims_one_live_per_tenant)
    |> unique_constraint(:enrollment_id)
    |> foreign_key_constraint(:tenant_id)
    |> foreign_key_constraint(:enrollment_id)
    |> foreign_key_constraint(:machine_id)
    |> foreign_key_constraint(:user_id)
    |> foreign_key_constraint(:case_runtime_id)
    |> check_constraint(:machine_id,
      name: :node_claims_exactly_one_owner,
      message: "a claim is by exactly one machine, user or case runtime"
    )
  end
end
