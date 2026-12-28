defmodule Sixnet.Repo.Migrations.AddServiceKindAnswers do
  @moduledoc """
  A service of a kind the control plane does not define carries that kind's
  answers itself, and a tenant's own kinds have a table
  (`Sixnet.Overlay.Kinds`, `Sixnet.Overlay.ServiceKind`).

  `node_services.reach` and `node_services.carry` are who reaches the service
  and what its node may do with it, as the `declared` event that named its
  kind said. Both are null for a service of one of the nine kinds the control
  plane defines, whose answers are in the code, which is every service there is
  when this runs. They are projections of events, and nothing is filled in
  here: a stream written before this folds to null in each.

  Neither has a check on its words, for the reason `kind` has none: a later
  release may write a word this one does not know, and the row must still be
  written. A word that is not known here is read as the closed answer.

  `service_kinds` is a tenant's definitions: a name, the two answers, the
  kind's one port where it has one, and when it was retired. A definition is
  never changed, so there is no column for a version. It has no foreign key to
  `tenants`, which would lock that table while this ran; the application
  deletes no tenant.

  Adding two nullable columns rewrites nothing and holds its lock for an
  instant. A release from before this reads neither column nor the table.
  """

  use Ecto.Migration

  def change do
    alter table(:node_services) do
      add :reach, :text
      add :carry, :text
    end

    create table(:service_kinds, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :tenant_id, :binary_id, null: false
      add :name, :text, null: false
      add :reach, :text, null: false
      add :carry, :text, null: false
      add :port, :integer
      add :retired_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec)
    end

    # One definition of a name in a tenant, retired or not: a retired name is
    # not defined again with other answers under services that copied the
    # first ones.
    create unique_index(:service_kinds, [:tenant_id, :name])

    create constraint(:service_kinds, :service_kinds_name_form,
             check: "name ~ '^[a-z][a-z0-9_]{0,31}$'"
           )

    create constraint(:service_kinds, :service_kinds_reach,
             check: "reach IN ('open', 'owner', 'gateway')"
           )

    create constraint(:service_kinds, :service_kinds_carry, check: "carry IN ('none', 'socket')")

    # A port handed to a local socket is the gateway's alone, for now.
    create constraint(:service_kinds, :service_kinds_socket_is_the_gateways,
             check: "carry = 'none' OR reach = 'gateway'"
           )

    create constraint(:service_kinds, :service_kinds_port_range,
             check: "port IS NULL OR (port >= 1 AND port <= 65535)"
           )
  end
end
