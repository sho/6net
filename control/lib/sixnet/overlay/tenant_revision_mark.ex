defmodule Sixnet.Overlay.TenantRevisionMark do
  @moduledoc """
  The stored revision of a document through which a device's
  `Sixnet.Overlay.TenantRevision` rows are complete.

  A stored revision that changes no tenant's cut adds no row, so the rows
  cannot say how far they go. This does. A device with stored revisions past
  its mark, or with no mark, was last written by something that numbers
  nothing: a release from before the table, or nothing yet since a second
  tenant claimed it. See `Sixnet.Overlay.TenantRevisions`.
  """

  use Sixnet.Schema

  alias Sixnet.Overlay.Node

  @primary_key false

  schema "overlay_tenant_revision_marks" do
    belongs_to :node, Node, primary_key: true
    field :document, Ecto.Enum, values: [:world, :config], primary_key: true
    field :through, :integer
  end
end
