defmodule Sixnet.Repo.Migrations.CreateNetworkTables do
  @moduledoc """
  The thirty tables of the network, as one schema.

  They were built up over many migrations before this code had its own
  repository. `priv/repo/network_tables.sql` is that result, taken with
  `pg_dump --schema-only`, with organisations pointed at `networks` and
  machines, people and runtimes pointed at `subjects`. Later changes are
  ordinary migrations; the file is not edited again.
  """

  use Ecto.Migration

  @tables ~w(
    derp_revocations egress_facts enrollment_events enrollment_material
    enrollments node_config_revisions node_events node_grant_events
    node_grant_slots node_grants node_keys node_presence node_service_events
    node_services nodes org_egress_events org_egress overlay_ca_keys
    overlay_changes overlay_head_cursors overlay_prefixes overlay_render_marks
    overlay_traffic_coverage overlay_traffic reach_grant_events reach_grants
    reach_refusal_mutes reach_refusals runtime_tokens world_revisions
  )

  def up do
    # An exclusion constraint compares ids and address ranges together.
    execute("CREATE EXTENSION IF NOT EXISTS btree_gist")

    :sixnet
    |> :code.priv_dir()
    |> Path.join("repo/network_tables.sql")
    |> File.read!()
    |> String.split(~r/;\n\n/, trim: true)
    |> Enum.each(&execute/1)
  end

  def down do
    execute("DROP TABLE #{Enum.join(@tables, ", ")} CASCADE")
    execute("DROP FUNCTION sixnet_append_only()")
  end
end
