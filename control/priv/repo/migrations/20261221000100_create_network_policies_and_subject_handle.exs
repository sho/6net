defmodule Sixnet.Repo.Migrations.CreateNetworkPoliciesAndSubjectHandle do
  use Ecto.Migration

  def up do
    alter table(:subjects) do
      add :handle, :string
    end

    execute """
    CREATE UNIQUE INDEX subjects_tenant_handle_live_index
    ON public.subjects (tenant_id, lower(handle))
    WHERE handle IS NOT NULL AND removed_at IS NULL
    """

    create table(:network_policies, primary_key: false) do
      add :id, :binary_id, primary_key: true, default: fragment("uuidv7()")

      add :organization_id, references(:networks, type: :binary_id, on_delete: :delete_all),
        null: false

      add :raw_policy, :text
      add :parsed_policy, :map
      add :etag, :string, null: false, default: "empty"
      add :revision, :integer, null: false, default: 0

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:network_policies, [:organization_id])

    create table(:network_policy_events, primary_key: false) do
      add :id, :binary_id, primary_key: true, default: fragment("uuidv7()")

      add :organization_id, references(:networks, type: :binary_id, on_delete: :delete_all),
        null: false

      add :seq, :integer, null: false
      add :org_seq, :bigint, null: false
      add :kind, :string, null: false
      add :payload, :map, null: false, default: %{}

      add :actor_principal, :map
      add :actor_kind, :string
      add :actor_subject_id, :string

      add :correlation_id, :binary_id
      add :causation_id, :binary_id

      add :occurred_at, :utc_datetime_usec, null: false

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create unique_index(:network_policy_events, [:organization_id, :seq])
    create unique_index(:network_policy_events, [:organization_id, :org_seq])
    create index(:network_policy_events, [:inserted_at])

    execute """
    CREATE TRIGGER network_policy_events_append_only
    BEFORE DELETE OR UPDATE ON public.network_policy_events
    FOR EACH ROW WHEN ((pg_trigger_depth() = 0))
    EXECUTE FUNCTION public.sixnet_append_only()
    """
  end

  def down do
    execute "DROP TRIGGER IF EXISTS network_policy_events_append_only ON public.network_policy_events"
    drop table(:network_policy_events)
    drop table(:network_policies)
    execute "DROP INDEX IF EXISTS subjects_tenant_handle_live_index"

    alter table(:subjects) do
      remove :handle
    end
  end
end
