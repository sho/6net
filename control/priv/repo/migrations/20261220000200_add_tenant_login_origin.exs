defmodule Sixnet.Repo.Migrations.AddTenantLoginOrigin do
  use Ecto.Migration

  # Null is the installation's own origin, `LOGIN_ORIGIN`, which is what every
  # tenant made before this has.
  def change do
    alter table(:tenants) do
      add :login_origin, :string
    end
  end
end
