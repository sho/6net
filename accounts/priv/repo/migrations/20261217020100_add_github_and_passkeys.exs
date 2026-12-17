defmodule SixnetAccounts.Repo.Migrations.AddGithubAndPasskeys do
  use Ecto.Migration

  def change do
    alter table(:accounts) do
      # Opaque random user handle for WebAuthn discoverable credentials.
      # Empty once a deleted account has been erased.
      add :webauthn_handle, :binary
    end

    create unique_index(:accounts, [:webauthn_handle])

    execute(
      """
      UPDATE accounts
      SET webauthn_handle = sha256((gen_random_uuid()::text || ':' || id::text)::bytea)
      WHERE state = 'active' AND webauthn_handle IS NULL
      """,
      ""
    )

    create table(:github_identities, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :account_id, references(:accounts, type: :uuid), null: false
      add :github_user_id, :bigint, null: false

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create unique_index(:github_identities, [:github_user_id])
    create unique_index(:github_identities, [:account_id])

    create constraint(:github_identities, :github_user_id_positive, check: "github_user_id > 0")

    create table(:oauth_states, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :state_hash, :binary, null: false
      add :purpose, :text, null: false
      add :browser_hash, :binary, null: false
      add :account_id, references(:accounts, type: :uuid)
      add :session_id, references(:sessions, type: :uuid)
      add :return_to, :text, null: false, default: "home"
      add :pkce_verifier, :text, null: false
      add :expires_at, :utc_datetime_usec, null: false

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create unique_index(:oauth_states, [:state_hash])
    create index(:oauth_states, [:expires_at])
    create index(:oauth_states, [:account_id])

    create constraint(:oauth_states, :purpose_is_known,
             check: "purpose IN ('sign_in', 'connect')"
           )

    create constraint(:oauth_states, :connect_has_account_and_session,
             check: "purpose <> 'connect' OR (account_id IS NOT NULL AND session_id IS NOT NULL)"
           )

    create table(:passkeys, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :account_id, references(:accounts, type: :uuid), null: false
      add :credential_id, :binary, null: false
      add :public_key, :binary, null: false
      add :sign_count, :bigint, null: false, default: 0
      add :name, :text, null: false
      add :counter_failures, :integer, null: false, default: 0
      add :counter_failure_ats, {:array, :utc_datetime_usec}, null: false, default: []
      add :suspended_at, :utc_datetime_usec
      add :last_used_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:passkeys, [:credential_id])
    create index(:passkeys, [:account_id])

    create constraint(:passkeys, :sign_count_non_negative, check: "sign_count >= 0")
    create constraint(:passkeys, :counter_failures_non_negative, check: "counter_failures >= 0")

    create table(:webauthn_challenges, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :challenge, :binary, null: false
      add :purpose, :text, null: false
      add :browser_hash, :binary, null: false
      add :account_id, references(:accounts, type: :uuid)
      add :session_id, references(:sessions, type: :uuid)
      add :return_to, :text, null: false, default: "home"
      add :expires_at, :utc_datetime_usec, null: false

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create unique_index(:webauthn_challenges, [:challenge])
    create index(:webauthn_challenges, [:expires_at])

    create constraint(:webauthn_challenges, :purpose_is_known,
             check: "purpose IN ('sign_in', 'register')"
           )

    create constraint(:webauthn_challenges, :register_has_account_and_session,
             check: "purpose <> 'register' OR (account_id IS NOT NULL AND session_id IS NOT NULL)"
           )
  end
end
