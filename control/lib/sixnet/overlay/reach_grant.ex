defmodule Sixnet.Overlay.ReachGrant do
  @moduledoc """
  One rendered source→service path: this node may reach that declared listener,
  because of this decision, until this moment.

  There is no generic "reach that machine". The target is always a
  `Sixnet.Overlay.NodeService` — a typed service on a declared port — and
  the grantee is always one node. S2's renderer reads this table and nothing
  else.

  `basis` names the product decision that opened the path and `basis_ref`
  points at the row that decision lives in. It is a pointer rather than a
  foreign key on purpose: the referent's table varies by basis, and a
  polymorphic foreign key is not something the database can enforce either way.
  Reads go through the basis first. A basis that names a row REQUIRES the
  pointer, and `platform_default` — which names no decision — may not carry
  one; `explicit` is a human saying so, with nothing to point at; `same_owner`
  points at the person who owns both machines.

  `expires_at` is required for every basis but the three `unbounded_bases/0`
  name, which are bounded by facts instead of a clock:

    * `platform_default` lives exactly as long as the node's grant does — and
      is withdrawn with it.
    * `same_owner` — a person's machine reaching their own other machine's
      `api` or `ssh` (`Sixnet.Overlay.OwnerReach.kinds/0`) — lives as long
      as both machines' grants and the service do. Each of those already
      withdraws it in its own transaction (`Services.remove/3`,
      `Grants.deactivate/3`, `Nodes.revoke/3`). A clock would need a renewer,
      and a lapse would cut the person off from their own box for no reason
      anyone decided.
    * `machine_operator` — a person's machine reaching an organisation
      machine's `ssh` because they hold the `machine#operator` relation on it
      (`Sixnet.Overlay.OperatorReach`) — lives as long as that relation,
      which withdraws it in its own transaction
      (`Sixnet.Relations.withdraw/3`), and as long as the grants and the
      service do, exactly as `same_owner`. `basis_ref` is the relation.

  ## Both ends in one organization

  Both ends are composite, and both name the same organization as the row:

    * `(grantee_node_id, organization_id)` references `node_grants (node_id,
      organization_id)`. The organization is the SERVICE's, so without this a
      grantee from one tenant could be given a path in another — and the
      renderer would have no address to draw as that path's `src`.
    * `(service_id, organization_id)` references `node_services (id,
      organization_id)`. `organization_id` here is a COPY of the service's, and
      this is what stops the copy drifting from its source. Without it a path
      could point at a listener in one tenant while claiming another, and a
      grantee holding an address in both would have it rendered as a filter in
      the wrong `/64` — reaching a listener that organization never declared.
      `Sixnet.Overlay.Render` refuses such a row again, by taking the
      service's word over the path's and raising if they differ.

  Both keys prove a ROW exists, not that it is live — a grant is deactivated,
  never deleted. Withdrawing the paths of a deactivated grant is the writer's
  job (`Sixnet.Overlay.Grants.deactivate/3`), not the database's.

  Every column here is a projection of `Sixnet.Overlay.ReachGrantEvent`.
  Nothing else writes them, and `mix ledger.rebuild --ledger
  overlay_reach_grants` rewrites all of them from the stream.
  """

  use Sixnet.Schema

  import Ecto.Changeset

  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeService

  @statuses [:active, :revoked, :expired]
  @bases [
    :platform_default,
    :org_egress_selection,
    :db_grant,
    :preview_share,
    :explicit,
    :same_owner,
    :machine_operator
  ]

  # Invariant 3's other half: a grant has a CAUSATION. Five of the seven bases
  # name a row — a db grant, a preview share, an org's egress selection, the
  # person who owns both machines, the operator relation — and a path opened
  # by one of them without the pointer is a path nobody can trace back.
  # `platform_default` names no decision and must not pretend to; only
  # `explicit`, a human saying so, is genuinely free either way.
  @referring_bases [
    :db_grant,
    :preview_share,
    :org_egress_selection,
    :same_owner,
    :machine_operator
  ]

  # The bases bounded by facts rather than by a clock: see the moduledoc.
  # `reach_grants_expiry_unless_unbounded` is the database's copy.
  @unbounded_bases [:platform_default, :same_owner, :machine_operator]

  @doc """
  Every status a path can hold.

  `revoked` and `expired` are both dead and deliberately distinct: an operator
  asking why a path went away gets "somebody withdrew it upstream" or "it
  lapsed" off the row, without replaying the stream.
  """
  def statuses, do: @statuses

  @doc "Every decision that may open a path — design §8, exact."
  def bases, do: @bases

  @doc """
  The bases that carry no expiry, because something other than a clock ends
  them. Every reader of a path's liveness asks this list rather than naming a
  basis, so the changeset, the renderer and the inspector cannot disagree.
  """
  @spec unbounded_bases() :: [atom()]
  def unbounded_bases, do: @unbounded_bases

  schema "reach_grants" do
    field :status, Ecto.Enum, values: @statuses, default: :active
    field :basis, Ecto.Enum, values: @bases
    field :basis_ref, Ecto.UUID
    field :expires_at, :utc_datetime_usec

    belongs_to :grantee_node, Node
    belongs_to :service, NodeService
    belongs_to :organization, Network

    timestamps()
  end

  @doc false
  def changeset(reach_grant, attrs) do
    reach_grant
    |> cast(attrs, [
      :grantee_node_id,
      :service_id,
      :organization_id,
      :status,
      :basis,
      :basis_ref,
      :expires_at
    ])
    |> validate_required([:grantee_node_id, :service_id, :organization_id, :status, :basis])
    |> validate_expiry()
    |> validate_basis_ref()
    |> unique_constraint([:grantee_node_id, :service_id])
    # The composite FK, named because it is not the one Ecto would infer from a
    # column. Declaring it is what turns "this grantee has no address in the
    # service's organization" into a two-tuple instead of a raised
    # `Ecto.ConstraintError` out of the projection.
    |> foreign_key_constraint(:grantee_node_id,
      name: :reach_grants_grantee_node_grants_fkey,
      message: "the grantee holds no grant in this organization"
    )
    # And the same for the far end: this row's organization is a copy of the
    # service's, and a copy that names a different one is not a path.
    |> foreign_key_constraint(:service_id,
      name: :reach_grants_service_org_fkey,
      message: "the service does not live in this organization"
    )
  end

  # Invariant 3 of design §8: every grant has a basis, a causation and an
  # expiry. The exceptions are the unbounded bases, which are bounded by grants
  # and services instead of by a clock — so it is enforced here, against the
  # basis, rather than as a blanket `validate_required`.
  defp validate_expiry(changeset) do
    if get_field(changeset, :basis) in @unbounded_bases do
      changeset
    else
      validate_required(changeset, [:expires_at])
    end
  end

  defp validate_basis_ref(changeset) do
    case get_field(changeset, :basis) do
      :platform_default -> refute_basis_ref(changeset)
      basis when basis in @referring_bases -> validate_required(changeset, [:basis_ref])
      _basis -> changeset
    end
  end

  defp refute_basis_ref(changeset) do
    case get_field(changeset, :basis_ref) do
      nil -> changeset
      _ref -> add_error(changeset, :basis_ref, "must be blank")
    end
  end
end
