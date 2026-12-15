defmodule Sixnet.Events.Feed do
  @moduledoc """
  The events a tenant reads back by cursor, however long it was away.

  `Sixnet.Events` tells whoever is listening now. This keeps the same hint as
  a row, written in the transaction that made the change: the two commit
  together, so a change is never missing from the feed and the feed never
  names a change that was rolled back. An event says which record changed and
  not what it became; the reader asks the API for that, so one read late or
  twice does no harm.

  ## Why a position is given when the feed is read

  A cursor is only safe if nothing can appear behind it. A number taken when
  the row is written does not give that: two writers take 5 and 6, 6 commits
  first, a reader moves past it, and 5 then commits where that reader will
  never look.

  So a row is written without a position. A read numbers the rows committed
  by then, one reader of a tenant at a time, and commits the numbers before it
  answers. A row committed later is numbered later, always past every cursor
  already given out. Writers take no lock for this, so it adds nothing to the
  order in `Sixnet.Overlay`.

  Positions count one tenant's events, so a cursor tells a tenant nothing
  about how busy another is.
  """

  import Ecto.Query

  alias Phoenix.PubSub
  alias Sixnet.AfterCommit
  alias Sixnet.Events.Event
  alias Sixnet.Overlay.Network
  alias Sixnet.Repo
  alias Sixnet.Tenants.Tenant

  @max_limit 500

  # Rows numbered by one read. No smaller than a page, so a reader at the end
  # of the numbered rows is never told there is nothing more while there is.
  @numbered_at_once 1_000

  @doc "The most events one read answers."
  @spec max_limit() :: pos_integer()
  def max_limit, do: @max_limit

  @doc """
  Records that a record in a network changed. Call it in the transaction that
  changed it. A network no tenant owns, the platform's, records nothing.
  """
  @spec record(Ecto.UUID.t(), String.t(), Ecto.UUID.t() | nil) :: :ok
  def record(network_id, resource, record_id) do
    now = DateTime.utc_now()

    rows =
      from(n in Network,
        where: n.id == ^network_id and not is_nil(n.tenant_id),
        select: %{
          tenant_id: n.tenant_id,
          network_id: n.id,
          resource: ^resource,
          record_id: type(^record_id, :binary_id),
          occurred_at: ^now
        }
      )

    {_count, recorded} = Repo.insert_all(Event, rows, returning: [:tenant_id])

    for %Event{tenant_id: tenant_id} <- recorded do
      AfterCommit.run(
        fn ->
          PubSub.broadcast(Sixnet.PubSub, topic(tenant_id), {:events_recorded, tenant_id})
        end,
        key: {__MODULE__, tenant_id}
      )
    end

    :ok
  end

  @doc """
  The tenant's events after `cursor`, oldest first. `0` is the beginning.

  A cursor past the last event is `{:error, :unknown_cursor}`: this database
  never gave it out, so it was restored to an earlier time. Answering "nothing
  new" would hide every event until the numbers caught up.
  """
  @spec read(Tenant.t(), non_neg_integer(), pos_integer()) ::
          {:ok, [Event.t()]} | {:error, :unknown_cursor}
  def read(%Tenant{id: tenant_id}, cursor, limit) when limit in 1..@max_limit do
    if unnumbered?(tenant_id), do: number(tenant_id)

    events =
      Repo.all(
        from(e in Event,
          where: e.tenant_id == ^tenant_id and e.position > ^cursor,
          order_by: e.position,
          limit: ^limit
        )
      )

    if events == [] and cursor > last_position(tenant_id),
      do: {:error, :unknown_cursor},
      else: {:ok, events}
  end

  @doc "`read/3`, waiting up to `wait_ms` for an event when there is none yet."
  @spec await(Tenant.t(), non_neg_integer(), pos_integer(), non_neg_integer()) ::
          {:ok, [Event.t()]} | {:error, :unknown_cursor}
  def await(%Tenant{} = tenant, cursor, limit, 0), do: read(tenant, cursor, limit)

  def await(%Tenant{id: tenant_id} = tenant, cursor, limit, wait_ms) do
    # Before the first read, so an event committed after it still wakes this.
    :ok = PubSub.subscribe(Sixnet.PubSub, topic(tenant_id))
    result = poll(tenant, cursor, limit, System.monotonic_time(:millisecond) + wait_ms)
    :ok = PubSub.unsubscribe(Sixnet.PubSub, topic(tenant_id))
    # The process serves the connection's next request too.
    drain(tenant_id)
    result
  end

  defp poll(%Tenant{id: tenant_id} = tenant, cursor, limit, deadline) do
    with {:ok, []} <- read(tenant, cursor, limit) do
      receive do
        {:events_recorded, ^tenant_id} -> poll(tenant, cursor, limit, deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) -> {:ok, []}
      end
    end
  end

  defp drain(tenant_id) do
    receive do
      {:events_recorded, ^tenant_id} -> drain(tenant_id)
    after
      0 -> :ok
    end
  end

  defp topic(tenant_id), do: "tenant_events:#{tenant_id}"

  defp unnumbered?(tenant_id),
    do: Repo.exists?(from(e in Event, where: e.tenant_id == ^tenant_id and is_nil(e.position)))

  # The lock is its own statement: the update's snapshot is then taken after
  # the reader before this one has committed, and sees its numbers.
  defp number(tenant_id) do
    {:ok, _result} =
      Repo.transact(fn ->
        Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1::text, 0))", [
          "events:" <> tenant_id
        ])

        unnumbered =
          from(e in Event,
            where: e.tenant_id == ^tenant_id and is_nil(e.position),
            order_by: e.id,
            limit: @numbered_at_once,
            select: %{id: e.id, nth: over(row_number(), order_by: e.id)}
          )

        last = last_position(tenant_id)

        {:ok,
         Repo.update_all(
           from(e in Event,
             join: u in subquery(unnumbered),
             on: u.id == e.id,
             update: [set: [position: ^last + u.nth]]
           ),
           []
         )}
      end)
  end

  defp last_position(tenant_id) do
    Repo.one(from(e in Event, where: e.tenant_id == ^tenant_id, select: max(e.position))) || 0
  end
end
