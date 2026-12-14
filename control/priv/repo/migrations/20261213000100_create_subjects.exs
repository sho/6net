defmodule Sixnet.Repo.Migrations.CreateSubjects do
  use Ecto.Migration

  def change do
    create table(:subjects, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :kind, :string, null: false
      add :label, :string
      add :organization_id, references(:networks, type: :binary_id, on_delete: :delete_all)
      add :removed_at, :utc_datetime_usec
      add :computer_id, :binary_id
      add :runner, :string

      timestamps(type: :utc_datetime_usec)
    end

    create index(:subjects, [:organization_id, :kind])
    create index(:subjects, [:computer_id], where: "computer_id IS NOT NULL")

    create constraint(:subjects, :subjects_kind,
             check: "kind IN ('machine', 'user', 'runtime', 'computer')"
           )

    create constraint(:subjects, :subjects_network,
             check: "(kind = 'user') = (organization_id IS NULL)"
           )

    # A membership belongs to its network and its person, and goes with either.
    create table(:memberships, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :user_id, references(:subjects, type: :binary_id, on_delete: :delete_all), null: false

      add :organization_id, references(:networks, type: :binary_id, on_delete: :delete_all),
        null: false

      add :ended_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:memberships, [:user_id, :organization_id])
    create index(:memberships, [:organization_id])
  end
end
