defmodule Sixnet.Overlay.DerpRevocations do
  @moduledoc """
  The DERP relay's revocation feed: `derp_revocations`, its one writer and
  its two readers.

  ## The writer

  `project/3` runs inside `Sixnet.Overlay.Nodes.project/2`, so a key's
  revocation commits with the `revoked`, `key_rotated` or `key_expired` that
  closed it, and a rebuild of `overlay_nodes` refills the table. It reconciles
  a node's rows against its closed intervals: a row that matches is left
  alone, keeping its `seq`, and a row that is missing or differs is written
  afresh. Rows are written under `overlay:derp_revocations`, an advisory lock
  of their own, taken last in `Sixnet.Overlay`'s lock order and only when
  there is a row to write. The row commits before the lock is released, so
  `seq` is commit-ordered: a reader that has seen `seq` N has seen every row
  below it that will ever commit. A rolled-back write leaves a gap, which a
  reader steps over like any other number it is not given.

  ## Only live revocations are delivered

  Both readers serve only rows whose `revoked_at` is inside `window_ms/0`, the
  relay's maximum lease lifetime (`DERPEX_GENTILITY_MAX_LEASE_MS`, 15
  minutes), and step the cursor over the rest. Phoenix never signs a lease
  for a closed interval, so every lease for a closed key was issued no later
  than the close and expired within 10 minutes of it: an older revocation
  covers no lease still running. Without this, a rebuild would put every key
  closure ever recorded above the relay's cursor, and a live revocation would
  wait behind them.

  ## The cursor

  A cursor is a `seq` this feed handed out, or 0 for the start. One above the
  table's highest `seq` is one this table does not hold, a database restored
  or rebuilt under the relay, and is `{:error, :cursor_not_held}`: the relay
  reconnects and reconciles.
  """

  import Ecto.Query

  alias Sixnet.Overlay.DerpRevocation
  alias Sixnet.AfterCommit
  alias Sixnet.Events
  alias Sixnet.Repo

  @lock_key "overlay:derp_revocations"

  # Its own scope, not the head's `overlay`: a head's change stream and a
  # relay's revocation stream each drain every hint they are sent.
  @stream_scope "overlay_derp"

  # DERPEX's `DERPEX_GENTILITY_MAX_LEASE_MS`.
  @window_ms :timer.minutes(15)

  # How often a waiting stream reads again without a hint: the hint travels
  # on the PubSub of the node that wrote, so a write from anywhere else is
  # found here, inside the five-second target, or not at all.
  @recheck_ms 4_000

  @reconcile_page 500

  @type cursor :: non_neg_integer()

  @doc "How far back a revocation is still delivered, in milliseconds."
  @spec window_ms() :: pos_integer()
  def window_ms, do: @window_ms

  @doc "The most revocations one reconcile page carries."
  @spec reconcile_page() :: pos_integer()
  def reconcile_page, do: @reconcile_page

  @doc false
  # Called by `Sixnet.Overlay.Nodes.project/2` with the node's folded key
  # intervals. See "The writer" above.
  @spec project(Ecto.Repo.t(), Ecto.UUID.t(), [map()]) :: :ok | {:error, Ecto.Changeset.t()}
  def project(repo, node_id, intervals) do
    wanted = intervals |> Enum.reject(&is_nil(&1.active_until)) |> Enum.map(&row(node_id, &1))
    held = repo.all(from(revocation in DerpRevocation, where: revocation.node_id == ^node_id))

    stale = Enum.reject(held, &(fields(&1) in wanted))
    owed = Enum.reject(wanted, &(&1 in Enum.map(held, fn revocation -> fields(revocation) end)))

    repo.delete_all(
      from(revocation in DerpRevocation, where: revocation.seq in ^Enum.map(stale, & &1.seq))
    )

    insert(repo, owed)
  end

  defp insert(_repo, []), do: :ok

  defp insert(repo, owed) do
    Ecto.Adapters.SQL.query!(repo, "SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [
      @lock_key
    ])

    with :ok <- insert_each(repo, owed) do
      announce()
    end
  end

  defp insert_each(repo, owed) do
    Enum.reduce_while(owed, :ok, fn attrs, :ok ->
      case repo.insert(DerpRevocation.changeset(%DerpRevocation{}, attrs)) do
        {:ok, _revocation} -> {:cont, :ok}
        {:error, changeset} -> {:halt, {:error, changeset}}
      end
    end)
  end

  defp row(node_id, interval) do
    %{
      node_key: interval.node_key,
      node_id: node_id,
      policy_revision: DateTime.to_unix(interval.active_until, :microsecond),
      revoked_at: interval.active_until,
      reason: interval.closed_by
    }
  end

  defp fields(%DerpRevocation{} = revocation) do
    %{
      node_key: revocation.node_key,
      node_id: revocation.node_id,
      policy_revision: revocation.policy_revision,
      revoked_at: revocation.revoked_at,
      reason: revocation.reason
    }
  end

  defp announce do
    AfterCommit.run(
      fn ->
        Events.changed(@stream_scope, "derp_revocations", :insert, source: "overlay_nodes")
      end,
      key: :derp_revocations
    )
  end

  @doc """
  The revocation for a closed key, or `nil` for a key no closed interval
  holds.
  """
  @spec for_key(String.t()) :: DerpRevocation.t() | nil
  def for_key(node_key), do: Repo.get_by(DerpRevocation, node_key: node_key)

  @doc """
  The first live revocation after `cursor`, or the cursor stepped over
  everything that is not live.

  The table's highest `seq` is read first and bounds the search, so a row
  that commits between the two reads is above the stepped cursor, never
  under it.
  """
  @spec next(cursor(), DateTime.t()) ::
          {:ok, DerpRevocation.t()} | {:step, cursor()} | {:error, :cursor_not_held}
  def next(cursor, now) when is_integer(cursor) and cursor >= 0 do
    tail = tail()

    if cursor > tail do
      {:error, :cursor_not_held}
    else
      live =
        Repo.one(
          from(revocation in live_after(cursor, now), where: revocation.seq <= ^tail, limit: 1)
        )

      next_within(live, tail)
    end
  end

  defp next_within(%DerpRevocation{} = revocation, _tail), do: {:ok, revocation}
  defp next_within(nil, tail), do: {:step, tail}

  @doc """
  One page of the reconcile pass: live revocations after `cursor`, at most
  `reconcile_page/0`, with the cursor after the last of them. A page with none
  answers `nil` and ends the pass. That is DERPEX's rule
  (`Derpex.Admission.Sixnet.ControlPlane`): the last page of records still
  carries its end position, and the call after it ends the pass.
  """
  @spec page(cursor(), DateTime.t()) ::
          {:ok, [DerpRevocation.t()], cursor() | nil} | {:error, :cursor_not_held}
  def page(cursor, now) when is_integer(cursor) and cursor >= 0 do
    if cursor > tail() do
      {:error, :cursor_not_held}
    else
      revocations = Repo.all(from(live_after(cursor, now), limit: @reconcile_page))
      {:ok, revocations, next_page(revocations)}
    end
  end

  defp next_page([]), do: nil
  defp next_page(revocations), do: List.last(revocations).seq

  defp live_after(cursor, now) do
    oldest = DateTime.add(now, -@window_ms, :millisecond)

    from(revocation in DerpRevocation,
      where: revocation.seq > ^cursor and revocation.revoked_at >= ^oldest,
      order_by: [asc: revocation.seq]
    )
  end

  defp tail,
    do: Repo.one(from(revocation in DerpRevocation, select: coalesce(max(revocation.seq), 0)))

  @doc """
  Waits up to `wait_ms` for the next live revocation after `cursor`.

  Answers the revocation, or `{:timeout, cursor}` with the cursor stepped
  over whatever was not live, or `{:error, :cursor_not_held}`. The hint
  after a commit ends the wait early; without one, the feed reads again every
  #{@recheck_ms} ms. The subscription is given back, and the mailbox drained,
  on every path out: the caller is a request process that outlives this
  call.

  Options: `:now`, a zero-arity clock for tests.
  """
  @spec await(cursor(), non_neg_integer(), keyword()) ::
          {:ok, DerpRevocation.t()} | {:timeout, cursor()} | {:error, :cursor_not_held}
  def await(cursor, wait_ms, opts \\ []) when is_integer(wait_ms) and wait_ms >= 0 do
    :ok = Events.subscribe(@stream_scope)
    clock = Keyword.get(opts, :now, &DateTime.utc_now/0)
    deadline = System.monotonic_time(:millisecond) + wait_ms

    result = poll(cursor, deadline, clock)

    :ok = Events.unsubscribe(@stream_scope)
    flush()
    result
  end

  defp poll(cursor, deadline, clock) do
    case next(cursor, clock.()) do
      {:step, stepped} -> wait(stepped, deadline, clock)
      answer -> answer
    end
  end

  defp wait(cursor, deadline, clock) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      {:timeout, cursor}
    else
      receive do
        {:resource_changed, _event} -> poll(cursor, deadline, clock)
      after
        min(remaining, @recheck_ms) -> poll(cursor, deadline, clock)
      end
    end
  end

  defp flush do
    receive do
      {:resource_changed, _event} -> flush()
    after
      0 -> :ok
    end
  end
end
