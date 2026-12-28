defmodule Sixnet.SessionTimeZoneTest do
  @moduledoc """
  A stored time is UTC whatever the session's time zone is.

  Every time column is `timestamp without time zone` and means UTC. Four are
  stamped by a column default, and a default of bare `now()` stores the
  session's local time, which then compares wrongly with every UTC value by
  the zone's offset. The database these tests usually run on is in UTC and
  would hide that, so each test here puts its own session in another zone
  with `SET LOCAL`, east of UTC and west of it, since the two fail in opposite
  directions.

  The last two tests are about the guards themselves: that no default in the
  schema reads the clock without saying UTC, and that a connection of this
  application's is in UTC even where the database's own setting is not.
  """

  use Sixnet.DataCase, async: false

  import Ecto.Query
  import Sixnet.OverlayFixtures

  alias Sixnet.Overlay.Capver
  alias Sixnet.Overlay.Health
  alias Sixnet.Overlay.NodePresence
  alias Sixnet.Overlay.Render.Store

  # Seven hours ahead of UTC and eight behind, neither with a half hour.
  @zones ["Asia/Bangkok", "America/Los_Angeles"]

  # The four columns a default stamps.
  @stamped [
    {"node_config_revisions", "at"},
    {"node_grant_slots", "inserted_at"},
    {"overlay_changes", "at"},
    {"world_revisions", "at"}
  ]

  setup do
    scope = overlay_scope_fixture()
    {node, grant} = machine_node_fixture(scope)
    %{scope: scope, node: node, grant: grant}
  end

  # For the rest of the test's transaction, which is the whole test.
  defp in_zone(zone) do
    Repo.query!("SET LOCAL timezone TO '#{zone}'")
    assert %{rows: [[^zone]]} = Repo.query!("SHOW timezone")
    :ok
  end

  defp near_now?(%DateTime{} = at), do: abs(DateTime.diff(at, DateTime.utc_now(), :second)) < 120

  defp near_now?(%NaiveDateTime{} = at), do: at |> DateTime.from_naive!("Etc/UTC") |> near_now?()

  defp from_now(seconds), do: DateTime.add(DateTime.utc_now(), seconds, :second)

  describe "a time a column default stamps" do
    for zone <- @zones do
      test "is UTC in a session in #{zone}", ctx do
        in_zone(unquote(zone))

        {:ok, {world, change}} = Store.put_world(Repo, ctx.node.id, 1, %{"v" => 1})
        {:ok, config} = Store.put_config(Repo, ctx.node.id, 1, %{"v" => 1})

        assert near_now?(world.at)
        assert near_now?(change.at)
        assert near_now?(config.at)

        # Ecto writes this one itself. The default is what a row inserted by
        # hand is given.
        %{rows: [[slot]]} =
          Repo.query!(
            """
            INSERT INTO node_grant_slots (organization_id, host_index, node_id)
            VALUES ($1, 65000, $2)
            RETURNING inserted_at
            """,
            [Ecto.UUID.dump!(ctx.grant.organization_id), Ecto.UUID.dump!(ctx.node.id)]
          )

        assert near_now?(slot)
      end
    end
  end

  describe "a cutoff" do
    for zone <- @zones do
      test "compacts the changes older than it, in a session in #{zone}", ctx do
        in_zone(unquote(zone))
        for revision <- 1..3, do: Store.put_world(Repo, ctx.node.id, 1, %{"v" => revision})

        # Written a moment ago: not older than a minute ago, older than a
        # minute from now. The node's latest is kept either way.
        assert {:ok, 0} = Store.compact_changes(Repo, from_now(-60))
        assert {:ok, 2} = Store.compact_changes(Repo, from_now(60))
      end

      test "prunes the revisions older than it, in a session in #{zone}", ctx do
        in_zone(unquote(zone))

        for revision <- 1..3 do
          {:ok, _world} = Store.put_world(Repo, ctx.node.id, 1, %{"v" => revision})
          {:ok, _config} = Store.put_config(Repo, ctx.node.id, 1, %{"v" => revision})
        end

        assert {:ok, %{world_revisions: 0, node_config_revisions: 0}} =
                 Store.prune_revisions(Repo, from_now(-60))

        assert {:ok, %{world_revisions: 2, node_config_revisions: 2}} =
                 Store.prune_revisions(Repo, from_now(60))
      end

      test "a config is stale for a node last heard before it, and not after, in #{zone}", ctx do
        in_zone(unquote(zone))
        Req.Test.stub(Sixnet.Overlay.Head.Client, &Req.Test.json(&1, %{"status" => "ok"}))
        :ok = presence_fixture(ctx.node, %{capver: Capver.floor()})
        {:ok, _config} = Store.put_config(Repo, ctx.node.id, 1, %{"grants" => []})

        stale? = fn ->
          report = Health.report(network_of(ctx.scope))
          Enum.any?(report.stale_config_revisions, &(&1.node_id == ctx.node.id))
        end

        heard = fn at ->
          {1, _} =
            Repo.update_all(
              from(presence in NodePresence, where: presence.node_id == ^ctx.node.id),
              set: [last_seen_at: at]
            )
        end

        heard.(from_now(-3_600))
        assert stale?.()

        heard.(from_now(3_600))
        refute stale?.()
      end
    end
  end

  describe "the schema" do
    test "has no default that reads the clock without saying UTC" do
      %{rows: rows} =
        Repo.query!("""
        SELECT table_name, column_name, column_default
          FROM information_schema.columns
         WHERE table_schema = 'public'
           AND column_default ~* '(now|clock_timestamp|statement_timestamp|transaction_timestamp|timeofday)\\(|current_timestamp|current_date|current_time|localtimestamp|localtime'
         ORDER BY table_name, column_name
        """)

      clocked = for [table, column, default] <- rows, do: {{table, column}, default}

      # The four this schema stamps are among them, so the query is not empty
      # by mistake.
      for column <- @stamped, do: assert(List.keymember?(clocked, column, 0))

      local =
        for {column, default} <- clocked,
            not (default =~ ~r/AT TIME ZONE 'UTC'|timezone\('UTC'/i),
            do: {column, default}

      assert local == []
    end
  end

  describe "a connection of the repository's" do
    test "is in UTC where the database's own setting is another zone" do
      assert Repo.config()[:parameters][:timezone] == "Etc/UTC"

      %{rows: [[database]]} = Repo.query!("SELECT current_database()")
      admin = connection(:admin, [])

      # What the database is set to now, to put back: nothing, or a zone.
      %{rows: was} =
        Postgrex.query!(
          admin,
          """
          SELECT setting FROM pg_db_role_setting, unnest(setconfig) AS setting
           WHERE setdatabase = (SELECT oid FROM pg_database WHERE datname = current_database())
             AND setrole = 0 AND setting ILIKE 'timezone=%'
          """,
          []
        )

      on_exit(fn ->
        {:ok, restore} = Postgrex.start_link(options([]))

        case was do
          [] ->
            Postgrex.query!(restore, ~s(ALTER DATABASE "#{database}" RESET timezone), [])

          [["TimeZone=" <> zone]] ->
            Postgrex.query!(
              restore,
              ~s(ALTER DATABASE "#{database}" SET timezone TO '#{zone}'),
              []
            )
        end

        GenServer.stop(restore)
      end)

      Postgrex.query!(admin, ~s(ALTER DATABASE "#{database}" SET timezone TO 'Asia/Bangkok'), [])

      # A new session with no parameter of its own takes the database's zone,
      # and one opened as the repository opens them does not.
      assert %{rows: [["Asia/Bangkok"]]} =
               Postgrex.query!(connection(:bare, parameters: []), "SHOW timezone", [])

      assert %{rows: [["Etc/UTC"]]} =
               Postgrex.query!(connection(:ours, []), "SHOW timezone", [])
    end
  end

  defp options(overrides) do
    Repo.config()
    |> Keyword.drop([:pool, :name, :telemetry_prefix])
    |> Keyword.merge(overrides)
    |> Keyword.put(:pool_size, 1)
  end

  defp connection(id, overrides),
    do: start_supervised!(Supervisor.child_spec({Postgrex, options(overrides)}, id: id))
end
