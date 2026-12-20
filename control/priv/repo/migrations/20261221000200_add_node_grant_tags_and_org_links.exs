defmodule Sixnet.Repo.Migrations.AddNodeGrantTagsAndOrgLinks do
  use Ecto.Migration

  def up do
    create table(:org_links, primary_key: false) do
      add :id, :binary_id, primary_key: true, default: fragment("uuidv7()")

      add :provider_org_id, references(:networks, type: :binary_id, on_delete: :delete_all),
        null: false

      add :consumer_org_id, references(:networks, type: :binary_id, on_delete: :delete_all),
        null: false

      add :status, :string, null: false, default: "pending"
      add :token_hash, :string
      add :accepted_at, :utc_datetime_usec
      add :revoked_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec)
    end

    create constraint(:org_links, :org_links_distinct_orgs,
             check: "provider_org_id <> consumer_org_id"
           )

    create constraint(:org_links, :org_links_valid_status,
             check: "status IN ('pending', 'active', 'revoked')"
           )

    create unique_index(:org_links, [:provider_org_id, :consumer_org_id],
             where: "status IN ('pending', 'active')",
             name: :org_links_one_open_per_pair
           )

    create unique_index(:org_links, [:token_hash],
             where: "token_hash IS NOT NULL AND status = 'pending'",
             name: :org_links_pending_token_hash_index
           )

    create index(:org_links, [:consumer_org_id])

    alter table(:node_grants) do
      add :tags, {:array, :string}, null: false, default: []
      add :link_id, references(:org_links, type: :binary_id, on_delete: :nilify_all)
    end

    create index(:node_grants, [:link_id], where: "link_id IS NOT NULL")
  end

  def down do
    drop index(:node_grants, [:link_id])

    alter table(:node_grants) do
      remove :link_id
      remove :tags
    end

    drop table(:org_links)
  end
end
