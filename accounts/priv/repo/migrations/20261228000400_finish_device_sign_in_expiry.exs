defmodule SixnetAccounts.Repo.Migrations.FinishDeviceSignInExpiry do
  @moduledoc """
  The two parts of `AddDeviceSignInExpiry` that read every device, done so
  that devices can be read and written all the while.

    * The check on `sign_in_expiry_send` is validated. That reads the rows
      under a lock that lets reads and writes through.
    * The index the worker reads each minute is built `CONCURRENTLY`.

  Neither can be done inside the transaction a migration is usually given: an
  index cannot be built concurrently in one, and that build waits for every
  transaction older than itself, the one holding the migration lock included.
  So this runs outside a transaction and without the lock. It can be run
  again after it fails part way: a constraint that is valid is left as it is,
  and an index a failed build left behind is dropped before the next.
  """

  use Ecto.Migration

  @disable_ddl_transaction true
  @disable_migration_lock true

  @index :devices_sign_in_expiry_unsent_index

  def up do
    execute "ALTER TABLE devices VALIDATE CONSTRAINT sign_in_expiry_send_is_known"

    # What the worker reads each minute: the ones it has not tried longest.
    drop_if_exists index(:devices, [:updated_at], name: @index, concurrently: true)

    create index(:devices, [:updated_at],
             where: "sign_in_expiry_send IS NOT NULL AND removed_at IS NULL",
             name: @index,
             concurrently: true
           )
  end

  def down do
    drop_if_exists index(:devices, [:updated_at], name: @index, concurrently: true)
  end
end
