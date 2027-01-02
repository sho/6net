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

  test "the limit is on the command's own connections, and another error is not taken for it" do
    limit = fn repo -> repo.query!("SHOW lock_timeout").rows end

    assert {:ok, [["2s"]], _} = MigrationLocks.with_repo(Repo, :up, limit)
    assert {:ok, [["0"]], _} = Ecto.Migrator.with_repo(Repo, limit)

    assert_raise Postgrex.Error, ~r/division_by_zero/, fn ->
      MigrationLocks.with_repo(Repo, :up, & &1.query!("SELECT 1/0"))
    end
  end

  test "the README has the statement the commands print" do
    readme =
      __DIR__ |> Path.join("../../README.md") |> File.read!() |> String.replace(~r/\s+/, " ")

    assert readme =~ MigrationLocks.look() |> String.replace(~r/\s+/, " ") |> String.trim()
  end
end
