defmodule Sixnet.Ledger do
  @moduledoc """
  One aggregate, one stream.

  A ledger is an aggregate's append-only event table. Every one of them needs
  the same steps — advisory lock, `max(seq) + 1`, insert, project, announce —
  and this module owns them once. Each aggregate declares a `Sixnet.Ledger.Spec` naming its
  table, its subject columns, its actor columns, and optionally a projection
  and a reducer.

  `append/5` returns a function for `Ecto.Multi.run/3`. Inside the caller's
  transaction, in order:

    1. `pg_advisory_xact_lock` on the org key, when the spec allocates `org_seq`
    2. `pg_advisory_xact_lock` on the subject key
    3. read `max(seq)` for the subject (and `max(org_seq)` for the org)
    4. insert each event with `seq`, `org_seq` and a
       snapshot of the `Sixnet.Actor` in the spec's actor columns
    5. run the projection, in the same transaction
    6. run the spec's `alert:` callback, in the same transaction
    7. `AfterCommit.run` ONE `Sixnet.Events.changed/4` hint for the
       subject, carrying `%{cursor: org_seq}` when the spec has `org_seq`

  `lock/4` exposes steps 1–2 on their own, for a caller that must read and fold
  the stream under the lock before it knows what to append.
  `pg_advisory_xact_lock` is re-entrant within a transaction, so `append/5`
  taking the same locks again costs nothing.

  ## Severity at birth

  A spec with a `severity:` map stamps each event's severity and alert routes
  from a per-event-type table it owns, in step 4 — see
  `Sixnet.Ledger.Spec`'s "Severity at birth". The severity column is owned
  by the ledger and an event's attrs may not set it; the routes column takes
  the union of the type's defaults and whatever the event asked for, so a
  caller may add a destination and can never silence one.

  ## The hint is a hint

  Step 7 says where the stream now is, never what changed: what a
  listener may see depends on who it is, so rows come back through an
  authorized read. Keying the
  deferred function by `{table, subject}` collapses a thirty-event append into
  one event.

  The table it is stamped with is the resource a listener reloads, not the table
  the row landed in — `Spec.broadcast_table/2`, a string or a function of the
  subject. Beside the cursor it carries the subject's own columns other than
  the id, which is what tells a client holding `{table, id}` which kind of
  thing it is holding.

  `AfterCommit` coalescing keeps the LAST hint deferred under a key, so a
  transaction that appends twice to one subject broadcasts the command's real
  high-water mark without the caller arranging it. A caller with a reason to
  silence one round anyway — an append nothing listens for — still has
  `broadcast: false`.

  ## Who appended, and why

  The third argument to `append/5` is a `%Sixnet.Actor{}` or `nil`. The actor
  says who, in the client's terms, and may carry the request's
  `correlation_id` and `causation_id`, which land in whichever columns the
  spec's `causality:` map names. `:correlation_id` / `:causation_id` options
  override the actor's.

  Causality is explicit on purpose. A process-dictionary context does not
  survive `Task.async`, a `GenServer.call`, or a process that outlives
  the request that started it, and a stale id misattributes — which is worse than
  `nil`. So a ledger row says which request caused it only where a caller knew
  and passed it.

  ## Locks

  **The ledger's advisory locks come before the aggregate's row lock. Always.**

  A spec with a projection writes the aggregate's own row inside the append's
  transaction, so `append/5` ends up holding both the subject's advisory lock
  and that row's lock — advisory first. A caller that locks the row first
  (`SELECT ... FOR UPDATE`, `Ecto.Query.lock/2`, a conditional `UPDATE ...
  WHERE`) and appends afterwards takes the same two locks in the opposite
  order, and the two writers deadlock the moment they overlap. Postgres
  detects it and kills one at random: a request dies with a
  `deadlock detected` under exactly the load that makes it matter.

  So every writer of an aggregate that has a ledger takes, in this order:

    1. `pg_advisory_xact_lock` on the org key — an `org_seq` spec only
    2. `pg_advisory_xact_lock` on the subject key
    3. any row lock on the aggregate's own row

  Appending first satisfies it for free. A caller that must lock the row
  before it knows what to append takes steps 1–2 explicitly with `lock/4` (an
  `Ecto.Multi`) or `lock_now/4` (a plain `with` chain) and then locks the row.
  A writer that must serialise against the whole organization without owning
  one subject takes step 1 alone with `lock_organization_now/3`.
  `append/5` retakes the same locks and that costs nothing —
  `pg_advisory_xact_lock` is re-entrant within a transaction.

  A spec with **no projection** is exempt: nothing inside its append takes a
  row lock, so a row-first caller cannot close the cycle. Giving such a spec a
  `projection:` makes this rule bind on every one of its callers — check them
  before you do it. A `rebuild:` does not: it is the offline twin, and
  `rebuild/3` refuses to start rather than wait for a lock a live writer
  holds.

  ## Transactions

  `append/5` does not open one. Its caller must, and it must be an
  `AfterCommit.transact/2` (or a `Multi` run inside one) or the deferred hint
  is flushed late by the next unrelated call, with a warning — see
  `Sixnet.AfterCommit`.

  A failed `append_now/6` marks the ENCLOSING transaction rolled back. Nested
  `Repo.transact/2` frames share one database transaction: the inner frame's
  `{:error, reason}` rolls the whole thing back and every later statement in it
  fails. So there is no "append, and on conflict do something else instead" in
  one transaction — a caller that must recover from a rejected append handles it
  outside the transaction, or checks the condition before appending.
  """

  import Ecto.Query

  alias Ecto.Multi
  alias Sixnet.Actor
  alias Sixnet.AfterCommit
  alias Sixnet.Events
  alias Sixnet.Ledger.Spec
  alias Sixnet.Repo

  @type subject :: term()

  @typedoc "Who is appending, or nobody."
  @type actor :: Actor.t() | nil

  @doc """
  Adds the ledger's advisory-lock steps to `multi` — org first, then subject.

  The order is not negotiable: every writer takes them in this order or two
  writers deadlock. `:organization_id` is required for an `org_seq` spec;
  `:key` overrides the computed subject key.
  """
  @spec lock(Multi.t(), Spec.t(), subject(), keyword()) :: Multi.t()
  def lock(multi, %Spec{} = spec, subject, opts \\ []) do
    multi
    |> lock_org_step(spec, opts)
    |> lock_subject_step(spec, subject, opts)
  end

  @doc """
  Takes the ledger's advisory locks right now, org first then subject, inside
  the caller's transaction.

  `lock/4` for a caller that is not building an `Ecto.Multi` — the `with` chain
  at the top of a `Repo.transact/1` frame that is about to lock the aggregate's
  own row. See the "Locks" section above for why that has to come first.

  `:organization_id` is required for an `org_seq` spec; `:key` overrides the
  computed subject key.
  """
  @spec lock_now(Spec.t(), subject(), Ecto.Repo.t(), keyword()) :: :ok | {:error, term()}
  def lock_now(%Spec{} = spec, subject, repo \\ Repo, opts \\ []) do
    if not repo.in_transaction?() do
      raise ArgumentError,
            "Sixnet.Ledger.lock_now/4 must run inside a transaction — " <>
              "a pg_advisory_xact_lock taken outside one is released the " <>
              "moment its statement ends, so it guards nothing."
    end

    org_id = if needs_org_lock?(spec), do: Keyword.fetch!(opts, :organization_id)

    with :ok <- lock_org_now(repo, spec, org_id) do
      advisory_lock(repo, Keyword.get(opts, :key) || spec.lock_key.(subject))
    end
  end

  @doc """
  Takes only the ledger's org lock, right now, inside the caller's transaction.

  For a writer that must serialise against every stream in the organization
  without owning one subject. Same org-first order as `lock_now/4`, and
  re-entrant, so the writer may go on to `lock_now/4` a subject. A spec with
  no `org_seq` has no org lock, and this is `:ok`.
  """
  @spec lock_organization_now(Spec.t(), Ecto.UUID.t(), Ecto.Repo.t()) :: :ok | {:error, term()}
  def lock_organization_now(%Spec{} = spec, organization_id, repo \\ Repo) do
    if not repo.in_transaction?() do
      raise ArgumentError,
            "Sixnet.Ledger.lock_organization_now/3 must run inside a transaction — " <>
              "a pg_advisory_xact_lock taken outside one is released the " <>
              "moment its statement ends, so it guards nothing."
    end

    lock_org_now(repo, spec, organization_id)
  end

  @doc "Takes the spec's organization lock without allocating an organization sequence."
  @spec lock_org_now(Spec.t(), Ecto.UUID.t()) :: :ok | {:error, term()}
  def lock_org_now(%Spec{} = spec, organization_id),
    do: lock_organization_now(spec, organization_id)

  # Explicit lock callers cannot yet know the batch. A predicate spec takes
  # the lock conservatively there; append evaluates it against its events.
  defp needs_org_lock?(spec), do: spec.org_seq or spec.org_lock != false

  defp resolve_org_lock(%Spec{org_lock: predicate} = spec, events)
       when is_function(predicate, 1),
       do: %{spec | org_lock: predicate.(events)}

  defp resolve_org_lock(%Spec{} = spec, _events), do: spec

  @doc """
  Returns a `fn repo, changes -> {:ok, [row]} | {:error, term} end` that appends
  `events` to `subject`'s stream.

  `events` is a list of atom-keyed attribute maps describing the events and
  nothing else; the spec's changeset does the casting. An attrs map that sets
  one of the ledger's own columns — a subject column, the org column, `seq`,
  `org_seq`, an actor column — raises `ArgumentError`, because those describe
  the append rather than the event and are derived from arguments this call
  has already locked and read under. See `Spec.owned_keys/1`.

  Options:

    * `:organization_id` — required when the spec has an `org_column`
    * `:key` — override the subject lock key
    * `:last_seq` — the caller already read `max(seq)` under the lock
    * `:display` — override the actor display string
    * `:correlation_id` / `:causation_id` — the causality to stamp, overriding
      whatever the actor carries. A caller appending because of an event it
      just appended passes `causation_id: List.last(appended).id`; nothing
      derives that for it
    * `:projection` — a `(repo -> result)` or `(repo, subject, appended ->
      result)` fun for this call, or `false` to skip the spec's
    * `:alert` — `false` to skip the spec's alert for this call; cannot replace
      or enable an alert the spec does not declare
    * `:broadcast` — `false` to skip the hint for this call. It can only ever
      silence: a spec that declares `broadcast: false` stays silent whatever a
      call passes, because a ledger nothing subscribes to has no hint to send
  """
  @spec append(Spec.t(), subject(), actor(), [map()], keyword()) ::
          (Ecto.Repo.t(), map() -> {:ok, [struct()]} | {:error, term()})
  def append(%Spec{} = spec, subject, actor, events, opts \\ []) when is_list(events) do
    fn repo, _changes ->
      # A `pg_advisory_xact_lock` taken outside a transaction is released the
      # moment its statement ends — the `max(seq)` read it exists to protect
      # would run unguarded, and two writers would allocate the same `seq`.
      # Fail loudly here rather than corrupt a stream under load.
      if not repo.in_transaction?() do
        raise ArgumentError,
              "Sixnet.Ledger.append/5 must run inside a transaction — " <>
                "its advisory locks do not outlive one. Use " <>
                "Sixnet.Ledger.append_now/6, or run this in an " <>
                "AfterCommit.transact/2 frame."
      end

      case do_append(repo, spec, subject, actor, events, opts) do
        {:ok, appended, _projected} -> {:ok, appended}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @doc """
  `append/5`, run immediately against `repo`.

  Opens the transaction `append/5` relies on but never opens itself — a
  `pg_advisory_xact_lock` taken outside one is released before the `max(seq)`
  read it is meant to protect. Nested inside a caller's `AfterCommit.transact/2`
  this is a no-op frame, so the caller still owns the commit and the flush.
  """
  @spec append_now(Ecto.Repo.t(), Spec.t(), subject(), actor(), [map()], keyword()) ::
          {:ok, [struct()]} | {:error, term()}
  def append_now(repo, %Spec{} = spec, subject, actor, events, opts \\ []) do
    AfterCommit.transact(fn -> append(spec, subject, actor, events, opts).(repo, %{}) end)
  end

  @doc """
  `append_now/6`, plus whatever the projection returned.

  A projection that writes a row is holding that row already; a caller that
  re-reads it after the commit pays for a second query and can get back a
  version a later writer has since moved on from. This is the seam for a
  caller that wants what it just wrote — a status helper handing its updated
  struct back, say.
  """
  @spec append_now_projected(
          Ecto.Repo.t(),
          Spec.t(),
          subject(),
          actor(),
          [map()],
          keyword()
        ) :: {:ok, [struct()], term()} | {:error, term()}
  def append_now_projected(repo, %Spec{} = spec, subject, actor, events, opts \\ []) do
    result =
      AfterCommit.transact(fn ->
        case do_append(repo, spec, subject, actor, events, opts) do
          {:ok, appended, projected} -> {:ok, {appended, projected}}
          {:error, reason} -> {:error, reason}
        end
      end)

    case result do
      {:ok, {appended, projected}} -> {:ok, appended, projected}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  One subject's stream, oldest first.

  `:organization_id` narrows the stream to one org when the spec has an
  `org_column`. Subject ids are not promised unique across organizations,
  so a rebuild that knows its org must say
  so, or it folds a stream that straddles a tenant boundary.
  """
  @spec stream(Spec.t(), subject(), Ecto.Repo.t(), keyword()) :: [struct()]
  def stream(%Spec{} = spec, subject, repo \\ Repo, opts \\ []) do
    filters =
      spec
      |> Spec.subject_attrs(subject)
      |> put_org_filter(spec, Keyword.get(opts, :organization_id))
      |> Map.to_list()

    seq_column = spec.seq_column

    repo.all(
      from(row in spec.schema,
        where: ^filters,
        order_by: [asc: field(row, ^seq_column)]
      ),
      Keyword.take(opts, [:timeout])
    )
  end

  @doc """
  Folds one subject's stream through the spec's reducer.

  `:organization_id` narrows the stream the way `stream/4` does. A subject id
  that straddles tenants folds both streams without it — say which org, as
  `rebuild/3` and `mix ledger.rebuild` do.
  """
  @spec replay(Spec.t(), subject(), keyword()) :: term() | {:error, :no_reducer}
  def replay(spec, subject, opts \\ [])

  def replay(%Spec{reducer: nil}, _subject, _opts), do: {:error, :no_reducer}

  def replay(%Spec{reducer: reducer} = spec, subject, opts) do
    spec |> stream(subject, Repo, Keyword.take(opts, [:organization_id])) |> reducer.reduce()
  end

  @doc """
  Rewrites one subject's projection from its stream, through `spec.rebuild`.

  `spec.rebuild` and nothing else: a `projection` is contracted to receive the
  rows THIS append inserted, and handing it the whole stream instead is a
  different call it never promised to answer. A spec whose projection happens
  to re-derive everything from source says so by naming the same function
  twice — `projection: &project/3, rebuild: &project/3`. Without a `rebuild`, `{:error, :no_rebuild}`.

  Takes the ledger's locks — org first, then subject, the same order every
  writer uses — before reading, so a concurrent `append/5` cannot land a row
  between the read and the rewrite and leave the projection a version behind.
  `:organization_id` is required for an `org_seq` spec; `:key` overrides the
  computed subject key; `:timeout` bounds the subject's transaction, as it
  does `Repo.transact/2`'s.

  ## Busy is not a queue

  Both locks are taken with `pg_try_advisory_xact_lock`: if a writer holds
  either one, this returns `{:error, :busy}` at once instead of waiting.
  Waiting is what would hurt. A live writer that locks the
  aggregate's row BEFORE it appends (see the "Locks" section) and a rebuild
  that
  takes the advisory locks first and reaches the row second — two orders,
  overlapping, and Postgres resolves that by killing one of them at random. A
  rebuild that refuses to start cannot be the one it kills.

  So this is an operator's tool for a quiet subject, and `{:error, :busy}`
  means exactly "not quiet, try later".

  ## It announces, like an append

  A rebuild that succeeds queues the same invalidation hint `append/5` sends,
  keyed the same way, so a listener holding the projection this just rewrote hears
  that its copy is stale. Without it the repair is invisible until something
  else touches the subject.

  The hint is org-scoped, and a rebuild can learn the org from two places: the
  caller's `:organization_id`, or the stream's own org column. A ledger whose
  events carry no org column at all, rebuilt without one,
  leaves nothing to send the hint on, and the rebuild still succeeds silently.
  `append/5` raises in that spot instead, and can afford to: it cannot reach
  the stream without an org in the first place. `broadcast: false` silences
  this call, as it does an append's.
  """
  @spec rebuild(Spec.t(), subject(), keyword()) :: {:ok, term()} | {:error, term()}
  def rebuild(spec, subject, opts \\ [])

  def rebuild(%Spec{rebuild: nil}, _subject, _opts), do: {:error, :no_rebuild}

  def rebuild(%Spec{rebuild: callback} = spec, subject, opts) do
    org_id = if needs_org_lock?(spec), do: Keyword.fetch!(opts, :organization_id)
    subject_key = Keyword.get(opts, :key) || spec.lock_key.(subject)
    stream_opts = Keyword.take(opts, [:organization_id])

    AfterCommit.transact(
      fn ->
        with :ok <- try_lock_org_now(Repo, spec, org_id),
             :ok <- try_advisory_lock(Repo, subject_key) do
          case stream(spec, subject, Repo, stream_opts) do
            [] ->
              {:error, :empty_stream}

            stream ->
              with {:ok, rebuilt} <- run_rebuild(callback, subject, stream) do
                announce_rebuild(spec, subject, stream, opts)
                {:ok, rebuilt}
              end
          end
        end
      end,
      Keyword.take(opts, [:timeout])
    )
  end

  # The org the hint rides on: the caller's, or the one every row of this
  # stream shares. See "It announces, like an append" above for the third
  # case — a ledger whose events carry no org at all, rebuilt without one.
  @doc "The hint a rebuild broadcasts, for a projection rewritten from `stream` with no new fact."
  def announce_rebuild(spec, subject, stream, opts) do
    case Keyword.get(opts, :organization_id) || stream_org_id(spec, stream) do
      nil -> :ok
      org_id -> announce(spec, subject, org_id, stream, opts)
    end
  end

  defp stream_org_id(%Spec{org_column: nil}, _stream), do: nil

  defp stream_org_id(%Spec{org_column: column}, stream),
    do: stream |> List.last() |> Map.fetch!(column)

  # `run_projection/5`'s two arities, kept for the rebuild path: a projection
  # that ignores its subject and its rows and re-derives everything from source
  # is written as `fn repo -> ... end` in three places.
  defp run_rebuild(fun, subject, stream) when is_function(fun, 3), do: fun.(Repo, subject, stream)
  defp run_rebuild(fun, _subject, _stream) when is_function(fun, 1), do: fun.(Repo)

  @doc """
  Every subject this ledger holds events for in one organization.

  `spec.subjects` when the spec declares one — a ledger whose events
  table has no org column reads its off the parent table.
  Otherwise `SELECT DISTINCT` over the subject columns of the ledger's own
  table. A spec with neither has no way to answer and says so.
  """
  @spec subjects(Spec.t(), String.t(), Ecto.Repo.t()) :: [subject()]
  def subjects(spec, org_id, repo \\ Repo)

  def subjects(%Spec{subjects: fun}, org_id, repo) when is_function(fun, 2),
    do: fun.(repo, org_id)

  def subjects(%Spec{org_column: nil} = spec, _org_id, _repo) do
    raise ArgumentError,
          "Sixnet.Ledger: #{Spec.table(spec)} has no organization column, so its " <>
            "subjects cannot be listed from its own rows. Give the spec a " <>
            "`subjects: fn repo, org_id -> [subject] end` that reads the parent table."
  end

  def subjects(%Spec{} = spec, org_id, repo) do
    fields = Spec.subject_fields(spec)
    org_column = spec.org_column

    repo.all(
      from(row in spec.schema,
        where: field(row, ^org_column) == ^org_id,
        distinct: true,
        select: map(row, ^fields)
      )
    )
    |> Enum.map(&to_subject(fields, &1))
  end

  defp to_subject([field], row), do: Map.fetch!(row, field)
  defp to_subject(fields, row), do: fields |> Enum.map(&Map.fetch!(row, &1)) |> List.to_tuple()

  @doc """
  Rebuilds every subject this ledger holds for one organization.

  Returns `%{rebuilt: count, failed: [{subject, reason}]}` — one subject's
  failure is that subject's, and the rest still rebuild.

  **One transaction per subject, not one for the run.** An org-long
  transaction would hold the org advisory lock throughout, which reads well
  until a subject fails: a nested `Repo.transact` frame returning `{:error,
  _}` rolls back the ENCLOSING transaction (see "Transactions" above, and
  `DBConnection.transaction/3`, which ignores `mode: :savepoint` on a nested
  frame), so every subject rebuilt before it would silently disappear while
  the tally still claimed them. A count that can be a lie is worse than a lock
  held per subject.

  So each subject takes the org lock and its own, both with
  `pg_try_advisory_xact_lock`, and a subject with a writer in flight is
  reported `{subject, :busy}` rather than queued behind it. A subject that
  gains its first event mid-run is simply not in the list this started from.

  An operator's tool, like `rebuild/3`, and for the same reason — read its
  "Busy is not a queue" section first.
  """
  @spec rebuild_org(Spec.t(), String.t(), keyword()) :: %{
          rebuilt: non_neg_integer(),
          failed: [{subject(), term()}]
        }
  def rebuild_org(%Spec{} = spec, org_id, opts \\ []) do
    subject_opts = Keyword.put(opts, :organization_id, org_id)

    tally =
      spec
      |> subjects(org_id)
      |> Enum.reduce(%{rebuilt: 0, failed: []}, fn subject, tally ->
        case rebuild(spec, subject, subject_opts) do
          {:ok, _rebuilt} -> %{tally | rebuilt: tally.rebuilt + 1}
          {:error, reason} -> %{tally | failed: [{subject, reason} | tally.failed]}
        end
      end)

    %{tally | failed: Enum.reverse(tally.failed)}
  end

  # ── internals ──

  defp put_org_filter(filters, _spec, nil), do: filters
  defp put_org_filter(filters, %Spec{org_column: nil}, _org_id), do: filters

  defp put_org_filter(filters, %Spec{org_column: column}, org_id),
    do: Map.put(filters, column, org_id)

  defp lock_org_step(multi, %Spec{org_seq: false, org_lock: false}, _opts), do: multi

  defp lock_org_step(multi, %Spec{} = spec, opts) do
    org_id = Keyword.fetch!(opts, :organization_id)
    key = spec.org_lock_key.(org_id)

    Multi.run(multi, :ledger_lock_org, fn repo, _changes ->
      with :ok <- advisory_lock(repo, key), do: {:ok, org_id}
    end)
  end

  defp lock_subject_step(multi, %Spec{} = spec, subject, opts) do
    key = Keyword.get(opts, :key) || spec.lock_key.(subject)

    Multi.run(multi, :ledger_lock_subject, fn repo, _changes ->
      with :ok <- advisory_lock(repo, key), do: {:ok, key}
    end)
  end

  defp do_append(repo, spec, subject, actor, events, opts) do
    org_id = fetch_org_id(spec, opts)

    events =
      Enum.map(events, fn event ->
        reject_owned_keys!(spec, event |> atomize() |> mark_nul(spec))
      end)

    locking_spec = resolve_org_lock(spec, events)

    with :ok <- lock_org_now(repo, locking_spec, org_id),
         :ok <- advisory_lock(repo, Keyword.get(opts, :key) || spec.lock_key.(subject)) do
      last_seq = Keyword.get_lazy(opts, :last_seq, fn -> last_seq(repo, spec, subject) end)
      last_org_seq = if spec.org_seq, do: last_org_seq(repo, spec, org_id)
      base = base_attrs(spec, subject, org_id, actor, opts)

      with {:ok, appended} <- insert_events(repo, spec, base, events, last_seq, last_org_seq),
           {:ok, projected} <- run_projection(repo, spec, subject, appended, opts),
           :ok <- run_alert(repo, spec, appended, opts) do
        announce(spec, subject, org_id, appended, opts)
        {:ok, appended, projected}
      end
    end
  end

  # A spec with an org column or an org cursor cannot append without one:
  # `Keyword.get` would write an orgless row and silently drop the hint, and
  # an `org_seq` spec would compare `organization_id` with `nil`. `lock/4`
  # already fetches it this way — a caller must not get further with `lock/4`
  # than with `append/5`. Only an explicitly orgless spec may omit it.
  defp fetch_org_id(%Spec{org_seq: false, org_column: nil}, opts),
    do: Keyword.get(opts, :organization_id)

  defp fetch_org_id(%Spec{}, opts), do: Keyword.fetch!(opts, :organization_id)

  defp lock_org_now(_repo, %Spec{org_seq: false, org_lock: false}, _org_id), do: :ok
  defp lock_org_now(repo, spec, org_id), do: advisory_lock(repo, spec.org_lock_key.(org_id))

  defp base_attrs(spec, subject, org_id, actor, opts) do
    spec
    |> Spec.subject_attrs(subject)
    |> put_org(spec, org_id)
    |> Map.merge(actor_attrs(spec, actor, opts))
    |> Map.merge(causality_attrs(spec, actor, opts))
  end

  defp put_org(attrs, %Spec{org_column: nil}, _org_id), do: attrs
  defp put_org(attrs, %Spec{org_column: column}, org_id), do: Map.put(attrs, column, org_id)

  @doc """
  The causality columns this append writes, and what it writes into them.

  `%{}` for a spec that maps neither column. The actor supplies both ids when
  it has them, and either is overridden by an explicit `:correlation_id` /
  `:causation_id` option, which is how a caller stamps a cause the actor does
  not carry.
  """
  @spec causality_attrs(Spec.t(), actor(), keyword()) :: map()
  def causality_attrs(%Spec{} = spec, actor, opts \\ []) do
    ids = causality_ids(actor, opts)

    spec
    |> Spec.causality_columns()
    |> Map.new(fn {role, column} -> {column, Map.fetch!(ids, role)} end)
  end

  @doc """
  The severity columns this append writes for one event, and what it writes.

  `%{}` for a spec with no `severity:` map — most of them. Otherwise the
  event's type is looked up in the spec's table: the severity is the table's
  and nobody else's, and the routes are the table's unioned with whatever the
  event itself carries. A type the table does not know writes a nil severity,
  which is a changeset error the caller can read rather than a crash.
  """
  @spec severity_attrs(Spec.t(), map()) :: map()
  def severity_attrs(spec, attrs)

  def severity_attrs(%Spec{severity: nil}, _attrs), do: %{}

  def severity_attrs(%Spec{severity: severity} = spec, attrs) do
    found = Spec.severity_def(spec, Map.get(attrs, severity.type_column))

    %{severity.column => found.severity}
    |> put_routes(severity.routes, found.routes, Map.get(attrs, severity.routes))
  end

  defp put_routes(attrs, nil, _defaults, _asked), do: attrs

  defp put_routes(attrs, column, defaults, asked) do
    Map.put(attrs, column, Enum.uniq(defaults ++ Enum.map(asked || [], &to_string/1)))
  end

  defp causality_ids(actor, opts) do
    %{
      correlation_id: Keyword.get(opts, :correlation_id) || scope_field(actor, :correlation_id),
      causation_id: Keyword.get(opts, :causation_id) || scope_field(actor, :causation_id)
    }
  end

  defp scope_field(%Actor{} = actor, field), do: Map.fetch!(actor, field)
  defp scope_field(nil, _field), do: nil

  # A ledger holds a SNAPSHOT of its actor, not a reference: the display is
  # what the actor was called when they acted.
  defp actor_attrs(%Spec{actor: columns}, actor, opts) do
    [
      {columns.kind, actor && actor.kind},
      {columns.subject_id, actor && actor.id},
      {columns.display, Keyword.get(opts, :display, actor && actor.display)},
      {columns.blob, actor && Actor.to_map(actor)}
    ]
    |> Enum.reject(fn {column, _value} -> is_nil(column) end)
    |> Map.new()
  end

  # One `max(org_seq)` read per append, not per event: the org advisory lock is
  # still held, so no other writer in this org can be allocating one right now.
  defp insert_events(repo, spec, base, events, last_seq, last_org_seq) do
    events
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, fn {attrs, offset}, {:ok, acc} ->
      # `base` merges LAST. The ledger's own columns — subject, org, actor —
      # are not defaults a caller may refine; they describe the lock this row
      # was written under, and a row that disagrees with its lock is a row in
      # the wrong stream. `reject_owned_keys!/2` has already refused the attrs
      # that would collide, so this order is the second wall, not the first.
      # Severity is per EVENT, not per append — it is read from this event's
      # own type — so it is merged here rather than folded into `base`.
      attrs =
        attrs
        |> Map.merge(severity_attrs(spec, attrs))
        |> Map.merge(base)
        |> Map.put(spec.seq_column, last_seq + offset)
        |> put_org_seq(last_org_seq, offset)

      case repo.insert(spec.changeset.(struct(spec.schema), attrs)) do
        {:ok, row} -> {:cont, {:ok, [row | acc]}}
        {:error, %Ecto.Changeset{} = changeset} -> {:halt, {:error, changeset}}
      end
    end)
    |> case do
      {:ok, rows} -> {:ok, Enum.reverse(rows)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp put_org_seq(attrs, nil, _offset), do: attrs

  defp put_org_seq(attrs, last_org_seq, offset),
    do: Map.put(attrs, :org_seq, last_org_seq + offset)

  # An event's attrs describe the event. The subject, the org, the seq and the
  # actor snapshot describe the append, and `append/5` derives all four from
  # arguments it has already locked and read under. A caller supplying one is
  # asking for a row that contradicts its own lock — `record_activity(case_a,
  # p, %{case_id: case_b.id})` takes A's advisory lock, reads A's `max(seq)`,
  # and inserts the row into B's stream at a seq B never allocated. That is a
  # corrupt stream, and silently letting the caller's key win is how it
  # happens, so say so instead.
  defp reject_owned_keys!(spec, attrs) do
    owned = Spec.owned_keys(spec)

    case attrs |> Map.keys() |> Enum.filter(&MapSet.member?(owned, &1)) |> Enum.sort() do
      [] ->
        attrs

      keys ->
        raise ArgumentError,
              "Sixnet.Ledger: #{Spec.table(spec)} owns " <>
                "#{Enum.map_join(keys, ", ", &inspect/1)} — an event's attrs may not " <>
                "set them. The ledger derives the subject, the organization, the " <>
                "sequence and the actor snapshot from the arguments it locked and " <>
                "sequenced on; pass them there instead."
    end
  end

  defp atomize(attrs) do
    Map.new(attrs, fn
      {key, value} when is_atom(key) -> {key, value}
      {key, value} when is_binary(key) -> {String.to_existing_atom(key), value}
    end)
  end

  # Postgres holds no U+0000 in `text` or `jsonb`, and the facts an app or a
  # model writes carry whatever bytes a tool printed. A fact the database will
  # not take is not merely lost: the insert raises, the writer dies, and an app
  # whose queue is contiguous resends the same batch every backoff, for ever
  # (ELIXIR-4J). So each NUL in a text or map attr becomes U+FFFD here, at the
  # one door onto the table — the mark Unicode reserves for a character that
  # could not be represented — and the fact is kept. Only attrs the schema
  # types as text or JSON are touched: a binary id is bytes, not words.
  defp mark_nul(attrs, %Spec{schema: schema}) do
    Map.new(attrs, fn {key, value} -> {key, mark_nul_in(schema.__schema__(:type, key), value)} end)
  end

  @textual [:string, :map, {:array, :string}, {:array, :map}]

  defp mark_nul_in(type, value) when type in @textual, do: mark_nul_in(value)
  defp mark_nul_in(_type, value), do: value

  @doc """
  `value` as the ledger will store it: each U+0000 in a string, or in a
  string inside a map or list (including map keys), becomes U+FFFD. For a
  caller that compares what it would append with what was stored, or projects
  text from binary evidence. The last key in term order wins, so a key that
  needed no mark keeps its value.
  """
  @spec mark_nul_in(term()) :: term()
  def mark_nul_in(%{} = map) when not is_struct(map) do
    map
    |> Enum.sort()
    |> Map.new(fn {key, value} -> {mark_nul_in(key), mark_nul_in(value)} end)
  end

  def mark_nul_in(list) when is_list(list), do: Enum.map(list, &mark_nul_in/1)
  def mark_nul_in(text) when is_binary(text), do: String.replace(text, <<0>>, "\uFFFD")
  def mark_nul_in(other), do: other

  defp run_projection(repo, spec, subject, appended, opts) do
    case Keyword.get(opts, :projection, spec.projection) do
      nil -> {:ok, :audit_only}
      false -> {:ok, :skipped}
      fun when is_function(fun, 3) -> fun.(repo, subject, appended)
      fun when is_function(fun, 1) -> fun.(repo)
    end
  end

  # Inside the transaction, after the projection: an alert for an event that
  # rolled back must never be sent, and the `Oban.insert` this position holds
  # today is a transactional outbox for exactly that reason. A callback that
  # answers `{:error, _}` rolls the append back with it.
  defp run_alert(repo, spec, appended, opts) do
    if Keyword.get(opts, :alert, true), do: run_alert(repo, spec, appended), else: :ok
  end

  defp run_alert(_repo, %Spec{alert: nil}, _appended), do: :ok

  defp run_alert(repo, %Spec{alert: fun}, appended) when is_function(fun, 2),
    do: fun.(repo, appended)

  defp announce(spec, subject, org_id, appended, opts) do
    if Keyword.get(opts, :broadcast, spec.broadcast) do
      announce(spec, subject, org_id, appended)
    else
      :ok
    end
  end

  defp announce(%Spec{broadcast: false}, _subject, _org_id, _appended), do: :ok
  defp announce(_spec, _subject, _org_id, []), do: :ok

  # A hint is broadcast on the org's topic and nowhere else, so an orgless one
  # cannot be sent — it can only be dropped. Silently dropping it is the worst
  # of the three outcomes: the rows commit, no listener hears, and its copy
  # sits stale with nothing in the logs. Only a spec with neither an org column nor
  # an org cursor can even reach this (`fetch_org_id/2` raises for the rest),
  # and such a spec reads the org off its parent and passes it. A caller that
  # forgets is a bug, and says so here.
  defp announce(spec, _subject, nil, _appended) do
    raise ArgumentError,
          "Sixnet.Ledger: #{Spec.table(spec)} broadcasts an invalidation hint, " <>
            "but this append passed no :organization_id — the hint is org-scoped " <>
            "and would be dropped without a trace. Pass organization_id:, or " <>
            "append with broadcast: false."
  end

  defp announce(spec, subject, org_id, appended) do
    table = Spec.broadcast_table(spec, subject)
    metadata = Map.merge(cursor_metadata(spec, appended), Spec.subject_metadata(spec, subject))

    AfterCommit.run(
      fn ->
        Events.changed(org_id, table, :insert,
          id: Spec.broadcast_id(spec, subject),
          source: spec.source,
          metadata: metadata
        )
      end,
      key: {table, subject}
    )

    :ok
  end

  defp cursor_metadata(%Spec{org_seq: false}, _appended), do: %{}

  defp cursor_metadata(%Spec{}, appended) do
    %{cursor: appended |> Enum.map(& &1.org_seq) |> Enum.max()}
  end

  defp try_lock_org_now(_repo, %Spec{org_seq: false, org_lock: false}, _org_id), do: :ok

  defp try_lock_org_now(repo, spec, org_id),
    do: try_advisory_lock(repo, spec.org_lock_key.(org_id))

  # `pg_try_advisory_xact_lock` is re-entrant the same way its blocking twin
  # is: a session that already holds the key takes it again and gets `true`.
  # So `rebuild_org/3` holding the org key does not lock out the per-subject
  # rebuilds it is running underneath it.
  defp try_advisory_lock(repo, key) do
    case Ecto.Adapters.SQL.query(
           repo,
           "SELECT pg_try_advisory_xact_lock(hashtextextended($1::text, 0))",
           [key]
         ) do
      {:ok, %{rows: [[true]]}} -> :ok
      {:ok, %{rows: [[false]]}} -> {:error, :busy}
      {:error, reason} -> {:error, reason}
    end
  end

  defp advisory_lock(repo, key) do
    case Ecto.Adapters.SQL.query(
           repo,
           "SELECT pg_advisory_xact_lock(hashtextextended($1::text, 0))",
           [key]
         ) do
      {:ok, _result} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp last_seq(repo, spec, subject) do
    filters = spec |> Spec.subject_attrs(subject) |> Map.to_list()
    seq_column = spec.seq_column

    repo.one(
      from(row in spec.schema,
        where: ^filters,
        select: coalesce(max(field(row, ^seq_column)), 0)
      )
    )
  end

  defp last_org_seq(repo, spec, org_id) do
    org_column = spec.org_column

    repo.one(
      from(row in spec.schema,
        where: field(row, ^org_column) == ^org_id,
        select: coalesce(max(row.org_seq), 0)
      )
    )
  end
end
