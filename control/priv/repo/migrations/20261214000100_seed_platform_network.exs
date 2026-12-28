defmodule Sixnet.Repo.Migrations.SeedPlatformNetwork do
  use Ecto.Migration

  # The platform's own network, which holds shared infrastructure such as
  # gateways and exit nodes. Its id is fixed: `Sixnet.Overlay.Network.platform_id/0`.
  @id "00000000-0000-7000-8000-000000000000"

  # `AT TIME ZONE 'UTC'`: the columns are `timestamp without time zone` and
  # mean UTC, and a bare `now()` would be stored in the session's zone.

  def up do
    execute("""
    INSERT INTO networks (id, name, slug, inserted_at, updated_at)
    VALUES ('#{@id}', '6net', 'sixnet', now() AT TIME ZONE 'UTC', now() AT TIME ZONE 'UTC')
    ON CONFLICT DO NOTHING
    """)
  end

  def down do
    execute("DELETE FROM networks WHERE id = '#{@id}'")
  end
end
