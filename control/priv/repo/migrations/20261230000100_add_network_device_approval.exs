defmodule Sixnet.Repo.Migrations.AddNetworkDeviceApproval do
  @moduledoc """
  Whether a network asks for approval before a person's device has a place in it
  (`Sixnet.Overlay.DeviceApproval`). False for every network there is and for
  every new one, which is how each was before.

  A column with a constant default rewrites no row, and its lock is held for an
  instant. A release from before this neither reads nor writes the column, and
  the networks it makes have the default.
  """

  use Ecto.Migration

  def change do
    alter table(:networks) do
      add :device_approval, :boolean, null: false, default: false
    end
  end
end
