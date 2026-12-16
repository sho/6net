defmodule SixnetAccounts.Repo.Migrations.CreateAccounts do
  use Ecto.Migration

  def change do
    create table(:accounts, primary_key: false) do
      add :id, :uuid, primary_key: true
      # Canonical. Empty once a deleted account has been erased.
      add :email, :text
      add :label, :text
      add :state, :text, null: false, default: "active"
      add :closed_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:accounts, [:email])

    create constraint(:accounts, :state_is_known,
             check: "state IN ('active', 'closing', 'closed')"
           )

    create constraint(:accounts, :active_has_email,
             check: "state <> 'active' OR email IS NOT NULL"
           )

    create table(:email_tokens, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :email, :text, null: false
      add :token_hash, :binary, null: false
      add :return_to, :text, null: false
      add :ip, :text
      add :expires_at, :utc_datetime_usec, null: false
      add :used_at, :utc_datetime_usec
      add :cancelled_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create unique_index(:email_tokens, [:token_hash])
    create index(:email_tokens, [:expires_at])

    create unique_index(:email_tokens, [:email],
             where: "used_at IS NULL AND cancelled_at IS NULL",
             name: :email_tokens_one_open_for_each_address
           )

    create table(:sessions, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :account_id, references(:accounts, type: :uuid), null: false
      add :token_hash, :binary, null: false
      add :method, :text, null: false
      add :authenticated_at, :utc_datetime_usec, null: false
      add :last_used_at, :utc_datetime_usec, null: false
      add :expires_at, :utc_datetime_usec, null: false
      add :revoked_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create unique_index(:sessions, [:token_hash])
    create index(:sessions, [:account_id])
    create index(:sessions, [:expires_at])

    # One row for each thing that counts against a limit, kept for as long as
    # the limit looks back.
    create table(:rate_hits) do
      add :limit, :text, null: false
      add :subject, :text, null: false
      add :at, :utc_datetime_usec, null: false
    end

    create index(:rate_hits, [:limit, :subject, :at])
    create index(:rate_hits, [:at])
  end
end
