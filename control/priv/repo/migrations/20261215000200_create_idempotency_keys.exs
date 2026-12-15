defmodule Sixnet.Repo.Migrations.CreateIdempotencyKeys do
  use Ecto.Migration

  def change do
    create table(:idempotency_keys, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :tenant_id, references(:tenants, type: :binary_id, on_delete: :delete_all), null: false
      add :key, :string, null: false
      add :fingerprint, :binary, null: false
      # Null while a call that cannot share the key's transaction is running.
      add :response_status, :integer
      # Encrypted: an enrolment's response is its join material.
      add :response_body, :binary
      add :claimed_at, :utc_datetime_usec, null: false

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:idempotency_keys, [:tenant_id, :key])
    create index(:idempotency_keys, [:inserted_at])
  end
end
