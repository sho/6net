defmodule Sixnet.Repo.Migrations.AddTenantMaxNetworks do
  use Ecto.Migration

  # Null is no limit, which is what every tenant made before this has.
  def change do
    alter table(:tenants) do
      add :max_networks, :integer
    end

    create constraint(:tenants, :tenants_max_networks_not_negative, check: "max_networks >= 0")
  end
end
