defmodule Sixnet.AfterCommit do
  @moduledoc """
  Defer a side effect — a PubSub broadcast — until the enclosing transaction
  has committed.

  ## The problem

  `Sixnet.Events.changed/4` is fire-and-forget. Sent while the
  writer's transaction is still open, it reaches a listener BEFORE the rows
  commit: the read it triggers reads the old state and then sits stale,
  because no second event is coming. `Repo.transact/1` nests into an
  enclosing transaction rather than opening its own, so a writer cannot tell
  from its own frame whether its rows are visible yet — the decision has to
  be made at the outermost boundary, which is the only frame that knows.

  Ecto offers no post-commit hook (neither `Repo.transact/2` nor the SQL
  adapter's `transaction/3` is overridable), so this is a small deferred
  queue in the process dictionary with one explicit flush point:

    * announce through `run/1`, always — it fires now when no transaction is
      open, and queues when one is;
    * open transactions whose body may announce through `transact/2` — it
      flushes the queue after the commit, and drops it on rollback.

  ## Self-healing

  A body that broadcasts under a bare `Repo.transact/1` leaves its queue
  behind: nothing flushes it. Rather than lose the event, the next `run/1`
  or `transact/2` that starts OUTSIDE a transaction flushes the leftovers
  first — the rows are long committed by then — and logs a warning naming
  the miss. A missed call site therefore degrades to "late and loud" rather
  than "silently stale".

  The queue is per-process and inert for code that never calls `run/1`.
  """

  require Logger

  alias Sixnet.Repo

  @queue_key {__MODULE__, :queue}
  @frame_key {__MODULE__, :frame}

  @doc """
  Run `fun` after the enclosing transaction commits, or now if there is none.

  Inside a transaction the function is appended to this process's deferred
  queue and nothing is sent. Outside one it runs immediately, after any
  leftover queue has been flushed.

  ## Coalescing

  `key: term` collapses a batch: of the functions deferred under one key
  within a transaction, only the LAST runs, in the position the FIRST was
  queued. A writer that appends thirty events to one stream in a transaction
  wants one "this changed" event, not thirty — the listener reloads the
  whole record either way — and it wants the one that describes the most
  of the batch, which is the last. Keyed or not, a function run OUTSIDE a
  transaction has nothing to coalesce with and always runs.
  """
  @spec run((-> any()), keyword()) :: :ok
  def run(fun, opts \\ []) when is_function(fun, 0) do
    if Repo.in_transaction?() do
      Process.put(@queue_key, [{Keyword.get(opts, :key), fun} | queue()])
      :ok
    else
      flush_leftovers()
      _ = fun.()
      :ok
    end
  end

  @doc """
  `Repo.transact/2`, plus the flush point for anything `run/1` deferred.

  Nested inside another transaction this is exactly `Repo.transact/2` — the
  outermost owner flushes, and it must not touch the queue. At the outermost
  level the queue is emptied before the body runs, then on `{:ok, _}` every
  deferred function runs in the order it was queued; on `{:error, _}` they
  are dropped, because the rows they announce were rolled back.

  The return value is `Repo.transact/2`'s, unchanged.
  """
  @spec transact((-> {:ok, result} | {:error, reason}), keyword()) ::
          {:ok, result} | {:error, reason}
        when result: var, reason: var
  def transact(fun, opts \\ []) when is_function(fun, 0) do
    if Repo.in_transaction?() do
      Repo.transact(fun, opts)
    else
      flush_leftovers()
      Process.put(@queue_key, [])
      # The frame marker outlives a body that raises, exits or throws — Ecto
      # rolls the rows back, but nothing here runs after the non-local exit
      # (no `try`, by convention). The NEXT outermost entry reads a marker
      # still in place as "that frame never returned" and drops its queue:
      # those rows never committed.
      Process.put(@frame_key, make_ref())

      result = Repo.transact(fun, opts)
      deferred = take_queue()
      Process.delete(@frame_key)

      case result do
        {:ok, _value} -> run_all(deferred)
        {:error, _reason} -> :ok
      end

      result
    end
  end

  defp queue, do: Process.get(@queue_key, [])

  defp take_queue, do: Process.delete(@queue_key) || []

  # Newest-first while queued (a prepend costs nothing); callers see insertion
  # order.
  defp run_all(entries) do
    entries
    |> Enum.reverse()
    |> coalesce()
    |> Enum.each(fn {_key, fun} -> fun.() end)
  end

  # Last one wins per key, in the position the key was FIRST queued; unkeyed
  # entries all survive. The later function describes more of the batch — a
  # higher cursor, a later state — so it is the one worth sending; keeping the
  # original position keeps the queue's order stable for everything else.
  defp coalesce(entries) do
    latest =
      Enum.reduce(entries, %{}, fn
        {nil, _fun}, acc -> acc
        {key, fun}, acc -> Map.put(acc, key, fun)
      end)

    {kept, _seen} =
      Enum.reduce(entries, {[], MapSet.new()}, fn
        {nil, _fun} = entry, {kept, seen} ->
          {[entry | kept], seen}

        {key, _fun}, {kept, seen} ->
          if MapSet.member?(seen, key) do
            {kept, seen}
          else
            {[{key, Map.fetch!(latest, key)} | kept], MapSet.put(seen, key)}
          end
      end)

    Enum.reverse(kept)
  end

  # Two kinds of leftover, told apart by the frame marker. A marker still set
  # means an `AfterCommit.transact/2` body raised: the rows were rolled back,
  # so the queue is dropped. No marker means a bare `Repo.transact/1` queued
  # and committed — or rolled back — without telling us which. Flushing it is
  # the deliberate choice: the worst case is one spurious reload, and the
  # listener reads committed state either way; the alternative, a listener that
  # never learns about a commit, is the bug this module exists to fix. The
  # warning is what gets the site converted.
  defp flush_leftovers do
    frame_abandoned? = Process.delete(@frame_key) != nil

    case take_queue() do
      [] ->
        :ok

      funs when frame_abandoned? ->
        Logger.warning(
          "AfterCommit: dropped #{length(funs)} deferred broadcasts left by " <>
            "an AfterCommit.transact body that raised"
        )

      funs ->
        Logger.warning(
          "AfterCommit: flushed #{length(funs)} deferred broadcasts left by " <>
            "a transaction that did not use AfterCommit.transact"
        )

        run_all(funs)
    end
  end
end
