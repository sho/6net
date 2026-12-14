defmodule Sixnet.Overlay.OrgEgress do
  @moduledoc """
  One organization's egress policy: the relay its traffic leaves through, and
  the hosts it may reach once it is out there.

  `selected_service_id` names an **approved** `Sixnet.Overlay.NodeService`
  of kind `:egress` in this organization. That rule lives in
  `Sixnet.Overlay.EgressSelection` rather than in the database: a `declared`
  relay is a perfectly real row and a foreign key cannot tell the difference.

  **NULL is a refusal, not a default.** An organization with no selection gets
  no egress reach grant at all — no case falls back to whichever relay it used
  last, and none of them leaves through the mothership.

  `allowed_hosts` is replaced whole on every change, never merged. An allowlist
  that can only grow is not an allowlist, and an empty one is a decision.

  Every column here is a projection of `Sixnet.Overlay.OrgEgressEvent`.
  Nothing else writes them, and `mix ledger.rebuild --ledger overlay_org_egress`
  rewrites all of them from the stream. Today's `egress_routes` is migrated
  INTO that stream and retired by S5; it is not a parallel source (design §3).
  """

  use Sixnet.Schema

  import Ecto.Changeset

  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.NodeService

  schema "org_egress" do
    field :allowed_hosts, {:array, :string}, default: []

    belongs_to :organization, Network
    belongs_to :selected_service, NodeService

    timestamps()
  end

  @doc false
  def changeset(org_egress, attrs) do
    org_egress
    |> cast(attrs, [:organization_id, :selected_service_id, :allowed_hosts])
    |> validate_required([:organization_id, :allowed_hosts])
    |> unique_constraint(:organization_id)
    |> foreign_key_constraint(:selected_service_id)
  end
end
