defmodule Sixnet.MigrationLocks do
  @moduledoc """
  How long a migration waits for a lock: two seconds for each, and then it
  gives up.

  A migration that changes a table waits for every transaction that has
  touched it, and everything that wants the table meanwhile waits behind the
  migration. So the wait is bounded, and a run that reaches the bound ends with
  a status of its own, 75, which is `EX_TEMPFAIL`: nothing is wrong, and the
  same command is to be run again later. A migration the database ended for a
  deadlock with another transaction has the same status, for the same reason.

  The bound is PostgreSQL's `lock_timeout`, set on the connections the command
  opens and on no other. It is longer than the second PostgreSQL waits before
  it looks for a deadlock, or has an autovacuum give way. It is on waiting for a
  lock and not on the work done under one, so an index takes as long to build
  as it takes. A migration that needs another bound sets its own.

  The bound is asked for as the connection opens, and not by a statement after:
  a pooler may hand a session on to somebody else with what was set in it. One
  that refuses the connection for it is not PostgreSQL itself, which is what the
  migrations need, and the command says so as it fails.

  A migration gives up whole where it runs in a transaction. One with
  `@disable_ddl_transaction` keeps the statements it has done, so each of its
  statements has to be one that can be run again.
  """

  @limit_ms 2_000
  @gave_up 75

  @pooler "DATABASE_URL goes to a pooler, which refuses the bound on a lock (lock_timeout) " <>
            "that the migrations ask for as they connect: they need a DATABASE_URL that goes " <>
            "to PostgreSQL itself"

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

  @doc "The status of a command that is to be run again: a lock not had, or a deadlock."
  @spec gave_up() :: pos_integer()
  def gave_up, do: @gave_up

  @doc """
  Runs `fun` with a connection to `repo` whose waits for a lock are bounded, as
  `Ecto.Migrator.with_repo/2` does. `direction` is the way `fun` migrates.

  Where a migration gives up, or is ended for a deadlock, it says which on the
  standard error and exits with `gave_up/0`, which is the status `bin/sixnet eval`
  then ends with.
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
            cond do
              why = passing(error) -> {:gave_up, sentence(repo, direction, why)}
              pooler?(repo, error) -> :pooler
              true -> reraise error, __STACKTRACE__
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

      # Said here, after the last of what the connections log.
      {:ok, :pooler, _started} ->
        reraise RuntimeError, [message: @pooler], []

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
  defp passing(%MatchError{term: {:error, error}}), do: passing(error) && :their_own_lock
  defp passing(%Postgrex.Error{postgres: %{code: :lock_not_available}}), do: :a_lock
  defp passing(%Postgrex.Error{postgres: %{code: :deadlock_detected}}), do: :a_deadlock
  defp passing(_another), do: nil

  # Why a connection was refused is only logged, and what waited for one is told
  # that there was none. So one more is asked for, which answers with the reason.
  # It is linked to this process, which is not to end with it, and it is not
  # kept where it connects. A server that says nothing has five seconds.
  defp pooler?(repo, %DBConnection.ConnectionError{}) do
    trapped = Process.flag(:trap_exit, true)
    answer = repo.config() |> Keyword.put(:timeout, 5_000) |> Postgrex.Notifications.start_link()
    Process.flag(:trap_exit, trapped)

    case answer do
      {:error, %Postgrex.Error{postgres: %{message: message}}} ->
        message =~ "unsupported startup parameter" and message =~ "lock_timeout"

      {:ok, connected} ->
        Process.unlink(connected)
        Process.exit(connected, :shutdown)
        false

      _another ->
        false
    end
  end

  defp pooler?(_repo, _another), do: false

  defp sentence(repo, direction, why) do
    """
    #{what(repo, direction, why)}.
    #{then_what(direction, why)}
    To see who holds a lock, ask the database:

    #{@look}\
    """
  end

  defp what(_repo, _direction, :their_own_lock) do
    "The migrations' own lock was not had within #{seconds()} seconds, which another run of " <>
      "them, or a transaction on their table, causes"
  end

  defp what(repo, direction, :a_lock) do
    "#{who(stopped_at(repo, direction))} waited #{seconds()} seconds for a lock that another " <>
      "transaction holds, and it gave up"
  end

  defp what(repo, direction, :a_deadlock) do
    "#{who(stopped_at(repo, direction))} was ended by the database for a deadlock with " <>
      "another transaction; run this again"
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

  defp then_what(:up, :a_deadlock) do
    "What was done before stays done, and the next run goes on from there. Do not start the " <>
      "new version."
  end

  defp then_what(:down, :a_deadlock),
    do: "What was taken back before stays so, and the next run goes on from there."

  defp then_what(:up, _a_lock) do
    "What was done before stays done. Do not start the new version: run this again once " <>
      "the lock is free, and it goes on from there."
  end

  defp then_what(:down, _a_lock) do
    "What was taken back before stays so. Run this again once the lock is free, and it goes " <>
      "on from there."
  end
end
