defmodule Sixnet.MigrationLocksTest do
  @moduledoc """
  The release's two commands that migrate, on a database of this test's own,
  while another connection holds a lock.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Ecto.Adapters.Postgres
  alias Sixnet.MigrationLocks
  alias Sixnet.Release

  defmodule Repo do
    use Ecto.Repo, otp_app: :sixnet, adapter: Ecto.Adapters.Postgres
  end

  @stamps 20_261_229_000_120
  @approval 20_261_230_000_100
  @decisions 20_261_230_000_400
  @last 20_261_231_000_100

  setup_all do
    ours = Sixnet.Repo.config()

    settings =
      ours
      |> Keyword.take([:username, :password, :hostname, :port])
      |> Keyword.merge(database: ours[:database] <> "_locks", priv: "priv/repo", log: false)

    Application.put_env(:sixnet, Repo, settings)
    _ = Postgres.storage_down(settings)
    :ok = Postgres.storage_up(settings)

    on_exit(fn ->
      Application.delete_env(:sixnet, Repo)
      :ok = Postgres.storage_down(settings)
    end)

    %{settings: settings}
  end

  setup %{settings: settings} do
    repos = Application.fetch_env!(:sixnet, :ecto_repos)
    Application.put_env(:sixnet, :ecto_repos, [Repo])
    on_exit(fn -> Application.put_env(:sixnet, :ecto_repos, repos) end)

    # Each run loads the migrations again.
    Code.put_compiler_option(:ignore_module_conflict, true)
    on_exit(fn -> Code.put_compiler_option(:ignore_module_conflict, false) end)

    conn = start_supervised!({Postgrex, settings})
    assert [{:ok, _, _}] = Release.migrate()
    %{conn: conn}
  end

  # What `command` says as it gives up, with the lock `lock` names held meanwhile.
  defp gives_up!(conn, lock, command) do
    {:ok, said} =
      Postgrex.transaction(conn, fn conn ->
        Postgrex.query!(conn, "LOCK TABLE #{lock} MODE", [])

        capture_io(:stderr, fn ->
          assert catch_exit(command.()) == {:shutdown, 75}
        end)
      end)

    assert said =~ MigrationLocks.look()
    said
  end

  defp done(conn) do
    %{rows: rows} = Postgrex.query!(conn, "SELECT max(version) FROM schema_migrations", [])
    rows |> hd() |> hd()
  end

  test "migrate/0 gives up on a lock, names the migration, and goes on from there", ctx do
    {:ok, _, _} = Release.rollback(Repo, @approval)

    said = gives_up!(ctx.conn, "networks IN ACCESS SHARE", &Release.migrate/0)

    assert said =~
             "Migration #{@approval} (add_network_device_approval) waited 2 seconds for a " <>
               "lock that another transaction holds, and it gave up."

    assert said =~ "Do not start the new version"
    assert done(ctx.conn) < @approval

    assert [{:ok, _, _}] = Release.migrate()
    assert done(ctx.conn) == @last
  end

  test "rollback/2 does the same, the other way", ctx do
    back = fn -> Release.rollback(Repo, @approval) end

    said = gives_up!(ctx.conn, "networks IN ACCESS SHARE", back)

    assert said =~ "Migration #{@decisions} (create_place_decisions) waited"
    assert said =~ "What was taken back before stays so"
    assert done(ctx.conn) == @decisions

    {:ok, _, _} = back.()
    assert done(ctx.conn) < @approval
  end

  test "a second run at once says that it is the other run it waited for", ctx do
    lock = "schema_migrations IN SHARE UPDATE EXCLUSIVE"
    said = gives_up!(ctx.conn, lock, &Release.migrate/0)
    assert said =~ "Another run of the migrations held their lock for 2 seconds"
  end

  test "the check after the last migration gives up with the same status", ctx do
    said = gives_up!(ctx.conn, "service_kinds IN ACCESS EXCLUSIVE", &Release.migrate/0)
    assert said =~ "The check that follows the migrations waited 2 seconds"
    assert [{:ok, _, _}] = Release.migrate()
  end

  test "a run that gives up says so where the next run has the migrations' lock by then", ctx do
    {:ok, _, _} = Release.rollback(Repo, @approval)
    other = start_supervised!({Postgrex, ctx.settings}, id: :other)

    # It queues behind the first run for the lock, and has it once that gives up.
    next = fn ->
      Postgrex.transaction(other, fn conn ->
        waits_for_networks!(conn, 250)
        Postgrex.query!(conn, "LOCK TABLE schema_migrations IN SHARE UPDATE EXCLUSIVE MODE", [])
        Process.sleep(3_000)
      end)
    end

    task = Task.async(next)
    said = gives_up!(ctx.conn, "networks IN ACCESS SHARE", &Release.migrate/0)
    assert said =~ "Migration #{@approval} (add_network_device_approval) waited"
    assert {:ok, _} = Task.await(task)
    assert [{:ok, _, _}] = Release.migrate()
  end

  defp waits_for_networks!(conn, tries) when tries > 0 do
    waiting = "SELECT 1 FROM pg_locks WHERE NOT granted AND relation = 'networks'::regclass"

    if Postgrex.query!(conn, waiting, []).num_rows == 0 do
      Process.sleep(20)
      waits_for_networks!(conn, tries - 1)
    end
  end

  defp waits_for_networks!(_conn, 0), do: flunk("nothing waits for the table")

  test "a rollback does not name a migration that a later version made", ctx do
    later = 20_990_101_000_100
    record = "INSERT INTO schema_migrations VALUES ($1, now())"
    Postgrex.query!(ctx.conn, record, [later])

    said =
      gives_up!(ctx.conn, "networks IN ACCESS SHARE", fn ->
        Release.rollback(Repo, @approval)
      end)

    assert said =~ "Migration #{@decisions} (create_place_decisions) waited"
    Postgrex.query!(ctx.conn, "DELETE FROM schema_migrations WHERE version = $1", [later])
    assert [{:ok, _, _}] = Release.migrate()
  end

  test "a migration without a transaction keeps what it did, and is run again whole", ctx do
    {:ok, _, _} = Release.rollback(Repo, @stamps)

    said = gives_up!(ctx.conn, "node_config_revisions IN ACCESS SHARE", &Release.migrate/0)
    assert said =~ "Migration #{@stamps} (stamp_default_times_in_utc) waited"
    assert done(ctx.conn) < @stamps
    assert in_utc(ctx.conn) == ["overlay_changes", "world_revisions"]

    assert [{:ok, _, _}] = Release.migrate()
    assert done(ctx.conn) == @last
    assert length(in_utc(ctx.conn)) == 4
  end

  defp in_utc(conn) do
    sql = """
    SELECT table_name::text FROM information_schema.columns
     WHERE column_default LIKE '%now() AT TIME ZONE%'
       AND table_name IN ('overlay_changes', 'world_revisions', 'node_config_revisions',
                          'node_grant_slots')
     ORDER BY 1
    """

    conn |> Postgrex.query!(sql, []) |> Map.fetch!(:rows) |> List.flatten()
  end

  test "the statement shows a holder once, with the tables and not the locks it has", ctx do
    holder = start_supervised!({Postgrex, ctx.settings}, id: :holder)

    Postgrex.transaction(holder, fn conn ->
      Postgrex.query!(conn, "SELECT count(*) FROM networks", [])
      Postgrex.query!(conn, "UPDATE networks SET name = name", [])
      %{rows: [[pid]]} = Postgrex.query!(conn, "SELECT pg_backend_pid()", [])

      %{columns: columns, rows: rows} = Postgrex.query!(ctx.conn, MigrationLocks.look(), [])
      assert [row] = for(row <- rows, hd(row) == pid, do: columns |> Enum.zip(row) |> Map.new())
      assert %{"state" => "idle in transaction", "tables" => 1, "waits_for" => []} = row
    end)
  end

  test "the limit is on the command's own connections, and another error is not taken for it" do
    limit = fn repo -> repo.query!("SHOW lock_timeout").rows end

    assert {:ok, [["2s"]], _} = MigrationLocks.with_repo(Repo, :up, limit)
    assert {:ok, [["0"]], _} = Ecto.Migrator.with_repo(Repo, limit)

    assert_raise Postgrex.Error, ~r/division_by_zero/, fn ->
      MigrationLocks.with_repo(Repo, :up, & &1.query!("SELECT 1/0"))
    end

    assert_raise MatchError, fn ->
      MigrationLocks.with_repo(Repo, :up, fn _repo ->
        raise MatchError, term: {:error, :another}
      end)
    end
  end

  test "a limit the settings have of their own is the one that holds", %{settings: settings} do
    own = Keyword.put(settings, :parameters, lock_timeout: "5s")
    Application.put_env(:sixnet, Repo, own)
    on_exit(fn -> Application.put_env(:sixnet, Repo, settings) end)

    limit = fn repo -> repo.query!("SHOW lock_timeout").rows end
    assert {:ok, [["5s"]], _} = MigrationLocks.with_repo(Repo, :up, limit)
    assert Application.fetch_env!(:sixnet, Repo) == own
  end

  test "the statement shows neither who asks it nor who only waits for a lock", ctx do
    waiter = start_supervised!({Postgrex, ctx.settings}, id: :waiter)

    {:ok, task} =
      Postgrex.transaction(ctx.conn, fn conn ->
        Postgrex.query!(conn, "LOCK TABLE networks IN ACCESS EXCLUSIVE MODE", [])
        task = Task.async(fn -> Postgrex.query!(waiter, "SELECT count(*) FROM networks", []) end)
        waits_for_networks!(conn, 250)
        assert Postgrex.query!(conn, MigrationLocks.look(), []).rows == []
        task
      end)

    Task.await(task)
  end

  test "the README has the statement the commands print" do
    readme =
      __DIR__ |> Path.join("../../README.md") |> File.read!() |> String.replace(~r/\s+/, " ")

    assert readme =~ MigrationLocks.look() |> String.replace(~r/\s+/, " ") |> String.trim()
  end
end
