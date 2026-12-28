defmodule Sixnet.Repo.Migrations.CreateNodeClaims do
  use Ecto.Migration

  # Whose a node is, once per tenant. Until now a node had one owner, in
  # `nodes.machine_id`, `user_id` or `case_runtime_id`, and so one tenant.
  #
  # The table is a projection of two new node events, so the backfill writes
  # the event as well as the row: a row with no event would be gone at the
  # first rebuild.
  def up do
    create table(:node_claims, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :node_id, references(:nodes, type: :binary_id, on_delete: :delete_all), null: false
      # Null on the platform's own nodes and on nodes whose owner was made
      # before tenants existed, as on networks and subjects.
      add :tenant_id, references(:tenants, type: :binary_id, on_delete: :restrict)
      add :name, :string, null: false
      add :machine_id, references(:subjects, type: :binary_id, on_delete: :delete_all)
      add :user_id, references(:subjects, type: :binary_id, on_delete: :delete_all)
      add :case_runtime_id, references(:subjects, type: :binary_id, on_delete: :delete_all)
      add :enrollment_id, references(:enrollments, type: :binary_id, on_delete: :nilify_all)
      add :claimed_at, :utc_datetime_usec, null: false
      add :ended_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec)
    end

    create constraint(:node_claims, :node_claims_exactly_one_owner,
             check: "num_nonnulls(machine_id, user_id, case_runtime_id) = 1"
           )

    create unique_index(:node_claims, [:node_id, :tenant_id],
             name: :node_claims_one_live_per_tenant,
             where: "ended_at IS NULL",
             nulls_distinct: false
           )

    create unique_index(:node_claims, [:enrollment_id], where: "enrollment_id IS NOT NULL")
    create index(:node_claims, [:node_id])
    create index(:node_claims, [:tenant_id])
    create index(:node_claims, [:machine_id], where: "machine_id IS NOT NULL")
    create index(:node_claims, [:user_id], where: "user_id IS NOT NULL")
    create index(:node_claims, [:case_runtime_id], where: "case_runtime_id IS NOT NULL")

    # An enrolment that attached a membership to a device names that device
    # too, so one node may now have several.
    execute "DROP INDEX enrollments_one_per_node"

    # No writer may take the sequence number the backfill is about to use.
    execute "LOCK TABLE node_events IN SHARE ROW EXCLUSIVE MODE"

    # `now() AT TIME ZONE 'UTC'`, because the columns are `timestamp without
    # time zone` and mean UTC; a bare `now()` is stored in the session's zone.

    execute """
    WITH claims AS MATERIALIZED (
      SELECT gen_random_uuid() AS id,
             nodes.id AS node_id,
             subjects.tenant_id,
             nodes.name,
             nodes.machine_id,
             nodes.user_id,
             nodes.case_runtime_id,
             enrollments.id AS enrollment_id,
             COALESCE(stream.enrolled_at, nodes.inserted_at) AS claimed_at,
             CASE WHEN nodes.status = 'revoked'
                  THEN COALESCE(stream.revoked_at, nodes.updated_at) END AS ended_at,
             COALESCE(stream.seq, 0) + 1 AS seq
      FROM nodes
      JOIN subjects
        ON subjects.id = COALESCE(nodes.machine_id, nodes.user_id, nodes.case_runtime_id)
      LEFT JOIN enrollments ON enrollments.node_id = nodes.id
      LEFT JOIN LATERAL (
        SELECT max(seq) AS seq,
               min(occurred_at) FILTER (WHERE kind = 'enrolled') AS enrolled_at,
               min(occurred_at) FILTER (WHERE kind = 'revoked') AS revoked_at
        FROM node_events WHERE node_events.node_id = nodes.id
      ) AS stream ON true
    ), events AS (
      INSERT INTO node_events
        (id, node_id, seq, kind, payload, actor_principal, actor_kind, occurred_at, inserted_at)
      SELECT gen_random_uuid(), node_id, seq, 'claimed',
             jsonb_build_object(
               'claim_id', id, 'tenant_id', tenant_id, 'name', name,
               'machine_id', machine_id, 'user_id', user_id,
               'case_runtime_id', case_runtime_id, 'enrollment_id', enrollment_id),
             '{"kind": "system", "display": "node_claims_backfill",
               "detail": {"source": "node_claims_backfill"}}'::jsonb,
             'system', claimed_at, now() AT TIME ZONE 'UTC'
      FROM claims
    )
    INSERT INTO node_claims
      (id, node_id, tenant_id, name, machine_id, user_id, case_runtime_id, enrollment_id,
       claimed_at, ended_at, inserted_at, updated_at)
    SELECT id, node_id, tenant_id, name, machine_id, user_id, case_runtime_id, enrollment_id,
           claimed_at, ended_at, now() AT TIME ZONE 'UTC', now() AT TIME ZONE 'UTC'
    FROM claims
    """
  end

  def down do
    # The old schema has one owner per node. A live node that another tenant
    # has claimed, or whose first owner let go of it, cannot be said in it, and
    # guessing would hand one tenant's device to another.
    execute """
    DO $$
    DECLARE shared bigint;
    BEGIN
      SELECT count(*) INTO shared
      FROM nodes
      WHERE status = 'active'
        AND (SELECT count(*) FROM node_claims
             WHERE node_id = nodes.id AND ended_at IS NULL) > 0
        AND NOT (
          (SELECT count(*) FROM node_claims
           WHERE node_id = nodes.id AND ended_at IS NULL) = 1
          AND EXISTS (
            SELECT 1 FROM node_claims
            WHERE node_id = nodes.id AND ended_at IS NULL
              AND COALESCE(machine_id, user_id, case_runtime_id) =
                  COALESCE(nodes.machine_id, nodes.user_id, nodes.case_runtime_id)));

      IF shared > 0 THEN
        RAISE EXCEPTION
          'cannot roll back node_claims: % active node(s) are claimed by a tenant other than, or as well as, the one that enrolled them; revoke them there first',
          shared;
      END IF;
    END $$
    """

    # Only the enrolment a node was made by may keep naming it.
    execute """
    UPDATE enrollments SET node_id = NULL
    WHERE node_id IS NOT NULL AND id IN (
      SELECT id FROM (
        SELECT enrollments.id,
               row_number() OVER (
                 PARTITION BY enrollments.node_id
                 ORDER BY node_claims.claimed_at NULLS LAST, enrollments.inserted_at,
                          enrollments.id) AS place
        FROM enrollments
        LEFT JOIN node_claims ON node_claims.enrollment_id = enrollments.id
        WHERE enrollments.node_id IS NOT NULL) AS placed
      WHERE place > 1)
    """

    execute """
    CREATE UNIQUE INDEX enrollments_one_per_node ON enrollments USING btree (node_id)
    WHERE node_id IS NOT NULL
    """

    drop table(:node_claims)

    # The ledger is append-only by trigger. These two kinds describe the table
    # dropped above and nothing else, and `up` writes them again.
    execute "ALTER TABLE node_events DISABLE TRIGGER node_events_append_only"
    execute "DELETE FROM node_events WHERE kind IN ('claimed', 'claim_ended')"
    execute "ALTER TABLE node_events ENABLE TRIGGER node_events_append_only"
  end
end
