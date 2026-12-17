defmodule SixnetAccounts.Repo.Migrations.CreateCliLogin do
  use Ecto.Migration

  def change do
    # While join material from an ended CLI token may still work, the account
    # cannot enrol, and a device that registered in the window is removed.
    alter table(:accounts) do
      add :enrolment_hold_from, :utc_datetime_usec
      add :enrolment_hold_until, :utc_datetime_usec
    end

    # One `6net login`, from the CLI's first call to its token (RFC 8628).
    create table(:device_authorizations, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :device_code_hash, :binary, null: false
      # Eight letters of `BCDFGHJKLMNPQRSTVWXZ`, kept without the hyphen.
      add :user_code, :text, null: false
      add :client_id, :text, null: false
      add :device_label, :text, null: false
      # The device it says it is, when it has joined before.
      add :node_id, :uuid
      add :ip, :text
      add :state, :text, null: false, default: "pending"
      # Recorded when somebody signed in enters the code.
      add :account_id, references(:accounts, type: :uuid)
      add :expires_at, :utc_datetime_usec, null: false
      add :interval, :integer, null: false, default: 5
      add :last_polled_at, :utc_datetime_usec
      add :decided_at, :utc_datetime_usec
      # Set once it has expired, which frees its code.
      add :swept_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create unique_index(:device_authorizations, [:device_code_hash])
    create index(:device_authorizations, [:account_id])
    create index(:device_authorizations, [:expires_at])

    create unique_index(:device_authorizations, [:user_code],
             where: "state IN ('pending', 'approved') AND swept_at IS NULL",
             name: :device_authorizations_one_open_for_each_code
           )

    create constraint(:device_authorizations, :state_is_known,
             check: "state IN ('pending', 'approved', 'denied', 'consumed')"
           )

    create constraint(:device_authorizations, :user_code_is_eight_consonants,
             check: "user_code ~ '^[BCDFGHJKLMNPQRSTVWXZ]{8}$'"
           )

    create constraint(:device_authorizations, :decided_has_account,
             check: "state = 'pending' OR account_id IS NOT NULL"
           )

    # A CLI login's token: `6nc_` and 32 random bytes, kept only as a hash.
    create table(:cli_tokens, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :account_id, references(:accounts, type: :uuid), null: false
      add :token_hash, :binary, null: false
      add :authorization_id, references(:device_authorizations, type: :uuid), null: false
      add :device_label, :text, null: false
      # Set once, to the device it enrolled or the one it logged in again on.
      add :node_id, :uuid
      add :last_used_at, :utc_datetime_usec
      add :revoked_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create unique_index(:cli_tokens, [:token_hash])
    # One login can never give two tokens.
    create unique_index(:cli_tokens, [:authorization_id])
    create index(:cli_tokens, [:account_id])

    # A device is bound to one token that has not been ended.
    create unique_index(:cli_tokens, [:node_id],
             where: "node_id IS NOT NULL AND revoked_at IS NULL",
             name: :cli_tokens_one_unrevoked_for_each_device
           )

    # Each try at enrolling, without its join material.
    create table(:enrolments, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :account_id, references(:accounts, type: :uuid), null: false
      add :cli_token_id, references(:cli_tokens, type: :uuid), null: false
      # The CLI's Idempotency-Key, and which try of this token's it is.
      add :key, :text, null: false
      add :attempt, :integer, null: false
      add :label, :text, null: false
      add :started_at, :utc_datetime_usec, null: false
      # When the control API's key stops working, once one was minted.
      add :minted_at, :utc_datetime_usec
      add :expires_at, :utc_datetime_usec
    end

    create unique_index(:enrolments, [:cli_token_id, :key])
    create unique_index(:enrolments, [:cli_token_id, :attempt])
    create index(:enrolments, [:account_id, :started_at])
  end
end
