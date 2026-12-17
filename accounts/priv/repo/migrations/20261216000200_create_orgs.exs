defmodule SixnetAccounts.Repo.Migrations.CreateOrgs do
  use Ecto.Migration

  def change do
    create table(:orgs, primary_key: false) do
      # Also the id of its network in the control API.
      add :id, :uuid, primary_key: true
      add :name, :text, null: false
      add :slug, :text, null: false
      add :personal, :boolean, null: false, default: false
      # When its network was asked for, and the prefix it was given.
      add :network_requested_at, :utc_datetime_usec
      add :prefix, :text
      add :closed_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:orgs, [:slug])

    # What the control API accepts. It refuses anything else for good.
    create constraint(:orgs, :slug_is_accepted_by_control,
             check: "slug ~ '^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$'"
           )

    create constraint(:orgs, :name_is_safe_in_mail,
             check: "char_length(name) BETWEEN 1 AND 64 AND name !~ '[/:\\n\\r]'"
           )

    create table(:memberships, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:orgs, type: :uuid), null: false
      add :account_id, references(:accounts, type: :uuid), null: false
      add :role, :text, null: false
      add :ended_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec)
    end

    create constraint(:memberships, :role_is_known, check: "role IN ('owner', 'member')")
    create index(:memberships, [:account_id])

    create unique_index(:memberships, [:org_id, :account_id],
             where: "ended_at IS NULL",
             name: :memberships_one_live_for_each_person
           )

    create table(:network_days, primary_key: false) do
      add :day, :date, primary_key: true
      add :used, :integer, null: false
    end

    # A person's devices, as the control API has named them.
    create table(:devices, primary_key: false) do
      add :node_id, :uuid, primary_key: true
      add :account_id, references(:accounts, type: :uuid), null: false
      add :name, :text
      add :first_seen_at, :utc_datetime_usec, null: false
      add :removed_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec)
    end

    create index(:devices, [:account_id])

    # A port of a device, opened to its owner's other devices in one org.
    create table(:shares, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:orgs, type: :uuid), null: false
      add :account_id, references(:accounts, type: :uuid), null: false
      add :node_id, :uuid, null: false
      add :port, :integer, null: false
      add :kind, :text, null: false
      # Known once the control API has answered.
      add :service_id, :uuid
      add :removed_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:shares, [:org_id, :node_id, :port],
             where: "removed_at IS NULL",
             name: :shares_one_live_for_each_port
           )
  end
end
