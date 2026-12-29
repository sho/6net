defmodule Sixnet.Snapshot do
  @moduledoc """
  A transaction whose every read is of one moment.

  In an ordinary transaction each statement sees what had committed when that
  statement began. Facts read by two statements are then of two moments, and
  together they may say what was never so: a policy as it was before a change,
  and a node's tags as they were after a later one. `transact/1` opens the
  transaction at `REPEATABLE READ`, where every statement sees what had
  committed when the first one began, and the transaction's own writes.

  ## What it asks of the body

    * **A lock that decides what is read is taken before it**, by the session
      and not by the transaction. The statement that asks for a lock is a
      statement like any other: the moment is fixed before it begins to wait,
      so what the lock's last holder wrote is not seen. See
      `Sixnet.Overlay.Render.Store.locked_snapshot/1`.
    * **It may run more than once.** A row the body changes, or locks, that
      another transaction changed since the moment is refused by the database
      as a serialization failure. Nothing of the body is left then, and it is
      run again at a later moment, three times in all. So the body does
      nothing that a rollback does not undo, other than through
      `Sixnet.AfterCommit`.

  ## Inside another transaction

  The caller's transaction has its own way of reading, and it cannot be
  changed once it has read. The body joins it and reads as it does. The tests'
  sandbox is such a transaction too, though `in_transaction?/0` is false in it:
  the database refuses the setting there, and the body is run without it. So a
  sandboxed test shows nothing of what this is for.
  `Sixnet.Overlay.RenderSnapshotConcurrencyTest` holds it on real connections.
  """

  alias Sixnet.AfterCommit
  alias Sixnet.Repo

  @attempts 3
  @joined {__MODULE__, :joined}

  @doc "`Sixnet.AfterCommit.transact/1`, with every read of `fun` of one moment."
  @spec transact((-> {:ok, result} | {:error, reason})) :: {:ok, result} | {:error, reason}
        when result: var, reason: var
  def transact(fun) when is_function(fun, 0) do
    if Repo.in_transaction?(),
      do: AfterCommit.transact(fun),
      else: attempt(fun, @attempts)
  end

  defp attempt(fun, left) do
    case AfterCommit.transact(fn -> with :ok <- of_one_moment(), do: fun.() end) do
      {:error, @joined} -> AfterCommit.transact(fun)
      result -> result
    end
  rescue
    error in Postgrex.Error ->
      if left > 1 and match?(%{postgres: %{code: :serialization_failure}}, error),
        do: attempt(fun, left - 1),
        else: reraise(error, __STACKTRACE__)
  end

  # A setting and not a query: the moment is the next statement's.
  defp of_one_moment do
    case Repo.query("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ") do
      {:ok, _set} -> :ok
      {:error, %{postgres: %{code: :active_sql_transaction}}} -> {:error, @joined}
      {:error, error} -> raise error
    end
  end
end
