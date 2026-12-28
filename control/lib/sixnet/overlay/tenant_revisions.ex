defmodule Sixnet.Overlay.TenantRevisions do
  @moduledoc """
  The numbers a tenant reads for the documents of a device another tenant has
  too, kept as stored facts.

  `Sixnet.Overlay.TenantView` says what the numbers are: the stored numbers
  for as long as the device's documents name no network of another tenant's,
  and from then one for each time the tenant's cut of a document changed
  (`counted/3`). This keeps them. Counting them from
  the stored revisions on every read has no end, and counting them from the
  newest few moves a tenant's numbers and times with every write of the other
  tenant's once there are more than that. A row here is written once, when
  the change is stored, and says the same from then on.

  ## What is written, and when

  `record/3` is called by `Sixnet.Overlay.Render.Store` for every World and
  config it stores, in the transaction that stores it and under its lock. For
  a device that more than one tenant has ever claimed it adds a
  `Sixnet.Overlay.TenantRevision` for each tenant whose cut the new revision
  changed, by `Sixnet.Overlay.TenantView.counts?/3`, and for a tenant whose
  numbers are still the stored ones, whatever the revision changed. It moves the
  `Sixnet.Overlay.TenantRevisionMark` of the device and document to the new
  revision. The rows and the mark are written together or not at all.

  A device one tenant has is read by its stored numbers and has neither rows
  nor a mark, and a write to it adds nothing. "Ever" is by the claims, which
  are never deleted, so a device keeps its rows after the other tenant lets
  it go.

  ## A device with revisions nobody numbered

  The mark is how that is known: a stored revision that changes no tenant's
  cut adds no row, so the rows cannot say how far they go. A device's rows
  are **complete** for a document when its mark is the document's newest
  stored revision. They are not when

    * a second tenant claimed the device and nothing has been stored since;
    * its history is from before these tables; or
    * a release from before these tables, running beside this one, stored a
      revision. It writes no row and moves no mark.

  Then two things happen, and neither is a write on a read:

    * A read (`read/3`, `newest/3`) answers `:behind`, and
      `Sixnet.Overlay.TenantView` counts from the device's whole stored
      history, as it would with no table. The answer is the one complete rows
      would give.
    * The next write to the device finds the mark is not at the revision
      before its own, and `fill/5` writes the rows of both its documents
      again from the whole stored history, the new revision included, and
      moves both marks. Both, whichever the write stored: a write of a World
      alone would otherwise leave the config read from its whole history
      until a config was next stored. `fill_all/0` does that for every such
      device, each in a transaction of its own, for an operator to run when
      the tables are new.

  Filling reads every stored revision of the document, inside the render
  transaction and so under the installation's one render lock. It happens
  once for a device. The rows a fill writes are the rows appending would have
  written, since both ask `Sixnet.Overlay.TenantView` the same question of
  the same documents.

  A write does not fill a document with more stored revisions than
  `fill_limit/0`. A query in a render has fifteen seconds, and a write that
  ran past it would fail the render, for that device at every try. Such a
  document keeps its mark behind and is read from its whole history, and each
  write that finds it so logs a warning that names `fill_all/0`'s release
  command, which fills a history of any length with thirty minutes for each
  query.

  That holds because a tenant's cut of a stored document does not change
  with time. It is cut by the tenant's networks and by which tenant enrolled
  the node (`Sixnet.Overlay.NodeClaims.enroller/1`, the earliest claim). A
  network's row is never deleted, and a new network is in no revision stored
  before it.

  It holds for one release. The cut is code, and a release that changes it
  numbers by the new one while the rows it finds were numbered by the old.
  Showing every World in one shape was such a change
  (`Sixnet.Overlay.TenantView`, "The shape of the World"): before it a change
  of shape alone was given a number. Keeping the stored numbers of what was
  stored while a device was one tenant's alone was another: before it that
  tenant was numbered by its cut from the first, to lower numbers. An append
  goes on from the newest row whichever numbered it, so such rows stay as
  they are and the tenant's numbers go up from them. Rows kept from before a change to the
  cut have to be filled again, and `fill_all/0` leaves a device whose rows
  are complete as it is.

  ## What still reads a stored revision

  A tenant's number and its time are in the row, so they stay as they are
  whatever becomes of the stored revision. Three things read stored revisions
  by a row: the document itself, which is cut from the stored revision when
  it is read; an append, which compares the new revision with the stored
  revision of the tenant's newest row; and a fill, which reads them all.
  So `Sixnet.Overlay.Render.Store.prune_revisions/2` prunes nothing of a
  node more than one tenant has ever claimed.
  """

  import Ecto.Query

  alias Sixnet.Overlay.NodeClaims
  alias Sixnet.Overlay.NodeConfigRevision
  alias Sixnet.Overlay.Render.Store
  alias Sixnet.Overlay.TenantRevision
  alias Sixnet.Overlay.TenantRevisionMark
  alias Sixnet.Overlay.TenantView
  alias Sixnet.Overlay.WorldRevision
  alias Sixnet.Repo

  require Logger

  @type document :: :world | :config

  @typedoc "A stored revision, as much of it as numbering and reading need."
  @type stored :: %{
          revision: pos_integer(),
          renderer_version: pos_integer(),
          rendered: map(),
          at: DateTime.t()
        }

  @typedoc "A tenant's cut of a document, and whether a document names another tenant's network."
  @type view :: %{
          cut: (document(), map() -> map()),
          others?: (document(), map() -> boolean())
        }

  @typedoc "What is known of a tenant's revision: its row, none, or that the rows are not complete."
  @type known :: {:ok, TenantRevision.t() | nil} | :behind

  @documents [:world, :config]

  # Rows in one insert. Each has six values, and a statement takes 65,535.
  @chunk 5_000

  # The longest history a write fills. Measured on a laptop with documents of
  # 1.3 and 1.9 kB: a write that fills took about 0.8 s at 5,000 stored
  # revisions of each document and 6.5 s at 25,000, against the fifteen
  # seconds a query gets. At this length a machine several times slower still
  # finishes.
  @fill_limit 5_000

  # What the release command gives one device. It is no render, and waits for
  # no caller.
  @release_fill_ms :timer.minutes(30)

  ## Writing

  @doc """
  Numbers a revision the store has just written, for each tenant it changes
  the document for. Nothing for a device one tenant has. See the moduledoc.

  **Inside the transaction that stored the revision**, under the render lock:
  the newest rows it reads and the rows it adds must not be separable.
  """
  @spec record(Ecto.Repo.t(), document(), WorldRevision.t() | NodeConfigRevision.t()) :: :ok
  def record(repo, document, %{node_id: node_id, revision: revision} = written) do
    case tenants(node_id) do
      [] ->
        :ok

      tenants ->
        if through(repo, node_id, document) == revision - 1 do
          append(repo, document, written, tenants)
          mark(repo, node_id, document, revision)
        else
          catch_up(repo, node_id, tenants)
        end
    end
  end

  # The device has stored revisions nobody numbered. Both its documents are
  # filled, and not only the one being written: a write of a World alone
  # would leave the config behind, and the device read from its whole history
  # until a config was next written.
  #
  # A document with more stored revisions than `@fill_limit` is left as it
  # is, with its mark behind. Filling reads them all, in the render
  # transaction and under the lock every render takes, and a query here gets
  # fifteen seconds. It is read from its whole history, to the same answers,
  # until an operator fills it.
  defp catch_up(repo, node_id, tenants) do
    for document <- @documents,
        newest = newest_stored(repo, document, node_id),
        through(repo, node_id, document) != newest do
      if stored_count(repo, document, node_id) > @fill_limit do
        Logger.warning(
          "tenant revisions not filled in a render: the #{document} of node #{node_id} has " <>
            "more than #{@fill_limit} stored revisions. It is read from all of them until " <>
            "`Sixnet.Release.fill_tenant_revisions/0` is run."
        )
      else
        fill(repo, node_id, document, tenants)
        mark(repo, node_id, document, newest)
      end
    end

    :ok
  end

  defp stored_count(repo, document, node_id),
    do: repo.aggregate(from(row in schema(document), where: row.node_id == ^node_id), :count)

  # The tenants to number for: those that have ever claimed the node, where
  # more than one owner has. A claim with no tenant is an owner too, which is
  # how `NodeClaims.another?/2` counts, and is numbered for nobody.
  defp tenants(node_id) do
    case NodeClaims.claimants(node_id) do
      [_one, _other | _rest] = claimants -> Enum.reject(claimants, &is_nil/1)
      _alone -> []
    end
  end

  defp through(repo, node_id, document) do
    repo.one(
      from(mark in TenantRevisionMark,
        where: mark.node_id == ^node_id and mark.document == ^document,
        select: mark.through
      )
    )
  end

  defp mark(repo, node_id, document, through) do
    repo.insert!(%TenantRevisionMark{node_id: node_id, document: document, through: through},
      on_conflict: {:replace, [:through]},
      conflict_target: [:node_id, :document]
    )

    :ok
  end

  # One more row for each tenant the new revision counts for: by its cut,
  # against the one its newest row counted, or by its stored number where the
  # device is still the tenant's alone as far as its documents say.
  defp append(repo, document, %{node_id: node_id} = written, tenants) do
    newest = Map.new(tenants, &{&1, latest(repo, node_id, &1, document)})
    counted = for {_tenant_id, %TenantRevision{stored_revision: at}} <- newest, do: at
    counted = stored(repo, document, node_id, counted)

    rows =
      Enum.flat_map(cuts(node_id, tenants), fn {tenant_id, view} ->
        last = newest[tenant_id]
        before = last && view.cut.(document, Map.fetch!(counted, last.stored_revision).rendered)

        cond do
          # A tenant with no row yet starts at 1. Were this not the first
          # stored revision, the tenant would have a row: a tenant the
          # device is alone with has one for every stored revision.
          TenantView.counts?(document, before, view.cut.(document, written.rendered)) ->
            [row(node_id, tenant_id, document, if(last, do: last.number + 1, else: 1), written)]

          alone?(repo, document, written, last, view) ->
            [row(node_id, tenant_id, document, written.revision, written)]

          true ->
            []
        end
      end)

    repo.insert_all(TenantRevision, rows)
    :ok
  end

  # Whether no stored revision of the document up to this one names another
  # tenant's network. Only a tenant numbered one for one so far can be: every
  # revision counts while it is so. The rows cannot say that it is, since a
  # tenant whose every revision changed its cut is numbered the same, so the
  # stored revisions before this one are asked. That is rare: it is asked
  # only of a revision that changes nothing in the tenant's cut.
  defp alone?(repo, document, written, last, view) do
    one_for_one? =
      case last do
        nil -> true
        row -> row.number == row.stored_revision and row.stored_revision == written.revision - 1
      end

    one_for_one? and not view.others?.(document, written.rendered) and
      not Enum.any?(named(repo, document, written), &view.others?.(document, &1))
  end

  # As much of each stored revision before this one as says whose networks it
  # names.
  defp named(repo, :world, %{node_id: node_id, revision: revision}) do
    from(row in WorldRevision,
      where: row.node_id == ^node_id and row.revision < ^revision,
      select: %{"addresses" => fragment("?->'addresses'", row.rendered)}
    )
    |> repo.all()
  end

  defp named(repo, :config, %{node_id: node_id, revision: revision}) do
    from(row in NodeConfigRevision,
      where: row.node_id == ^node_id and row.revision < ^revision,
      select: %{
        "grants" => fragment("?->'grants'", row.rendered),
        "lapsed" => fragment("?->'lapsed'", row.rendered)
      }
    )
    |> repo.all()
  end

  @doc """
  Writes a device's rows for a document again from its whole stored history,
  for these tenants, and returns how many. What was there is replaced.

  Inside a transaction that holds the render lock, like `record/3`, which
  calls it. It moves no mark: its caller does. `opts` go to each of its
  queries, which is how the release command gives one longer than a render
  has.
  """
  @spec fill(Ecto.Repo.t(), Ecto.UUID.t(), document(), [Ecto.UUID.t()], keyword()) ::
          non_neg_integer()
  def fill(repo, node_id, document, tenants, opts \\ []) do
    repo.delete_all(
      from(row in TenantRevision, where: row.node_id == ^node_id and row.document == ^document),
      opts
    )

    history = repo |> history(document, [node_id], opts) |> Map.get(node_id, [])

    rows =
      for {tenant_id, view} <- cuts(node_id, tenants),
          {revision, number} <- counted(history, document, view) do
        row(node_id, tenant_id, document, number, revision)
      end

    rows |> Enum.chunk_every(@chunk) |> Enum.each(&repo.insert_all(TenantRevision, &1, opts))
    length(rows)
  end

  @doc """
  The stored revisions that are a tenant's own, oldest first, each with the
  number the tenant reads it by. `view` is `Sixnet.Overlay.TenantView.cutter/2`'s.

  Until a stored revision names another tenant's network, each counts by its
  stored number. From the first that does, one counts where it changes the
  tenant's cut, by `Sixnet.Overlay.TenantView.counts?/3`, under the next
  number after the last.

  The one fold a fill and a read of the whole history both number by.
  """
  @spec counted([stored()], document(), view()) :: [{stored(), pos_integer()}]
  def counted(history, document, %{cut: cut, others?: others?}) do
    start = %{alone?: true, last: nil, number: 0, counted: []}

    history
    |> Enum.reduce(start, fn revision, state ->
      mine = cut.(document, revision.rendered)
      alone? = state.alone? and not others?.(document, revision.rendered)

      cond do
        alone? ->
          count(state, revision, mine, revision.revision)

        TenantView.counts?(document, state.last, mine) ->
          count(%{state | alone?: false}, revision, mine, state.number + 1)

        true ->
          %{state | alone?: false}
      end
    end)
    |> Map.fetch!(:counted)
    |> Enum.reverse()
  end

  defp count(state, revision, mine, number),
    do: %{state | last: mine, number: number, counted: [{revision, number} | state.counted]}

  # Each tenant with its view of a document, by the networks it has now and
  # whether it enrolled the node.
  defp cuts(node_id, tenants) do
    enroller = NodeClaims.enroller(node_id)
    for tenant_id <- tenants, do: {tenant_id, TenantView.cutter(tenant_id, enroller)}
  end

  defp row(node_id, tenant_id, document, number, %{revision: revision, at: at}) do
    %{
      node_id: node_id,
      tenant_id: tenant_id,
      document: document,
      number: number,
      stored_revision: revision,
      at: at
    }
  end

  defp latest(repo, node_id, tenant_id, document) do
    repo.one(
      from(row in TenantRevision,
        where: row.node_id == ^node_id and row.tenant_id == ^tenant_id,
        where: row.document == ^document,
        order_by: [desc: row.number],
        limit: 1
      )
    )
  end

  @doc "The most stored revisions of a document that a write fills. See the moduledoc."
  @spec fill_limit() :: pos_integer()
  def fill_limit, do: @fill_limit

  @doc """
  Fills every device that more than one tenant has claimed and whose rows are
  not complete, and says how many devices there are, how many were filled,
  how many rows that wrote, and which devices could not be filled, each with
  why. A device that is complete is left as it is, so a second run fills
  none.

  Each device in a transaction of its own, under the render lock, so a render
  of it waits and none is half numbered. A history of any length is filled:
  a device has thirty minutes, where a write gives up past `fill_limit/0`.
  Every render in the installation waits that long, so a device with a very
  long history is one to fill when little else is happening. A device that
  fails is rolled back and reported, and the rest are still filled.
  """
  @spec fill_all() :: %{
          devices: non_neg_integer(),
          filled: non_neg_integer(),
          rows: non_neg_integer(),
          failed: [{Ecto.UUID.t(), String.t()}]
        }
  def fill_all do
    shared = NodeClaims.shared()
    filled = Enum.map(shared, &{&1, fill_one(&1)})

    %{
      devices: length(shared),
      filled: Enum.count(filled, &match?({_node_id, {:ok, [_ | _]}}, &1)),
      rows: Enum.sum(for {_node_id, {:ok, rows}} <- filled, count <- rows, do: count),
      failed: for({node_id, {:error, why}} <- filled, do: {node_id, why})
    }
  end

  defp fill_one(node_id) do
    Repo.transact(
      fn ->
        Store.lock!(Repo)
        tenants = tenants(node_id)
        complete = complete(Repo, [node_id], @documents)

        {:ok,
         for document <- @documents, not MapSet.member?(complete, {node_id, document}) do
           rows = fill(Repo, node_id, document, tenants, timeout: @release_fill_ms)
           mark(Repo, node_id, document, newest_stored(Repo, document, node_id))
           rows
         end}
      end,
      timeout: @release_fill_ms
    )
  rescue
    # The database's own words, which name no document. Any other error by
    # its name alone: its message may quote what it could not read.
    error in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, Exception.message(error)}
    error -> {:error, inspect(error.__struct__)}
  end

  defp newest_stored(repo, document, node_id) do
    repo.one(
      from(row in schema(document),
        where: row.node_id == ^node_id,
        select: coalesce(max(row.revision), 0)
      )
    )
  end

  ## Reading

  @doc """
  What is known of both documents of a device as the tenant numbers them: its
  newest of each, or the one it numbers `revision`. `:behind` for a document
  whose rows are not complete, which is then counted from the stored history
  (`history/2`). One read, and no write.
  """
  @spec read(Ecto.UUID.t(), Ecto.UUID.t(), :current | pos_integer()) ::
          %{world: known(), config: known()}
  def read(node_id, tenant_id, revision) do
    known = known(Repo, [node_id], tenant_id, @documents, revision)
    Map.new(@documents, &{&1, Map.get(known, {node_id, &1}, :behind)})
  end

  @doc """
  The tenant's newest revision of a document for each of these devices, in one
  read. A device whose rows are not complete is not in the answer.
  """
  @spec newest([Ecto.UUID.t()], Ecto.UUID.t(), document()) ::
          %{Ecto.UUID.t() => {:ok, TenantRevision.t() | nil}}
  def newest(node_ids, tenant_id, document) do
    Repo
    |> known(node_ids, tenant_id, [document], :current)
    |> Map.new(fn {{node_id, ^document}, row} -> {node_id, row} end)
  end

  # For each device and document whose rows are complete, the tenant's row:
  # by the mark, so that a device with none, or with stored revisions past
  # it, is left out.
  defp known(repo, node_ids, tenant_id, documents, revision) do
    row =
      from(row in TenantRevision,
        where: row.node_id == parent_as(:mark).node_id,
        where: row.document == parent_as(:mark).document,
        where: row.tenant_id == ^tenant_id
      )

    row =
      case revision do
        :current -> row |> order_by([row], desc: row.number) |> limit(1)
        number -> where(row, [row], row.number == ^number)
      end

    from(mark in complete_marks(node_ids, documents),
      left_lateral_join: row in subquery(row),
      on: true,
      select: {mark.node_id, mark.document, row}
    )
    |> repo.all()
    |> Map.new(fn
      {node_id, document, %TenantRevision{number: number} = row} when is_integer(number) ->
        {{node_id, document}, {:ok, row}}

      {node_id, document, _none} ->
        {{node_id, document}, {:ok, nil}}
    end)
  end

  defp complete(repo, node_ids, documents) do
    from(mark in complete_marks(node_ids, documents), select: {mark.node_id, mark.document})
    |> repo.all()
    |> MapSet.new()
  end

  # The marks that are at their document's newest stored revision.
  defp complete_marks(node_ids, documents) do
    from(mark in TenantRevisionMark,
      as: :mark,
      where: mark.node_id in ^node_ids and mark.document in ^documents,
      where:
        mark.through >=
          fragment(
            """
            CASE ? WHEN 'world'
            THEN (SELECT coalesce(max(w.revision), 0) FROM world_revisions w WHERE w.node_id = ?)
            ELSE (SELECT coalesce(max(c.revision), 0) FROM node_config_revisions c WHERE c.node_id = ?)
            END
            """,
            mark.document,
            mark.node_id,
            mark.node_id
          )
    )
  end

  @doc "These stored revisions of a device's document, by their numbers."
  @spec stored(Ecto.Repo.t(), document(), Ecto.UUID.t(), [pos_integer()]) ::
          %{pos_integer() => stored()}
  def stored(repo \\ Repo, document, node_id, revisions)

  def stored(_repo, _document, _node_id, []), do: %{}

  def stored(repo, document, node_id, revisions) do
    from(row in schema(document),
      where: row.node_id == ^node_id and row.revision in ^revisions,
      select: {row.revision, map(row, [:revision, :renderer_version, :rendered, :at])}
    )
    |> repo.all()
    |> Map.new()
  end

  @doc """
  Every stored revision of a document for each of these devices, oldest
  first: what a device whose rows are not complete is counted from. It has no
  end, which is why it is not how a complete one is read.
  """
  @spec history(Ecto.Repo.t(), document(), [Ecto.UUID.t()], keyword()) ::
          %{Ecto.UUID.t() => [stored()]}
  def history(repo \\ Repo, document, node_ids, opts \\ []) do
    from(row in schema(document),
      where: row.node_id in ^node_ids,
      order_by: [row.node_id, row.revision],
      select: {row.node_id, map(row, [:revision, :renderer_version, :rendered, :at])}
    )
    |> repo.all(opts)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  defp schema(:world), do: WorldRevision
  defp schema(:config), do: NodeConfigRevision
end
