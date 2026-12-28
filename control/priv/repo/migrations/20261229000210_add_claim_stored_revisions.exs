defmodule Sixnet.Repo.Migrations.AddClaimStoredRevisions do
  @moduledoc """
  What a node had stored when a tenant claimed it: the numbers of its newest
  World and config, read under the render lock in the claim's transaction
  (`Sixnet.Overlay.Nodes.claim/3`).

  They are where the numbers the enrolling tenant reads stop being the stored
  ones (`Sixnet.Overlay.TenantView`, "What was stored before another claimed
  the device").

  Both are projections of the `claimed` event, and nothing is filled in here:
  a claim made before this folds to null in each, and is read by its date
  instead.
  """

  use Ecto.Migration

  def change do
    alter table(:node_claims) do
      add :stored_world, :integer
      add :stored_config, :integer
    end
  end
end
