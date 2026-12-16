defmodule SixnetAccounts.Repo.Migrations.CreateControlCommands do
  use Ecto.Migration

  def change do
    # One row: who the control API is to us, and whether we are talking to it.
    create table(:control_state, primary_key: false) do
      add :id, :integer, primary_key: true
      add :tenant_id, :uuid
      add :cursor, :bigint, null: false, default: 0
      # The event at the cursor, kept whole.
      add :anchor, :map
      add :paused_at, :utc_datetime_usec
      add :paused_reason, :text

      timestamps(type: :utc_datetime_usec)
    end

    create constraint(:control_state, :one_row, check: "id = 1")

    create table(:control_lanes, primary_key: false) do
      # An org's id, or an account's for the removal of its person.
      add :lane, :uuid, primary_key: true
      add :next_seq, :bigint, null: false, default: 1
      add :lease_token, :uuid
      add :lease_expires_at, :utc_datetime_usec
      add :stopped_at, :utc_datetime_usec
      add :stopped_reason, :text
    end

    create table(:control_commands, primary_key: false) do
      add :id, :uuid, primary_key: true

      add :lane, references(:control_lanes, column: :lane, type: :uuid), null: false
      add :seq, :bigint, null: false
      add :kind, :text, null: false
      add :org_id, references(:orgs, type: :uuid)
      add :account_id, references(:accounts, type: :uuid)
      add :actor, :map
      add :body, :map, null: false

      add :state, :text, null: false, default: "queued"
      add :key_epoch, :integer, null: false, default: 0
      # Written by an operator's reconciliation, after which "not found" is
      # what a removal expects.
      add :reconciling, :boolean, null: false, default: false
      # An earlier try may have taken effect without our hearing of it.
      add :lost_answer, :boolean, null: false, default: false
      add :attempts, :integer, null: false, default: 0
      add :next_attempt_at, :utc_datetime_usec
      add :first_sent_at, :utc_datetime_usec
      add :last_sent_at, :utc_datetime_usec
      add :last_ended_at, :utc_datetime_usec
      add :last_answer, :map
      add :delivered_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec)
    end

    create constraint(:control_commands, :state_is_known,
             check:
               "state IN ('queued', 'unanswered', 'waiting', 'delivered', 'refused', 'cancelled')"
           )

    # One that is replaced keeps its row, and its replacement takes its place.
    create unique_index(:control_commands, [:lane, :seq], where: "state <> 'cancelled'")
    create index(:control_commands, [:account_id])
    create index(:control_commands, [:org_id])

    create index(:control_commands, [:lane, :seq],
             where: "state IN ('queued', 'unanswered', 'waiting')",
             name: :control_commands_unfinished
           )
  end
end
