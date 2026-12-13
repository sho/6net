defmodule Sixnet.Repo.Migrations.CreateTestLedger do
  use Ecto.Migration

  # Tables for `Sixnet.LedgerFixture`, which exists only so the ledger can be
  # tested without a real aggregate. Never run outside the test environment.
  def change do
    create table(:test_counters, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :organization_id, :binary_id, null: false
      add :total, :integer, null: false, default: 0
    end

    create table(:test_counter_events, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :counter_id, :binary_id, null: false
      add :organization_id, :binary_id, null: false
      add :seq, :integer, null: false
      add :org_seq, :bigint, null: false
      add :kind, :string, null: false
      add :amount, :integer, null: false, default: 0
      add :actor_kind, :string
      add :actor_subject_id, :string
      add :actor_display, :string
      add :actor_principal, :map
      add :correlation_id, :uuid
      add :causation_id, :uuid

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create unique_index(:test_counter_events, [:counter_id, :seq])
    create unique_index(:test_counter_events, [:organization_id, :org_seq])
  end
end
