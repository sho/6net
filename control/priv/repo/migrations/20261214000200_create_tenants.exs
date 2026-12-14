defmodule Sixnet.Repo.Migrations.CreateTenants do
  use Ecto.Migration

  def change do
    create table(:tenants, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :name, :string, null: false
      # SHA-256 of the secret half of the credential. The secret is shown
      # once, when the tenant is made.
      add :secret_hash, :binary, null: false
      add :disabled_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:tenants, [:name])

    # Null on the platform network and on rows made before tenants existed:
    # no tenant can act on those.
    alter table(:networks) do
      add :tenant_id, references(:tenants, type: :binary_id, on_delete: :restrict)
    end

    alter table(:subjects) do
      add :tenant_id, references(:tenants, type: :binary_id, on_delete: :restrict)
    end

    create index(:networks, [:tenant_id])
    create index(:subjects, [:tenant_id])
  end
end
