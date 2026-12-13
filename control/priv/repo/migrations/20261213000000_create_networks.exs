defmodule Sixnet.Repo.Migrations.CreateNetworks do
  use Ecto.Migration

  def change do
    create table(:networks, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :name, :string, null: false
      add :slug, :string, null: false
      add :overlay_prefix, :inet
      add :closed_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:networks, [:slug])
    create unique_index(:networks, [:overlay_prefix])
  end
end
