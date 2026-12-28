defmodule Sixnet.Overlay.TenantRevision do
  @moduledoc """
  One of a tenant's own revisions of a document of a device another tenant has
  too: the `number` the tenant reads, the stored revision its cut of the
  document changed at, and when that was stored.

  Written by `Sixnet.Overlay.TenantRevisions` and by nothing else, in the
  transaction that stores the revision. Its key is the device, the tenant, the
  document and the number, which is also what finds a tenant's newest.

  Derived state, like the revisions it numbers: no append-only trigger, and it
  goes with its node.
  """

  use Sixnet.Schema

  alias Sixnet.Overlay.Node
  alias Sixnet.Tenants.Tenant

  @primary_key false

  schema "overlay_tenant_revisions" do
    belongs_to :node, Node, primary_key: true
    belongs_to :tenant, Tenant, primary_key: true
    field :document, Ecto.Enum, values: [:world, :config], primary_key: true
    field :number, :integer, primary_key: true
    field :stored_revision, :integer
    field :at, :utc_datetime_usec
  end
end
