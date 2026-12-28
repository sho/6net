defmodule Sixnet.Repo.Migrations.CreateTenantRevisions do
  @moduledoc """
  A tenant's own numbers for the documents of a device another tenant has too
  (`Sixnet.Overlay.TenantRevisions`).

  `overlay_tenant_revisions` has one row for each time a tenant's cut of a
  device's World or config changed: the number the tenant reads, the stored
  revision that change was written as, and when. `overlay_tenant_revision_marks`
  says, for a device and a document, the stored revision its rows are
  complete through.

  Two new tables and nothing else, so no existing table is locked and nothing
  waits on this. That is why neither has a foreign key: one to `nodes` or
  `tenants` takes a `SHARE ROW EXCLUSIVE` lock on that table, and every write
  to it would wait while this ran. The application deletes neither a node nor
  a tenant, and a row here for one that is gone is read by nothing.

  Nothing is filled in here: `Sixnet.Release.fill_tenant_revisions/0` does
  that, and a device nobody has filled is read from its stored revisions
  meanwhile. A release from before this neither reads nor writes either
  table.
  """

  use Ecto.Migration

  def change do
    create table(:overlay_tenant_revisions, primary_key: false) do
      add :node_id, :binary_id, null: false, primary_key: true
      add :tenant_id, :binary_id, null: false, primary_key: true
      add :document, :text, null: false, primary_key: true
      add :number, :integer, null: false, primary_key: true
      add :stored_revision, :integer, null: false
      add :at, :utc_datetime_usec, null: false
    end

    create constraint(:overlay_tenant_revisions, :overlay_tenant_revisions_document,
             check: "document IN ('world', 'config')"
           )

    create constraint(:overlay_tenant_revisions, :overlay_tenant_revisions_number_positive,
             check: "number > 0"
           )

    create table(:overlay_tenant_revision_marks, primary_key: false) do
      add :node_id, :binary_id, null: false, primary_key: true
      add :document, :text, null: false, primary_key: true
      add :through, :integer, null: false
    end

    create constraint(:overlay_tenant_revision_marks, :overlay_tenant_revision_marks_document,
             check: "document IN ('world', 'config')"
           )
  end
end
