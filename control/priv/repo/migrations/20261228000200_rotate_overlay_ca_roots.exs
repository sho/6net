defmodule Sixnet.Repo.Migrations.RotateOverlayCaRoots do
  use Ecto.Migration

  # Lets `overlay_ca_keys` hold a second root beside the one in use, so the
  # root can be replaced without re-enrolling the fleet
  # (`Sixnet.Overlay.CARotation`).
  #
  # An installation has one root when this runs, and it is left exactly as it
  # was: `state` defaults to `issuing`, which is what a row written before
  # there were states means. So this needs no operator step, and the document a
  # node is given does not change.
  def up do
    alter table(:overlay_ca_keys) do
      # The default is for a writer that knows nothing of states: the import
      # from Gentility, and the release before this one if the service is
      # rolled back onto this schema. Both write the one root an installation
      # has, and that root issues. The partial unique index below is what
      # refuses a second.
      add :state, :string, null: false, default: "issuing"
      add :activated_at, :utc_datetime_usec
      add :last_issued_at, :utc_datetime_usec
    end

    # A retired root keeps its certificate and loses its key.
    execute "ALTER TABLE overlay_ca_keys ALTER COLUMN encrypted_private_key DROP NOT NULL"

    # Nothing has ever written `retired_at`, so there should be no such row.
    # One made by hand is a retired root, and is recorded the way one is now.
    execute """
    UPDATE overlay_ca_keys SET state = 'retired', encrypted_private_key = NULL
    WHERE retired_at IS NOT NULL
    """

    create constraint(:overlay_ca_keys, :overlay_ca_keys_state,
             check: "state IN ('staged', 'issuing', 'superseded', 'retired')"
           )

    create constraint(:overlay_ca_keys, :overlay_ca_keys_retired_has_no_key,
             check:
               "(state = 'retired') = (retired_at IS NOT NULL) AND " <>
                 "(state = 'retired') = (encrypted_private_key IS NULL)"
           )

    # One root issues. The name is kept because the release before this one
    # names it in a changeset, and may be run against this schema.
    execute "DROP INDEX overlay_ca_keys_label_index"

    execute """
    CREATE UNIQUE INDEX overlay_ca_keys_label_index ON overlay_ca_keys USING btree (label)
    WHERE state = 'issuing'
    """

    # The roots each node last said it verifies the gateway against
    # (`Sixnet.Overlay.TrustReport`).
    create table(:node_trust_reports, primary_key: false) do
      add :node_id, references(:nodes, type: :binary_id, on_delete: :delete_all),
        primary_key: true

      add :roots, {:array, :string}, null: false
      # The revision of the config document the node says those roots are
      # from, when it named one this service holds for it.
      add :revision, :bigint
      add :at, :utc_datetime_usec, null: false
    end

    # The nodes an operator has accepted as never going to say whether they
    # dropped a retired root, and why (`Sixnet.Overlay.CAAcceptance`). `root`
    # is the SHA-256 of the root's certificate, which is how a root is named.
    create table(:overlay_ca_acceptances, primary_key: false) do
      add :root, :string, primary_key: true

      add :node_id, references(:nodes, type: :binary_id, on_delete: :delete_all),
        primary_key: true

      add :reason, :text, null: false
      add :at, :utc_datetime_usec, null: false
    end
  end

  # The schema before this one holds one live root, and a key on every row.
  def down do
    execute """
    DO $$
    DECLARE live bigint;
    BEGIN
      SELECT count(*) INTO live FROM overlay_ca_keys WHERE state <> 'retired';

      IF live > 1 THEN
        RAISE EXCEPTION
          'cannot roll back: % certificate authority roots are live, and nodes trust each of them; finish the rotation or abandon it with Sixnet.Release.ca_retire first',
          live;
      END IF;
    END $$
    """

    # A retired root has no key, which that schema cannot hold. No node trusts
    # one and nothing reads one, so only the record that it existed goes.
    execute "DELETE FROM overlay_ca_keys WHERE state = 'retired'"

    drop table(:overlay_ca_acceptances)
    drop table(:node_trust_reports)

    execute "DROP INDEX overlay_ca_keys_label_index"

    execute """
    CREATE UNIQUE INDEX overlay_ca_keys_label_index ON overlay_ca_keys USING btree (label)
    WHERE retired_at IS NULL
    """

    drop constraint(:overlay_ca_keys, :overlay_ca_keys_retired_has_no_key)
    drop constraint(:overlay_ca_keys, :overlay_ca_keys_state)

    execute "ALTER TABLE overlay_ca_keys ALTER COLUMN encrypted_private_key SET NOT NULL"

    alter table(:overlay_ca_keys) do
      remove :last_issued_at
      remove :activated_at
      remove :state
    end
  end
end
