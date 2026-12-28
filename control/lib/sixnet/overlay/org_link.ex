defmodule Sixnet.Overlay.OrgLink do
  @moduledoc """
  A bilateral link from one organization (`provider_org`) to another
  (`consumer_org`).

  A provider org offers a link (minting a one-time offer token) and declares
  `exports` in its network policy. Once the consumer org accepts the link,
  `Sixnet.Overlay.OrgLinks` projects scoped guest `NodeGrant`s for each exported
  provider node into the consumer org's `/80`.

  Either organization may revoke the link at any instant, which immediately
  deactivates every guest grant hanging off `link_id` and re-renders both ends.

  ## A link's row is never deleted

  A revoked link stays as a row. `node_grants.link_id` is `ON DELETE SET
  NULL`, and a grant with no `link_id` reads everywhere as one of the
  consumer's own: a deleted link would turn its guests into ordinary grants
  in the consumer. Nothing deletes a link's row today, nor a network's,
  which would take its links with it (`ON DELETE CASCADE`). Whatever comes
  to delete either has to end the link's guests first.
  """

  use Sixnet.Schema

  import Ecto.Changeset

  alias Sixnet.Overlay.Network

  @statuses [:pending, :active, :revoked]

  def statuses, do: @statuses

  schema "org_links" do
    field :status, Ecto.Enum, values: @statuses, default: :pending
    field :token_hash, :string, redact: true
    field :accepted_at, :utc_datetime_usec
    field :revoked_at, :utc_datetime_usec

    belongs_to :provider_org, Network
    belongs_to :consumer_org, Network

    timestamps()
  end

  @doc false
  def changeset(link, attrs) do
    link
    |> cast(attrs, [
      :provider_org_id,
      :consumer_org_id,
      :status,
      :token_hash,
      :accepted_at,
      :revoked_at
    ])
    |> validate_required([:provider_org_id, :consumer_org_id, :status])
    |> check_constraint(:provider_org_id,
      name: :org_links_distinct_orgs,
      message: "cannot link an organization to itself"
    )
    |> unique_constraint(:provider_org_id,
      name: :org_links_one_open_per_pair,
      message: "a link between these organizations is already open"
    )
    |> foreign_key_constraint(:provider_org_id)
    |> foreign_key_constraint(:consumer_org_id)
  end
end
