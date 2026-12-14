defmodule Sixnet.Overlay.Prefix.Slot do
  @moduledoc """
  One org index, spent. The `overlay_prefixes` high-water table.

  The index is the primary key, so a slot cannot be issued twice, and the row
  outlives the organization that took it (`organization_id` is nilified, never
  deleted). That is what makes design §2's "never reused" literally true rather
  than a property of nobody having written the deletion yet: the allocator
  reads `max(index)` here, so a departed organization's address stays spent.

  Written only by `Sixnet.Overlay.Prefix`, under that module's advisory
  lock.
  """

  use Sixnet.Schema

  alias Sixnet.Overlay.Network

  # The index IS the identity — this table exists to make one unrepeatable.
  @primary_key {:index, :integer, autogenerate: false}

  schema "overlay_prefixes" do
    belongs_to :organization, Network

    timestamps(updated_at: false)
  end
end
