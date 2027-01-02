defmodule Sixnet.MigrationLocksTest do
  @moduledoc """
  The release's two commands that migrate, on a database of this test's own,
  while another connection holds a lock.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureIO
  import ExUnit.CaptureLog

  alias Ecto.Adapters.Postgres
  alias Sixnet.MigrationLocks
  alias Sixnet.Release

  defmodule Repo do
    use Ecto.Repo, otp_app: :sixnet, adapter: Ecto.Adapters.Postgres

    # As the service's own reads its settings.
    @impl Ecto.Repo
    defdelegate init(context, config), to: Sixnet.Repo
  end

  @stamps 20_261_229_000_120
  @approval 20_261_230_000_100
  @absences 20_261_230_000_200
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

  test "a second run at once says that it is the migrations' own lock it waited for", ctx do
    lock = "schema_migrations IN SHARE UPDATE EXCLUSIVE"
    said = gives_up!(ctx.conn, lock, &Release.migrate/0)

    assert said =~
             "The migrations' own lock was not had within 2 seconds, which another run of " <>
               "them, or a transaction on their table, causes."
  end

  # The migration has `node_claims` and waits for `networks`, and the other
  # transaction the reverse. Each looks for a deadlock once it has waited for
  # `deadlock_timeout`, and the one that finds it is ended: the migration's is
  # the shorter.
  test "a migration ended for a deadlock has the same status, and is run again", ctx do
    {:ok, _, _} = Release.rollback(Repo, @absences)
    test = self()

    other =
      Task.async(fn ->
        Postgrex.transaction(ctx.conn, fn conn ->
          Postgrex.query!(conn, "SET LOCAL deadlock_timeout = '20s'", [])
          Postgrex.query!(conn, "LOCK TABLE networks IN ROW EXCLUSIVE MODE", [])
          send(test, :held)
          waits_for_networks!(conn, 250)
          Postgrex.query!(conn, "LOCK TABLE node_claims IN ROW EXCLUSIVE MODE", [])
        end)
      end)

    assert_receive :held, 5_000
    said = capture_io(:stderr, fn -> assert catch_exit(Release.migrate()) == {:shutdown, 75} end)
    assert {:ok, _} = Task.await(other)

    assert said =~
             "Migration #{@absences} (create_place_absences) was ended by the database for a " <>
               "deadlock with another transaction; run this again."

    assert said =~ "Do not start the new version."
    assert done(ctx.conn) == @approval
    assert [{:ok, _, _}] = Release.migrate()
    assert done(ctx.conn) == @last
  end

  test "a rollback ended for a deadlock says what was taken back", ctx do
    deadlock = fn _repo ->
      raise %Postgrex.Error{postgres: %{code: :deadlock_detected}}
    end

    said =
      capture_io(:stderr, fn ->
        assert catch_exit(MigrationLocks.with_repo(Repo, :down, deadlock)) == {:shutdown, 75}
      end)

    assert said =~ "Migration #{done(ctx.conn)} (create_config_number_floor) was ended by"
    assert said =~ "What was taken back before stays so, and the next run goes on from there."
  end

  describe "a connection that is refused:" do
    test "for the bound, as a pooler does, and the command says what it needs", ctx do
      {_server, port} = server("unsupported startup parameter: lock_timeout")
      connects_with(ctx.settings, hostname: "127.0.0.1", port: port)

      # With no stack, so that a command's last line is the one that says it.
      capture_log(fn ->
        {error, stack} =
          try do
            Release.migrate()
          rescue
            error in RuntimeError -> {error, __STACKTRACE__}
          end

        assert error.message =~ "they need a DATABASE_URL that goes to PostgreSQL itself"
        assert stack == []
      end)
    end

    test "for anything else, and the error is as it was", ctx do
      for message <- [
            "starting up",
            "unsupported startup parameter: another",
            ~s(invalid value for parameter "lock_timeout": "x")
          ] do
        {_server, port} = server(message)
        connects_with(ctx.settings, hostname: "127.0.0.1", port: port)
        capture_log(fn -> assert_raise DBConnection.ConnectionError, &Release.migrate/0 end)
      end
    end
  end

  test "a connection that is lost is asked for once more, and that one is not kept", ctx do
    lost = fn _repo -> raise DBConnection.ConnectionError, "lost" end
    before = {Process.info(self(), [:links, :trap_exit]), sessions(ctx.conn)}

    assert_raise DBConnection.ConnectionError, "lost", fn ->
      MigrationLocks.with_repo(Repo, :up, lost)
    end

    assert {Process.info(self(), [:links, :trap_exit]), sessions(ctx.conn)} == before
    refute_received {:EXIT, _pid, _reason}
  end

  # Those that open and close meanwhile are waited for.
  defp sessions(conn, tries \\ 100) do
    sql = "SELECT pid FROM pg_stat_activity WHERE datname = current_database() ORDER BY pid"
    %{rows: rows} = Postgrex.query!(conn, sql, [])

    if length(rows) > 1 and tries > 0 do
      Process.sleep(20)
      sessions(conn, tries - 1)
    else
      rows
    end
  end

  # The bound is added to the settings the repository has, whatever they are and
  # wherever they come from, and the address is only one of them.
  describe "the connections are made with the repository's own settings:" do
    test "a socket's directory, whatever host the address names", ctx do
      directory = Path.join("/tmp", "sixnet-#{System.unique_integer([:positive])}")
      File.mkdir!(directory)
      on_exit(fn -> File.rm_rf!(directory) end)

      {server, _port} =
        server("starting up", 0, ifaddr: {:local, Path.join(directory, ".s.PGSQL.5999")})

      connects_with(ctx.settings,
        url: "ecto://someone:secret@no-such-host.invalid/named",
        socket_dir: directory,
        port: 5999
      )

      for command <- commands() do
        log = capture_log(fn -> assert_raise DBConnection.ConnectionError, command end)
        refute log =~ "no-such-host"
        assert %{"lock_timeout" => "2000", "database" => "named"} = asked_of(server)
      end
    end

    test "TLS that is verified, and nothing is asked where it is not", ctx do
      ours = authority()
      {server, port} = server("starting up", 0, [], ours.server)
      url = "ecto://someone:secret@localhost:#{port}/named"

      for command <- commands(), url <- [url, url <> "?ssl=true"] do
        connects_with(ctx.settings, url: url, ssl: [cacerts: ours.cacerts])
        capture_log(fn -> assert_raise DBConnection.ConnectionError, command end)
        assert %{:tls => true, "lock_timeout" => "2000"} = asked_of(server)

        connects_with(ctx.settings, url: url, ssl: [cacerts: authority().cacerts])
        log = capture_log(fn -> assert_raise DBConnection.ConnectionError, command end)
        assert log =~ "Unknown CA"
        assert asked_of(server) == nil
      end
    end
  end

  defp commands, do: [&Release.migrate/0, fn -> Release.rollback(Repo, @approval) end]

  defp connects_with(settings, more) do
    short = [queue_target: 50, queue_interval: 100]
    Application.put_env(:sixnet, Repo, settings |> Keyword.merge(short) |> Keyword.merge(more))
    on_exit(fn -> Application.put_env(:sixnet, Repo, settings) end)
  end

  # A server that refuses each connection with `message`, over TLS where it has
  # `tls`, and keeps what the last one asked for as it opened.
  defp server(message \\ "starting up", port \\ 0, options \\ [], tls \\ nil) do
    {:ok, listener} = :gen_tcp.listen(port, [:binary, active: false] ++ options)
    asked = start_supervised!({Agent, fn -> nil end}, id: make_ref())
    fields = "SFATAL\0VFATAL\0C08P01\0M#{message}\0\0"
    answer = <<?E, byte_size(fields) + 4::32, fields::binary>>
    start_supervised!({Task, fn -> refuse_each(listener, tls, asked, answer) end}, id: make_ref())

    port = with {:ok, port} <- :inet.port(listener), do: port
    {asked, port}
  end

  defp asked_of(server), do: Agent.get_and_update(server, &{&1, nil})

  defp refuse_each(listener, tls, asked, answer) do
    {:ok, socket} = :gen_tcp.accept(listener)

    with {:ok, transport, socket} <- secured(socket, tls),
         {:ok, <<_size::32, 196_608::32, pairs::binary>>} <- transport.recv(socket, 0) do
      wants =
        for [name, value] <- pairs |> String.split("\0", trim: true) |> Enum.chunk_every(2),
            into: %{tls: tls != nil},
            do: {name, value}

      Agent.update(asked, fn _last -> wants end)
      transport.send(socket, answer)
      transport.close(socket)
    else
      {:ok, _asked_without_tls} -> Agent.update(asked, fn _last -> :in_the_clear end)
      {:error, _closed_or_refused} -> :ok
    end

    refuse_each(listener, tls, asked, answer)
  end

  defp secured(socket, nil), do: {:ok, :gen_tcp, socket}

  # The client asks whether there is TLS, in eight bytes, before all else.
  defp secured(socket, tls) do
    with {:ok, <<8::32, 80_877_103::32>>} <- :gen_tcp.recv(socket, 8),
         :ok <- :gen_tcp.send(socket, "S"),
         {:ok, socket} <- :ssl.handshake(socket, tls, 5_000),
         do: {:ok, :ssl, socket}
  end

  # An authority of its own, and what a server at `localhost` has from it.
  defp authority do
    signed = [digest: :sha256, key: {:namedCurve, :secp256r1}]
    name = {:Extension, {2, 5, 29, 17}, false, [dNSName: ~c"localhost"]}

    %{server_config: server, client_config: client} =
      :public_key.pkix_test_data(%{
        server_chain: %{root: signed, intermediates: [], peer: [extensions: [name]] ++ signed},
        client_chain: %{root: signed, intermediates: [], peer: signed}
      })

    %{server: Keyword.take(server, [:cert, :key]), cacerts: client[:cacerts]}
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
