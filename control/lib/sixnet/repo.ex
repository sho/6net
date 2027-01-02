defmodule Sixnet.Repo do
  @moduledoc """
  The database.

  ## Every session is in UTC

  Every time column here is `timestamp without time zone` and means UTC. Ecto
  writes UTC into them whatever the session's `TimeZone` is, and the SQL this
  application sends says `AT TIME ZONE 'UTC'` wherever it reads the
  database's clock into one. A bare `now()` written into such a column, by a
  default or by a migration, is stored in the session's zone instead.

  So each connection asks for `TimeZone=Etc/UTC` as it starts, which
  overrides a database's or a role's own setting. It is the second guard and
  not the first: the column defaults say UTC themselves (migration
  `20261229000120`), because a session that is not this application's, an
  operator's `psql` or a restore, stamps them too.
  `Sixnet.SessionTimeZoneTest` holds both.

  ## An address that cannot be read

  `DATABASE_URL` has a password in it, and Ecto quotes an address it cannot read.
  So it is read here first, and refused without being printed. Everything that
  opens the database comes through here: a start, the migrations and every
  other command of a release.
  """

  use Ecto.Repo,
    otp_app: :sixnet,
    adapter: Ecto.Adapters.Postgres

  @time_zone "Etc/UTC"

  @impl Ecto.Repo
  def init(_context, config) do
    if url = config[:url], do: readable!(url)
    parameters = config |> Keyword.get(:parameters, []) |> Keyword.put(:timezone, @time_zone)
    {:ok, Keyword.put(config, :parameters, parameters)}
  end

  @unreadable "DATABASE_URL is not an address such as ecto://USER:PASS@HOST/DATABASE"

  # Out of the rescue before it raises, so that Ecto's error is not its cause,
  # and with no stack, so that a command's last line is the one that says it.
  defp readable!(url) do
    readable? =
      try do
        is_list(Ecto.Repo.Supervisor.parse_url(url))
      rescue
        _error -> false
      end

    if not readable?, do: reraise(RuntimeError, [message: @unreadable], [])
  end

  @doc """
  What `read` answers, with its statements not compiled (`jit`).

  PostgreSQL decides that by its estimate, and compiling a statement that is
  estimated far too high takes longer than running it does. The setting is for
  the transaction, and in a caller's own transaction it lasts to that one's end.
  """
  @spec uncompiled((-> result)) :: result when result: term()
  def uncompiled(read) when is_function(read, 0) do
    {:ok, result} =
      transact(fn ->
        query!("SET LOCAL jit = off")
        {:ok, read.()}
      end)

    result
  end
end
