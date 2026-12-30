defmodule Sixnet.Repo.Migrations.CreatePlaceDecisions do
  @moduledoc """
  Who decided what about people's devices in a network
  (`Sixnet.Overlay.PlaceDecision`): one row for each decision, never changed.

  A new table, empty, that no release from before this one reads or writes.
  Making it takes a lock on `networks`, `nodes` and `node_claims` for an instant,
  for the three keys.

  Going down is refused while there is a row: with the table gone, nothing says
  who let a device in or took it out while its person kept it out, or who had the
  network stop asking for approval. It goes down before the migration that made
  `node_claims` does.
  """

  use Ecto.Migration

  def up do
    create table(:place_decisions, primary_key: false) do
      add :id, :binary_id, primary_key: true, default: fragment("uuidv7()")

      add :organization_id, references(:networks, type: :binary_id, on_delete: :delete_all),
        null: false

      add :node_id, references(:nodes, type: :binary_id, on_delete: :delete_all)
      add :claim_id, references(:node_claims, type: :binary_id, on_delete: :delete_all)
      add :kind, :string, null: false
      add :actor_principal, :map, null: false
      add :actor_kind, :string, null: false
      add :actor_subject_id, :string
      add :correlation_id, :binary_id
      add :causation_id, :binary_id
      add :occurred_at, :utc_datetime_usec, null: false
    end

    create index(:place_decisions, [:organization_id, :occurred_at])

    # A decision about a device names it, and one about the network names none.
    create constraint(:place_decisions, :place_decisions_kind,
             check: """
             CASE WHEN kind IN ('let_in', 'taken_out')
                  THEN node_id IS NOT NULL AND claim_id IS NOT NULL
                  ELSE kind IN ('approval_on', 'approval_off')
                       AND node_id IS NULL AND claim_id IS NULL
             END
             """
           )

    execute """
    CREATE TRIGGER place_decisions_append_only
    BEFORE DELETE OR UPDATE ON place_decisions
    FOR EACH ROW WHEN ((pg_trigger_depth() = 0))
    EXECUTE FUNCTION sixnet_append_only()
    """
  end

  def down do
    # No row may come between the count and the drop.
    execute "LOCK TABLE place_decisions IN ACCESS EXCLUSIVE MODE"

    execute """
    DO $$
    DECLARE made bigint;
    BEGIN
      SELECT count(*) INTO made FROM place_decisions;

      IF made > 0 THEN
        RAISE EXCEPTION
          'cannot roll back place_decisions: % row(s), each who decided something about a network''s devices, would be lost; leave this migration in place',
          made;
      END IF;
    END $$
    """

    drop table(:place_decisions)
  end
end
