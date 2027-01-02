defmodule Sixnet.MigrationLocks do
  @moduledoc """
  How long a migration waits for a lock: two seconds for each, and then it
  gives up.

  A migration that changes a table waits for every transaction that has
  touched it, and everything that wants the table meanwhile waits behind the
  migration. So the wait is bounded, and a run that reaches the bound ends with
  a status of its own, 75, which is `EX_TEMPFAIL`: nothing is wrong, and the
  same command is to be run again later.

  The bound is PostgreSQL's `lock_timeout`, set on the connections the command
  opens and on no other. It is longer than the second PostgreSQL waits before
  it looks for a deadlock, or has an autovacuum give way. It is on waiting for a
  lock and not on the work done under one, so an index takes as long to build
  as it takes. A migration that needs another bound sets its own.

  A migration gives up whole where it runs in a transaction. One with
  `@disable_ddl_transaction` keeps the statements it has done, so each of its
  statements has to be one that can be run again.
  """

  @limit_ms 2_000
  @gave_up 75

  # Who holds a lock on a table of ours. It begins at the locks and not at the
  # sessions: a role that may not see another's session still sees its locks.
  # It shows no statement, because a statement can carry what it writes.
  @look """
  SELECT a.pid, a.usename, a.application_name, a.state,
         date_trunc('second', clock_timestamp() - a.xact_start) AS open_for,
         count(DISTINCT l.relation) AS tables, pg_blocking_pids(a.pid) AS waits_for
    FROM pg_locks l
    JOIN pg_class c ON c.oid = l.relation AND c.relkind = 'r'
                   AND c.relnamespace = 'public'::regnamespace
    JOIN pg_stat_activity a ON a.pid = l.pid
   WHERE l.granted AND a.datname = current_database() AND a.pid <> pg_backend_pid()
   GROUP BY a.pid, a.usename, a.application_name, a.state, a.xact_start
   ORDER BY a.xact_start;
  """

  @doc "The statement that shows who holds a lock on one of the service's tables."
  @spec look() :: String.t()
  def look, do: @look

  @doc "The status a command ends with where a migration gave up on a lock."
  @spec gave_up() :: pos_integer()
  def gave_up, do: @gave_up

  @doc """
  Runs `fun` with a connection to `repo` whose waits for a lock are bounded, as
  `Ecto.Migrator.with_repo/2` does. `direction` is the way `fun` migrates.

  Where a migration gives up, it says which on the standard error and exits with
  `gave_up/0`, which is the status `bin/sixnet eval` then ends with.
  """
  @spec with_repo(Ecto.Repo.t(), :up | :down, (Ecto.Repo.t() -> result)) ::
          {:ok, result, [atom()]} | {:error, term()}
        when result: term()
  def with_repo(repo, direction, fun) do
    bounded(repo, fn ->
      Ecto.Migrator.with_repo(repo, fn repo ->
        try do
          {:done, fun.(repo)}
        rescue
          error ->
            case waited_for(error) do
              nil -> reraise error, __STACKTRACE__
              lock -> {:gave_up, sentence(repo, direction, lock)}
            end
        end
      end)
    end)
    |> case do
      {:ok, {:done, result}, started} ->
        {:ok, result, started}

      {:ok, {:gave_up, sentence}, _started} ->
        IO.puts(:stderr, sentence)
        exit({:shutdown, @gave_up})

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The repository reads its settings as it starts, and nothing else starts it
  # meanwhile: a release's command is a system of its own.
  defp bounded(repo, fun) do
    app = repo.config()[:otp_app]
    settings = Application.get_env(app, repo, [])

    parameters =
      Keyword.merge([lock_timeout: "#{@limit_ms}"], Keyword.get(settings, :parameters, []))

    Application.put_env(app, repo, Keyword.put(settings, :parameters, parameters))

    try do
      fun.()
    after
      Application.put_env(app, repo, settings)
    end
  end

  # Ecto takes the lock of the migrations themselves, which keeps two runs
  # apart, and matches on the answer. What a migration does is raised as it is.
  defp waited_for(%MatchError{term: {:error, error}}), do: waited_for(error) && :another_run
  defp waited_for(%Postgrex.Error{postgres: %{code: :lock_not_available}}), do: :a_migration
  defp waited_for(_another), do: nil

  defp sentence(repo, direction, lock) do
    """
    #{what(repo, direction, lock)}, and it gave up.
    #{then_what(direction)}
    To see who holds a lock, ask the database:

    #{@look}\
    """
  end

  defp what(_repo, _direction, :another_run),
    do: "Another run of the migrations held their lock for #{seconds()} seconds"

  defp what(repo, direction, :a_migration) do
    "#{who(stopped_at(repo, direction))} waited #{seconds()} seconds for a lock that another " <>
      "transaction holds"
  end

  defp who({_status, version, name}), do: "Migration #{version} (#{name})"
  defp who(:none_left), do: "The check that follows the migrations"
  defp who(:not_answered), do: "A migration"

  defp seconds, do: div(@limit_ms, 1000)

  # Each is recorded as it is done, so the one it stopped at is the next. It is
  # asked without the lock of the migrations, which another run may have taken
  # by now, and a database that does not answer takes the name and not the
  # status.
  defp stopped_at(repo, direction) do
    path = Ecto.Migrator.migrations_path(repo)

    repo
    |> Ecto.Migrator.migrations([path], migration_lock: false, skip_table_creation: true)
    |> next(direction)
  rescue
    _error in [Postgrex.Error, DBConnection.ConnectionError] -> :not_answered
  end

  defp next(migrations, :up),
    do: Enum.find(migrations, :none_left, fn {status, _, _} -> status == :down end)

  # One that a later version made is recorded and has no file here. Ecto passes
  # over it, and so it is not the one.
  defp next(migrations, :down) do
    migrations
    |> Enum.reverse()
    |> Enum.find(:not_answered, fn {status, _version, name} ->
      status == :up and name != "** FILE NOT FOUND **"
    end)
  end

  defp then_what(:up) do
    "What was done before stays done. Do not start the new version: run this again once " <>
      "the lock is free, and it goes on from there."
  end

  defp then_what(:down) do
    "What was taken back before stays so. Run this again once the lock is free, and it goes " <>
      "on from there."
  end
end
