defmodule Sixnet.Repo.Migrations.CreateEvents do
  use Ecto.Migration

  def change do
    # What changed in a tenant's networks, for it to read back by cursor.
    # `position` is null until the feed is read: see `Sixnet.Events.Feed`.
    create table(:events) do
      add :tenant_id, references(:tenants, type: :binary_id, on_delete: :delete_all), null: false

      add :network_id, references(:networks, type: :binary_id, on_delete: :delete_all),
        null: false

      add :position, :bigint
      add :resource, :string, null: false
      add :record_id, :binary_id
      add :occurred_at, :utc_datetime_usec, null: false
    end

    create unique_index(:events, [:tenant_id, :position])

    create index(:events, [:tenant_id, :id],
             where: "position IS NULL",
             name: :events_unnumbered_index
           )

    create index(:events, [:network_id])
  end
end
