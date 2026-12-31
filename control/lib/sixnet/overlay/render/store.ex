defmodule Sixnet.Overlay.Render.Store do
  @moduledoc """
  The only writer of `world_revisions`, `node_config_revisions`,
  `overlay_changes` and `overlay_render_marks`, and the only place the
  compaction horizon is decided.

  A World or config stored for a device more than one tenant has claimed is
  also numbered for each of those tenants, in the same transaction:
  `put_world/4` and `put_config/4` call
  `Sixnet.Overlay.TenantRevisions.record/3`, which writes
  `overlay_tenant_revisions` and `overlay_tenant_revision_marks`. So a stored
  revision and a tenant's number for it commit together or not at all.

  `Sixnet.Overlay.Render` renders; this stores. The renderer is pure —
  documents in, JSON out, no queries — and everything that needs to know how
  those documents are *numbered* is here, so the numbering rule has one home
  rather than one per caller.

  ## One global lock, and what it buys

  Every write below takes
  `pg_advisory_xact_lock(hashtextextended('overlay:render', 0))` and holds it
  until the transaction commits. That single lock is what makes
  `overlay_changes.seq` commit-ordered and gap-free: the number is allocated
  inside the lock and the row commits before the lock is released, so a head
  walking the cursor never steps over a number that is still in flight and
  loses it forever. It is also why a laptop in two organizations cannot be
  handed two concurrent revisions by two organizations' changes.

  It is one lock for the whole installation rather than one per node, and that
  is deliberate: at our render volumes serialising every render costs nothing,
  and a per-node lock could not order the shared `seq` at all.

  Advisory transaction locks are re-entrant, so a caller that already holds it
  — `Sixnet.Overlay.RenderWorker`, which takes it once for a whole render —
  loses nothing by these functions taking it again. Every writer of these three
  tables takes this lock; that is the invariant to review against.

  A render holds it as its session's lock and not its transaction's
  (`locked_snapshot/1`). The two forms are one lock: each excludes the other
  between sessions, and a session that has one is given the other at once.

  ## What a World write is

  A World revision and the change that announces it are written **together**,
  by `put_world/4`, and there is no door that writes one without the other. A
  world change with no revision is a cursor pointing at nothing; a revision
  with no change is a World the head is never told about. A `removed` change
  is the explicit exception: it orders deregistration and has no document.
  Its revision is one beyond the node's last World.

  A **config** write allocates no change seq (`put_config/4`). The change
  stream is a World cursor: the node long-polls its own config document and the
  head has no interest in it.

  ## And what a render write is, whether or not it wrote anything

  `mark_rendered/4` stamps `overlay_render_marks` with the instant the render
  was given (`locked_snapshot/1`) and the outcome it came to. It is the one
  write that happens on EVERY outcome, including the four that write no
  document at all, and it is what `Sixnet.Overlay.Renders.stale_node_ids/1`
  measures a node's events against. See `Sixnet.Overlay.RenderMark` for why
  the revisions could not answer that question themselves.

  ## Waking the head

  A World write also announces itself, through `Sixnet.AfterCommit`
  around `Sixnet.Events` and after the outermost commit —
  the same hint-and-pull discipline every other writer in this app follows, and
  for the same reason: an announcement that outruns its own commit tells the
  listener to read a state that is not there yet.

  What it announces is that `overlay_changes` moved and nothing else. The head
  reads the cursor back with `changes_since/2`; a payload would be a second,
  unordered copy of a stream whose whole value is that it is ordered.

  The hint is keyed installation-wide rather than by organization, because
  that is what the stream is: one head, walking one number, belonging to no
  tenant. `subscribe_changes/0` is the other end of it, and the key lives here
  with the writer so there is one spelling of it rather than two.
  `Sixnet.Overlay.ChangeStream` is its only subscriber.

  A config write allocates no seq, but it does announce — under the NODE's own
  key rather than the head's, because the reader is different. `put_config/4`
  and `subscribe_config/1` are the two ends of it, and
  `Sixnet.Overlay.Config.await/3` is the only subscriber: one node, one
  document, one waiter woken.

  ## The compaction horizon, and the 410

  `compact_changes/2` keeps the latest `seq` per node and drops the rest once
  they are older than the head's maximum reconnect window, so the stream has a
  floor that rises over time. A head is past that floor iff the table is
  non-empty and its cursor is below `min(seq) - 1` — that is, it is missing an
  event that has been compacted away. `changes_since/2` answers such a cursor
  `{:error, :behind_horizon}`, which is the 410 in master §2.3 and the signal
  for the head to clear its cursor and full-refresh. A cursor past the newest
  `seq` is answered the same: this stream did not issue it. The rule is decided
  here and nowhere else.

  `min(seq) - 1` rather than `min(seq)`: a cursor equal to `min(seq) - 1` is a
  head whose next wanted event is exactly the oldest one still present, and it
  has missed nothing.

  The newest `seq` never goes down: compaction keeps each node's newest
  change, no node's row is ever deleted, and `next_seq/1` allocates from the
  same highest row that `tail/0` answers and a cursor is compared with. So a
  cursor this stream issued is never past its end.

  ## These tables are not ledgers

  Rendering is derived state with one writer (design §3). Every row is
  reproducible from the ledgers it was rendered from, so retention deletes
  freely — the latest revision per node plus thirty days — and none of the
  four carries the `gentility_append_only` trigger or a `ledger_spec/0`.
  """

  import Ecto.Query

  alias Sixnet.Overlay.Change
  alias Sixnet.Overlay.ConfigFloor
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaims
  alias Sixnet.Overlay.NodeConfigRevision
  alias Sixnet.Overlay.RenderMark
  alias Sixnet.Overlay.TenantRevision
  alias Sixnet.Overlay.TenantRevisions
  alias Sixnet.Overlay.WorldRevision
  alias Sixnet.AfterCommit
  alias Sixnet.Events
  alias Sixnet.Repo
  alias Sixnet.Snapshot

  require Logger

  @lock_key "overlay:render"

  # The key the World hint is announced and subscribed under. Deliberately not
  # an organization id: `Sixnet.Events` keys its topic by
  # whatever it is handed, every real tenant is a UUID, and the head belongs to
  # none of them — so no browser session can be listening here and none should
  # be woken by a render.
  @stream_scope "overlay"

  # A page of the change stream. The head walks a cursor and comes back for
  # more, so a bounded read is what keeps one slow reader from loading a
  # decade of changes into one message.
  @default_limit 1_000

  @doc """
  The next `overlay_changes.seq`, allocated under the render lock.

  **Must be called inside a transaction**, and raises otherwise:
  `pg_advisory_xact_lock` outside one is released at the end of the statement,
  so the number would be handed out with nothing serialising the next
  allocation behind it and two renders could commit the same `seq`. A refusal
  a caller could pattern-match on would be the wrong shape for that — there is
  no recovery, only a caller to fix.

  `put_world/4` is the ordinary way to reach this. Call it directly only where
  the seq is needed before the row it belongs to exists.
  """
  @spec next_seq(Ecto.Repo.t()) :: pos_integer()
  def next_seq(repo) do
    lock!(repo)

    repo.one(from(change in Change, select: coalesce(max(change.seq), 0))) + 1
  end

  @doc """
  Takes the `overlay:render` lock inside the caller's transaction.

  Every function below takes it for itself, so a caller that only writes needs
  this never. It is public for a caller that has to hold it across a DECISION
  as well as a write. A render has to too, and holds it another way
  (`locked_snapshot/1`).

  It is here rather than in its callers because the lock has one home. A second
  `pg_advisory_xact_lock('overlay:render')` written anywhere else is a second
  place the key can be misspelled, and a misspelled key locks nothing while
  looking exactly like this one.
  """
  @spec lock!(Ecto.Repo.t()) :: :ok
  def lock!(repo) do
    in_transaction!(repo)

    Ecto.Adapters.SQL.query!(
      repo,
      "SELECT pg_advisory_xact_lock(hashtextextended($1::text, 0))",
      [@lock_key]
    )

    :ok
  end

  @doc """
  `lock!/1` for a caller that is not to wait for it past `wait` milliseconds:
  `:ok` with the lock, or `{:error, :busy}` without it.

  For a request somebody waits on. A render that could not have the lock is
  run again by its queue; a request that waits out the fifteen seconds a
  query gets is a raise, and holds every lock it took before this one for
  that long.

  The wait is the database's (`lock_timeout`, for this one statement and put
  back after), so the caller queues for the lock as any other does. A lock
  that is only tried is refused whenever another waits for it, which is
  through every burst of renders. The statement runs under a savepoint, so a
  refusal leaves the caller's transaction as it was, to write or to roll
  back as it likes.
  """
  @spec lock(Ecto.Repo.t(), pos_integer()) :: :ok | {:error, :busy}
  def lock(repo, wait) when is_integer(wait) and wait > 0 do
    in_transaction!(repo)

    %Postgrex.Result{rows: [[was]]} =
      Ecto.Adapters.SQL.query!(repo, "SELECT current_setting('lock_timeout')", [])

    set = "SELECT set_config('lock_timeout', $1, true)"
    Ecto.Adapters.SQL.query!(repo, set, ["#{wait}ms"])

    asked =
      Ecto.Adapters.SQL.query(
        repo,
        "SELECT pg_advisory_xact_lock(hashtextextended($1::text, 0))",
        [@lock_key],
        mode: :savepoint
      )

    Ecto.Adapters.SQL.query!(repo, set, [was])

    case asked do
      {:ok, _locked} -> :ok
      {:error, %Postgrex.Error{postgres: %{code: :lock_not_available}}} -> {:error, :busy}
      {:error, error} -> raise error
    end
  end

  @doc """
  Runs `fun` in a transaction that reads one moment (`Sixnet.Snapshot`), with
  the `overlay:render` lock held from before that moment until after the
  commit. `fun` is given the database's clock as it was between the lock and
  the moment, and may be run more than once.

  For a render. It reads the latest revision, renders, compares and only then
  writes, and "did this World move?" and the answer must not be separable: two
  renders that both read the old document would otherwise each write a
  revision for one change.

    * **The lock is taken before the moment**, so everything its last holder
      wrote is seen, the node's last revision and the last `seq` among it. A
      lock asked for inside the transaction would fix the moment before the
      wait. So it is the session's, on a connection held throughout.
    * **The clock is read before the moment**, so everything that had
      committed by the instant a mark claims is seen (`mark_rendered/4`).
    * **The lock is given back after the commit**, so the next to hold it sees
      all of this.

  A session's lock outlives a transaction. It is given back whatever ends
  `fun` or the wait for the lock. Where the database does not answer that it
  was, the session is ended, which releases it, as the pool ends the session
  of a process that dies here.

  The wait, `fun` and the commit have one checkout's time, the fifteen seconds
  that a transaction which waits for the lock itself has.

  Raises inside a transaction: the moment would be the caller's, and might be
  from before the lock.
  """
  @spec locked_snapshot((DateTime.t() -> {:ok, result} | {:error, reason})) ::
          {:ok, result} | {:error, reason}
        when result: var, reason: var
  def locked_snapshot(fun) when is_function(fun, 1) do
    if Repo.in_transaction?() do
      raise ArgumentError,
            "Sixnet.Overlay.Render.Store.locked_snapshot/1 must be called outside a " <>
              "transaction: it takes the render lock before the moment it reads"
    end

    Repo.checkout(fn ->
      # The wait is inside the `try` too: one that is cancelled as the lock is
      # granted raises, and the session has the lock.
      try do
        Repo.query!("SELECT pg_advisory_lock(hashtextextended($1::text, 0))", [@lock_key])

        # A render that is made again keeps this reading, so its mark claims no
        # more than it read. Nor does it draw what has run out since and cancel
        # the job that says so: a lapse is queued with a row that records it,
        # and a render that sees the job sees the row.
        at = wall_clock(Repo)
        Snapshot.transact(fn -> fun.(at) end)
      after
        # After the commit, for the mark's sake. A document is written under
        # the lock taken again in the transaction (`put_world/4`,
        # `put_config/4`), which holds it to the commit wherever this is. The
        # mark is not: with the lock given back sooner, the node's next render
        # could meet a mark it does not see, and have to start over.
        give_back()
      end
    end)
  end

  defp give_back do
    case Repo.query("SELECT pg_advisory_unlock(hashtextextended($1::text, 0))", [@lock_key]) do
      {:ok, %{rows: [[true]]}} ->
        :ok

      _held_or_unknown ->
        Logger.error("The render lock was not said to be given back; ending the session")

        # The answer is the connection closing under the question.
        _closed = Repo.query("SELECT pg_terminate_backend(pg_backend_pid())")
        :ok
    end
  end

  @doc """
  The numbers of a node's newest stored World and config, 0 for one it has
  none of. Under `lock!/1` they are the newest there will be until the
  caller's transaction ends.
  """
  @spec newest(Ecto.Repo.t(), Ecto.UUID.t()) :: %{
          world: non_neg_integer(),
          config: non_neg_integer()
        }
  def newest(repo, node_id) do
    newest = fn schema ->
      repo.one(
        from(row in schema,
          where: row.node_id == ^node_id,
          select: coalesce(max(row.revision), 0)
        )
      )
    end

    %{world: newest.(WorldRevision), config: newest.(NodeConfigRevision)}
  end

  @doc """
  The database's wall clock, right now, inside the caller's transaction.

  `clock_timestamp()` and deliberately not `now()`: inside a transaction
  `now()` is the instant the transaction STARTED, which for one that has
  waited for a lock is before the wait. A render has its instant from
  `locked_snapshot/1`, read before its transaction starts.

  It is the database's clock rather than the caller's because everything that
  is compared against it — the ledgers' `inserted_at`, the mark's
  `rendered_at` — is compared in the database. Two clocks in one comparison is
  a comparison with an error term nobody wrote down.

  **Inside a transaction**, like everything else here: the answer is only
  meaningful ordered against the lock this transaction holds.
  """
  @spec clock(Ecto.Repo.t()) :: DateTime.t()
  def clock(repo) do
    in_transaction!(repo)
    wall_clock(repo)
  end

  defp wall_clock(repo) do
    %Postgrex.Result{rows: [[%DateTime{} = at]]} =
      Ecto.Adapters.SQL.query!(repo, "SELECT clock_timestamp()", [])

    at
  end

  @doc """
  Records that `node_id` was rendered at `rendered_at`, and what came of it.

  One row per node, replaced in place. Called on EVERY outcome — the four that
  write no document included — because that is the whole point of the mark:
  `Sixnet.Overlay.Renders.stale_node_ids/1` reads it, and a node whose
  documents did not move is a node that has nonetheless been looked at.

  `rendered_at` is the clock the render was given: read after the lock and
  before the moment the load is of (`locked_snapshot/1`), and passed in rather
  than read here, so that whatever had committed by the instant the mark claims
  is in what was loaded.
  """
  @spec mark_rendered(Ecto.Repo.t(), Ecto.UUID.t(), DateTime.t(), atom()) ::
          {:ok, RenderMark.t()} | {:error, term()}
  def mark_rendered(repo, node_id, %DateTime{} = rendered_at, outcome) do
    %RenderMark{}
    |> RenderMark.changeset(%{node_id: node_id, rendered_at: rendered_at, outcome: outcome})
    |> repo.insert(
      on_conflict: {:replace, [:rendered_at, :outcome]},
      conflict_target: [:node_id],
      returning: true
    )
  end

  @doc """
  Writes one node's next World revision and the change that announces it.

  Returns `{:ok, {revision, change}}`. The revision is one past the node's
  latest, read under the lock; the change's `seq` is one past the installation's
  highest, read under the same lock.

  Opens a transaction, or joins the caller's. `Sixnet.Overlay.RenderWorker`
  holds one for a whole render — comparison included, since deciding "did this
  World move?" and writing the answer must not be separable — and this joins it.

  `Sixnet.AfterCommit.transact/1` rather than `repo.transact/1`,
  because the body announces: the hint has to be flushed by whoever owns the
  outermost transaction, and this is that owner whenever nobody else is.
  """
  @spec put_world(Ecto.Repo.t(), Ecto.UUID.t(), pos_integer(), map()) ::
          {:ok, {WorldRevision.t(), Change.t()}} | {:error, term()}
  def put_world(repo, node_id, renderer_version, rendered) do
    AfterCommit.transact(fn ->
      lock!(repo)
      seq = next_seq(repo)
      revision = next_revision(repo, WorldRevision, node_id)

      with {:ok, world} <-
             insert_revision(repo, WorldRevision, node_id, revision, renderer_version, rendered),
           {:ok, change} <-
             repo.insert(
               Change.changeset(%Change{}, %{
                 seq: seq,
                 node_id: node_id,
                 world_revision: revision
               })
             ) do
        :ok = TenantRevisions.record(repo, :world, world)
        announce(seq)
        {:ok, {world, change}}
      end
    end)
  end

  @doc """
  Appends a durable node removal inside the revocation transaction.

  No World is fabricated: this revision is newer than the last document and
  tells a capable head to deregister the node. The caller holds the node's
  ledger lock and only calls this for the transition to revoked.
  """
  def remove_node(repo, node_id) do
    case repo.get!(Node, node_id).head_node_id do
      nil -> {:ok, :not_registered}
      head_node_id when is_binary(head_node_id) -> append_removal(repo, node_id)
    end
  end

  defp append_removal(repo, node_id) do
    lock!(repo)
    revision = next_revision(repo, WorldRevision, node_id)
    seq = next_seq(repo)

    with {:ok, change} <-
           repo.insert(
             Change.changeset(%Change{}, %{
               seq: seq,
               node_id: node_id,
               world_revision: revision,
               kind: "removed"
             })
           ) do
      announce(seq)
      {:ok, change}
    end
  end

  @doc """
  Subscribes the calling process to the hint that `overlay_changes` moved.

  The other end of `put_world/4`'s announcement, and the only thing that wakes
  a head's long poll before its own timeout does. The message is
  `Sixnet.Events`'s ordinary `{:resource_changed, event}`;
  what it carries is not the change, only that there is one. See "Waking the
  head" above.
  """
  @spec subscribe_changes() :: :ok | {:error, term()}
  def subscribe_changes, do: Events.subscribe(@stream_scope)

  @doc """
  Undoes `subscribe_changes/0` for the calling process.

  The subscriber is a request process that outlives its stream — a head
  reconnects onto whatever process the pool hands it — so a subscription that
  is not given back is one more listener woken by every render for as long as
  that process lives, and one more mailbox for the next stream on it to
  mistake for its own wakes. `Sixnet.Overlay.ChangeStream` calls this on
  every path out of the loop.
  """
  @spec unsubscribe_changes() :: :ok
  def unsubscribe_changes, do: Events.unsubscribe(@stream_scope)

  # One hint per transaction however many Worlds it wrote: the reader walks a
  # cursor and drains everything past it, so a second wake would find nothing
  # left to fetch.
  defp announce(seq) do
    AfterCommit.run(
      fn ->
        Events.changed(@stream_scope, "overlay_changes", :insert,
          id: seq,
          source: "overlay_render"
        )
      end,
      key: :overlay_changes
    )
  end

  @doc """
  Writes one node's next config revision, and wakes the node waiting for it.

  Returns `{:ok, revision}`, and allocates no change seq: the change stream is
  a World cursor and the node pulls its own config.

  The hint goes out under this node's own key and nobody else's — see
  `subscribe_config/1`.
  """
  @spec put_config(Ecto.Repo.t(), Ecto.UUID.t(), pos_integer(), map()) ::
          {:ok, NodeConfigRevision.t()} | {:error, term()}
  def put_config(repo, node_id, renderer_version, rendered) do
    AfterCommit.transact(fn ->
      lock!(repo)
      revision = next_config(repo, node_id)

      with {:ok, written} <-
             insert_revision(
               repo,
               NodeConfigRevision,
               node_id,
               revision,
               renderer_version,
               rendered
             ) do
        :ok = TenantRevisions.record(repo, :config, written)
        announce_config(node_id)
        {:ok, written}
      end
    end)
  end

  @doc """
  The number of the node's next config: one past its last, and past the floor
  (`Sixnet.Overlay.ConfigFloor`).

  Under the `overlay:render` lock, which the caller holds. A render stamps it
  into the document it then has `put_config/4` store, which asks again in the
  same transaction and is told the same.
  """
  @spec next_config(Ecto.Repo.t(), Ecto.UUID.t()) :: pos_integer()
  def next_config(repo, node_id) do
    in_transaction!(repo)
    max(next_revision(repo, NodeConfigRevision, node_id), ConfigFloor.number(repo) + 1)
  end

  @doc """
  Subscribes the calling process to the hint that this node's config moved.

  The other end of `put_config/4`'s announcement, and the only thing that wakes
  `Sixnet.Overlay.Config.await/3` before its own timeout does.

  Keyed by the **node**, not by an organization. A node belongs to no tenant
  (design §3) — it holds grants in one or more of them — so there is no org
  whose topic this document belongs on, and a node holding two grants would be
  woken twice by a render that wrote one document. The key is composed the same
  way `@stream_scope` is, and for the same reason: `ResourceEvents` keys its
  topic by whatever it is handed, and a key with a prefix on it is one no
  browser session can be sitting on.
  """
  @spec subscribe_config(Ecto.UUID.t()) :: :ok | {:error, term()}
  def subscribe_config(node_id), do: Events.subscribe(config_scope(node_id))

  @doc """
  Undoes `subscribe_config/1` for the calling process.

  The subscriber is a request process that outlives its poll — a node
  reconnects onto whatever process the pool hands it — so a subscription that
  is not given back is one more mailbox for the next poll on that process to
  mistake for its own wake. `Sixnet.Overlay.Config.await/3` calls this on
  every path out.
  """
  @spec unsubscribe_config(Ecto.UUID.t()) :: :ok
  def unsubscribe_config(node_id), do: Events.unsubscribe(config_scope(node_id))

  @doc "The topic key `subscribe_config/1` and `put_config/4` share."
  @spec config_scope(Ecto.UUID.t()) :: String.t()
  def config_scope(node_id), do: "overlay:node:" <> node_id

  # One hint per transaction per node, however many revisions it wrote: the
  # waiter re-reads the latest and a second wake would find the same document.
  defp announce_config(node_id) do
    AfterCommit.run(
      fn ->
        Events.changed(
          config_scope(node_id),
          "node_config_revisions",
          :insert,
          id: node_id,
          source: "overlay_render"
        )
      end,
      key: {:overlay_config, node_id}
    )
  end

  @doc "The node's newest World revision, or `nil` if nothing has rendered it."
  @spec latest_world(Ecto.UUID.t()) :: WorldRevision.t() | nil
  def latest_world(node_id), do: latest(Repo, WorldRevision, node_id)

  @doc "The node's newest config revision, or `nil`."
  @spec latest_config(Ecto.UUID.t()) :: NodeConfigRevision.t() | nil
  def latest_config(node_id), do: latest(Repo, NodeConfigRevision, node_id)

  @doc """
  The changes after `since`, in seq order, or `{:error, :behind_horizon}`.

  `:limit` bounds the page (default #{@default_limit}); a head that gets a full
  page comes back with the last seq it saw.

  The refusal is the 410 in master §2.3: the cursor is below the compaction
  horizon, the events it missed no longer exist, and the head must clear its
  cursor and full-refresh rather than resume from a stream with a hole in it.
  A cursor past the newest `seq` is refused the same way, `0` on an empty
  stream excepted: that is where an empty stream starts.

  It carries the horizon it was measured against, because that is the number
  the 410 reports and this is the one read that is guaranteed to have seen it.
  A caller that went back to `horizon/0` for it would be reading a second time,
  after this decision, and a compaction between the two would have it tell the
  head it fell behind a floor that was never the one it missed.
  """
  @spec changes_since(non_neg_integer(), keyword()) ::
          {:ok, [Change.t()]} | {:error, {:behind_horizon, pos_integer() | nil}}
  def changes_since(since, opts \\ []) when is_integer(since) and since >= 0 do
    limit = Keyword.get(opts, :limit, @default_limit)

    # Both ends in one statement, so they are of one moment.
    {oldest, newest} =
      Repo.one(from(change in Change, select: {min(change.seq), max(change.seq)}))

    if since > (newest || 0) or since < (oldest || 0) - 1 do
      {:error, {:behind_horizon, oldest}}
    else
      {:ok,
       Repo.all(
         from(change in Change,
           where: change.seq > ^since,
           order_by: change.seq,
           limit: ^limit
         )
       )}
    end
  end

  @doc """
  The oldest `seq` the stream still holds, or `nil` while it is empty.

  What `changes_since/2` measures a cursor against, and what a 410 reports so
  the head can say how far it fell behind.
  """
  @spec horizon() :: pos_integer() | nil
  def horizon, do: Repo.one(from(change in Change, select: min(change.seq)))

  @doc """
  The newest `seq` the stream holds, or `0` while it is empty.

  Where a head with no cursor of its own starts: master §2.3's `since` is
  optional, and a head that omits it is asking to be told about what happens
  NEXT rather than to be replayed a history it has no use for. `0` and not
  `nil` because that is exactly what an empty stream's cursor is — the next
  seq allocated will be 1, and a head sitting at 0 has missed nothing.
  """
  @spec tail() :: non_neg_integer()
  def tail, do: Repo.one(from(change in Change, select: coalesce(max(change.seq), 0)))

  @doc """
  Compacts `overlay_changes` to the latest `seq` per node, for rows older than
  `before`.

  Returns `{:ok, deleted}`. `before` is the head's maximum reconnect window: a
  head that has been away longer than that has to full-refresh anyway, and
  `changes_since/2` tells it so.

  The latest change per node is kept whatever its age — it is what says which
  World revision that node is on — so the table's floor is a per-node fact, and
  compacting can never remove the newest event a live head is walking towards.

  Takes the render lock, like every other writer of this table, so a
  compaction and a render cannot interleave.
  """
  @spec compact_changes(Ecto.Repo.t(), DateTime.t()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def compact_changes(repo, %DateTime{} = before) do
    repo.transact(fn ->
      lock!(repo)

      latest =
        from(change in Change,
          group_by: change.node_id,
          select: %{node_id: change.node_id, seq: max(change.seq)}
        )

      {deleted, _returned} =
        repo.delete_all(
          from(change in Change,
            join: newest in subquery(latest),
            on: newest.node_id == change.node_id and change.seq < newest.seq,
            where: change.at < ^before
          )
        )

      {:ok, deleted}
    end)
  end

  @doc """
  Drops every World and config revision older than `before` except each node's
  latest.

  Returns `{:ok, %{world_revisions: n, node_config_revisions: n}}`. The design's
  retention rule is "the latest revision per node plus thirty days": a
  superseded document is evidence of what was served, worth keeping for a
  month and worth nothing after.

  Never touches a node's latest revision, whatever its age — a node whose World
  has not moved in a year still has to have one to serve.

  ## A device more than one tenant has is left whole

  Nothing is pruned for a node that more than one tenant has ever claimed, or
  that has a row in `overlay_tenant_revisions`, whatever the age of its
  revisions. `kept_whole` in the answer is how many such nodes there are.

  A tenant reads such a device by numbers of its own
  (`Sixnet.Overlay.TenantRevisions`). The numbers and their times are stored
  facts, and deleting a stored revision moves none of them. But the documents
  are not: each of a tenant's rows names the stored revision its document is
  cut from when it is read. Pruned as any other node is, such a device broke
  in three ways:

    * A tenant's newest is not always the node's latest. With it deleted the
      tenant read nothing where it had a document, and the next append had
      nothing to compare the new revision with, so the render that made it
      failed and the device was given no new document for anyone.
    * A tenant's older numbers read as not found, and which of them were gone
      followed the other tenant's writes: a revision is kept for being the
      latest, and the other tenant's change ends that.
    * A fill (`Sixnet.Overlay.TenantRevisions.fill/4`) counts from every
      stored revision, and would number a pruned history from what is left.
      That is why a device two tenants have claimed is passed over before it
      has a row, too.

  So the retention rule does not hold for these devices, and their revisions
  are kept for good. Pruning that knows which stored revisions the rows need
  is not built.
  """
  @spec prune_revisions(Ecto.Repo.t(), DateTime.t()) ::
          {:ok,
           %{
             world_revisions: non_neg_integer(),
             node_config_revisions: non_neg_integer(),
             kept_whole: non_neg_integer()
           }}
          | {:error, term()}
  def prune_revisions(repo, %DateTime{} = before) do
    repo.transact(fn ->
      lock!(repo)

      {:ok,
       %{
         world_revisions: prune(repo, WorldRevision, before),
         node_config_revisions: prune(repo, NodeConfigRevision, before),
         kept_whole: repo.aggregate(subquery(kept_whole()), :count)
       }}
    end)
  end

  # The nodes whose revisions a tenant's rows name, or will once they are
  # filled. One query of node ids.
  defp kept_whole do
    numbered = from(row in TenantRevision, distinct: true, select: row.node_id)
    union(NodeClaims.shared_query(), ^numbered)
  end

  defp prune(repo, schema, before) do
    latest =
      schema
      |> group_by([row], row.node_id)
      |> select([row], %{node_id: row.node_id, revision: max(row.revision)})

    {deleted, _returned} =
      schema
      |> join(:inner, [row], newest in subquery(latest),
        on: newest.node_id == row.node_id and row.revision < newest.revision
      )
      |> where([row], row.at < ^before)
      |> where([row], row.node_id not in subquery(kept_whole()))
      |> repo.delete_all()

    deleted
  end

  defp insert_revision(repo, schema, node_id, revision, renderer_version, rendered) do
    attrs = %{
      node_id: node_id,
      revision: revision,
      renderer_version: renderer_version,
      rendered: rendered
    }

    repo.insert(schema.changeset(struct(schema), attrs))
  end

  # Always called under the lock its caller took: the read and the insert one
  # past it are the check-then-act the lock exists for.
  defp next_revision(repo, schema, node_id) do
    highest =
      schema
      |> where([row], row.node_id == ^node_id)
      |> select([row], coalesce(max(row.revision), 0))
      |> repo.one()

    highest + 1
  end

  defp latest(repo, schema, node_id) do
    schema
    |> where([row], row.node_id == ^node_id)
    |> order_by([row], desc: row.revision)
    |> limit(1)
    |> repo.one()
  end

  # Bang, not a two-tuple: a lock this process cannot take is a database that
  # is not answering, not an outcome a caller chooses between.
  defp in_transaction!(repo) do
    if repo.in_transaction?() do
      :ok
    else
      raise ArgumentError, """
      #{inspect(__MODULE__)} must be called inside a transaction.

      Everything here runs under the 'overlay:render' advisory lock, and
      pg_advisory_xact_lock outside a transaction is released at the end of the
      statement — so the read it protects would run unguarded: the next
      overlay_changes.seq would be handed out with nothing serialising the next
      allocation behind it, and two renders could commit the same seq.
      """
    end
  end
end
