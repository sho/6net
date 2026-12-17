defmodule SixnetAccounts.Repo.Migrations.CreateInvitesAndDeviceAddresses do
  use Ecto.Migration

  def change do
    # Why an account is closing or closed. A deleted one is erased once its
    # person is gone from the control API; a disabled one keeps its address,
    # so that it cannot sign up again.
    alter table(:accounts) do
      add :close_reason, :text
    end

    create constraint(:accounts, :close_reason_is_known,
             check: "close_reason IS NULL OR close_reason IN ('deleted', 'disabled')"
           )

    create table(:invites, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :org_id, references(:orgs, type: :uuid), null: false
      add :invited_by, references(:accounts, type: :uuid), null: false
      # Canonical. Empty for a link that anybody signed in may accept.
      add :email, :text
      add :token_hash, :binary, null: false
      add :expires_at, :utc_datetime_usec, null: false
      add :accepted_by, references(:accounts, type: :uuid)
      add :accepted_at, :utc_datetime_usec
      add :revoked_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create unique_index(:invites, [:token_hash])
    create index(:invites, [:org_id])
    create index(:invites, [:expires_at])

    # One row for each place a device has: its address in one organisation, as
    # the control API last listed it.
    create table(:device_addresses, primary_key: false) do
      add :node_id, references(:devices, column: :node_id, type: :uuid), null: false
      add :org_id, references(:orgs, type: :uuid), null: false
      add :address, :text, null: false

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:device_addresses, [:node_id, :org_id])
    create index(:device_addresses, [:org_id])

    # The one reader of the control API's events holds this lease.
    alter table(:control_state) do
      add :consumer_token, :uuid
      add :consumer_expires_at, :utc_datetime_usec
    end
  end
end
