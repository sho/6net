defmodule Sixnet.Overlay.Traffic.Live do
  @moduledoc """
  One organization's live 6net bytes (design "Server ingest").

  It holds three things:

    * **the ring** — the last fifteen minutes of per-second observations
      (`Sixnet.Overlay.Traffic.Window`),
      `second => %{{reporter_node_id, peer_address} => cell}`. It is the live
      graph's memory and the ingest's dedupe window (A2): the connector
      resends a batch whose answer it lost, and a second already in the ring
      counts once. The ring outlasts the connector's 120-second buffer, so
      only a restart of this process reopens the window.
    * **the minute accumulators** — `{minute, reporter, address} => sums`,
      written to `overlay_traffic` once a minute for every finished minute,
      and in full on terminate. A write ADDS (`Store.add/1`), so a late second
      for a written minute becomes a second small write merged into the first.
    * **the watchers** — channel processes, monitored, so a dropped socket
      stops being one. While there is one, this process sends the
      organization's link rates on `topic/1` once a second. The registry value
      says whether anyone watches, which is how the ingest route answers
      `next_interval_ms` without a call.

  Coverage — which seconds a reporter was measuring — is not here: it is a
  node's, not an organization's, and lives in `Sixnet.Overlay.Traffic.Coverage`.
  The ring handed to a new watcher asks it which seconds the edges' ends
  covered, so a quiet second reads 0 where an end was measuring and nil where
  neither was. The watcher's side asks, not this process: an organization's
  process never waits on the global one.

  Started on demand under `Sixnet.Overlay.Traffic.Supervisor`, registered
  in `Sixnet.Overlay.Traffic.Registry` by organization id, and gone after
  fifteen minutes with no bytes reported and no watcher. `restart:
  :temporary`: a crashed process is not restarted with an empty ring; the
  next report starts a fresh one, and a watcher, which monitors the process
  `watch/2` answers, watches again to start it and be counted anew.

  **Single host.** The registry is local because production runs one web
  host. A second host could start a second process for the same organization,
  splitting the ring and double-writing partial minutes; the fix then is a
  global registration (design "Single-host assumption").

  The rates go out on a bespoke PubSub topic, not as a resource hint: the
  payload IS the animation. `Sixnet.Architecture.NoDirectBroadcastTest`
  records this file's one call site and why.
  """

  use GenServer, restart: :temporary, shutdown: 10_000

  alias Sixnet.Overlay.Traffic.Coverage
  alias Sixnet.Overlay.Traffic.Flows
  alias Sixnet.Overlay.Traffic.Store
  alias Sixnet.Overlay.Traffic.Window

  @registry Sixnet.Overlay.Traffic.Registry
  @supervisor Sixnet.Overlay.Traffic.Supervisor
  @pubsub Sixnet.PubSub

  @idle_after 900
  # Live rates average three seconds ending two seconds ago: in live mode a
  # node sends every two seconds, so the newest seconds are not in yet.
  @rate_seconds 3
  @rate_lag 2

  @type row :: %{
          peer_address: String.t(),
          peer_node_id: Ecto.UUID.t(),
          from: integer(),
          rx: [non_neg_integer()],
          tx: [non_neg_integer()],
          last_handshake_at: DateTime.t() | nil
        }

  @type edge :: %{
          a: Ecto.UUID.t(),
          b: Ecto.UUID.t(),
          a_to_b_bytes: [non_neg_integer() | nil],
          b_to_a_bytes: [non_neg_integer() | nil]
        }

  @typedoc "The fifteen-minute ring a watcher starts from: `seconds` entries per direction from `from`."
  @type ring :: %{from: integer(), seconds: pos_integer(), edges: [edge()]}

  @type counts :: %{
          accepted: non_neg_integer(),
          duplicate: non_neg_integer(),
          out_of_window: non_neg_integer()
        }

  @doc "The PubSub topic this organization's link rates go out on."
  @spec topic(Ecto.UUID.t()) :: String.t()
  def topic(org_id) when is_binary(org_id), do: "traffic:" <> org_id

  @doc """
  Subscribes the caller to the organization's link rates, once however often
  it asks: a watcher that watches again after the process crashed must not
  hear every rate twice.
  """
  @spec subscribe(Ecto.UUID.t()) :: :ok | {:error, term()}
  def subscribe(org_id) when is_binary(org_id) do
    :ok = Phoenix.PubSub.unsubscribe(@pubsub, topic(org_id))
    Phoenix.PubSub.subscribe(@pubsub, topic(org_id))
  end

  @doc "Ends `subscribe/1` for the caller."
  @spec unsubscribe(Ecto.UUID.t()) :: :ok
  def unsubscribe(org_id) when is_binary(org_id),
    do: Phoenix.PubSub.unsubscribe(@pubsub, topic(org_id))

  @doc """
  This organization's process, started if it is not running. `opts` reach
  `init/1` only when this call starts it.
  """
  @spec ensure_started(Ecto.UUID.t(), keyword()) :: {:ok, pid()}
  def ensure_started(org_id, opts \\ []) do
    case whereis(org_id) do
      nil -> start(org_id, opts)
      pid -> {:ok, pid}
    end
  end

  # Two callers can both miss the registry; the second start loses the race.
  defp start(org_id, opts) do
    case DynamicSupervisor.start_child(
           @supervisor,
           {__MODULE__, Keyword.put(opts, :org_id, org_id)}
         ) do
      {:ok, pid} -> {:ok, pid}
      {:error, {:already_started, pid}} -> {:ok, pid}
    end
  end

  def start_link(opts) do
    org_id = Keyword.fetch!(opts, :org_id)
    GenServer.start_link(__MODULE__, opts, name: {:via, Registry, {@registry, org_id, false}})
  end

  # Through the via name rather than `Registry.lookup/2`: the registry forgets
  # a dead process a moment after it dies, and the via name skips it already.
  defp whereis(org_id), do: GenServer.whereis({:via, Registry, {@registry, org_id}})

  @doc """
  Files one reporter's rows; the counts say what was new.

  A process that stops idle between finding it and the call exits this
  caller. The window is fifteen minutes without bytes, so that is rare, and
  the connector resends a batch it got no answer for.
  """
  @spec ingest(Ecto.UUID.t(), Ecto.UUID.t(), [row()]) :: {:ok, counts()}
  def ingest(org_id, reporter_id, rows) do
    {:ok, pid} = ensure_started(org_id)
    GenServer.call(pid, {:ingest, reporter_id, rows})
  end

  @doc """
  Registers `watcher` (monitored), starting the organization's process if it
  is not running, and answers that process and the fifteen-minute ring.

  The caller monitors the pid. The process can crash — a failed write, say —
  and is not restarted, so on its DOWN the caller calls `watch/2` again: that
  starts a fresh process and counts the watcher there, and the rates resume.
  A process that stops idle between finding it and the call exits the caller,
  as for `ingest/3`; the channel's join fails and the client joins again.

  Which quiet seconds read 0 rather than nil is asked of
  `Sixnet.Overlay.Traffic.Coverage` here, in the caller.
  """
  @spec watch(Ecto.UUID.t(), pid()) :: {:ok, pid(), ring()}
  def watch(org_id, watcher) when is_pid(watcher) do
    {:ok, pid} = ensure_started(org_id)
    {:ok, pid, pid |> GenServer.call({:watch, watcher}) |> ring()}
  end

  @doc """
  Ends `watch/2` for a watcher that goes on living, as a process serving one
  request after another does. One that dies need not call it.
  """
  @spec unwatch(Ecto.UUID.t(), pid()) :: :ok
  def unwatch(org_id, watcher) when is_pid(watcher) do
    case whereis(org_id) do
      nil -> :ok
      pid -> GenServer.cast(pid, {:unwatch, watcher})
    end
  end

  @spec watched?(Ecto.UUID.t()) :: boolean()
  def watched?(org_id), do: match?([{_pid, true}], Registry.lookup(@registry, org_id))

  @spec running?(Ecto.UUID.t()) :: boolean()
  def running?(org_id), do: whereis(org_id) != nil

  @doc """
  The unix second this organization's process started, by its clock, or nil
  when it is not running: its ring holds nothing from before then. A process
  that stops idle between finding it and the call exits the caller, as for
  `rows/2`.
  """
  @spec started_at(Ecto.UUID.t()) :: integer() | nil
  def started_at(org_id) do
    case whereis(org_id) do
      nil -> nil
      pid -> GenServer.call(pid, :started_at)
    end
  end

  @doc """
  The ring's rows from `since` (a unix second), shaped as `Store.rows/4`
  shapes them, or `:not_running`. A process that stops idle between finding
  it and the call still exits the caller; that race is one message wide.
  """
  @spec rows(Ecto.UUID.t(), integer()) :: {:ok, [Store.row()]} | :not_running
  def rows(org_id, since) do
    case whereis(org_id) do
      nil -> :not_running
      pid -> {:ok, GenServer.call(pid, {:rows, since})}
    end
  end

  @doc "Writes every accumulator, the current minute's included."
  @spec flush(Ecto.UUID.t()) :: :ok
  def flush(org_id) do
    case whereis(org_id) do
      nil -> :ok
      pid -> GenServer.call(pid, :flush)
    end
  end

  @doc """
  Stops the process, writing what it holds. Through the supervisor, so a
  process that went between finding it and the stop is `{:error, :not_found}`
  there rather than an exit here.
  """
  @spec stop(Ecto.UUID.t()) :: :ok
  def stop(org_id) do
    case whereis(org_id) do
      nil ->
        :ok

      pid ->
        _stopped = DynamicSupervisor.terminate_child(@supervisor, pid)
        :ok
    end
  end

  @impl true
  def init(opts) do
    # Trapped so a supervisor shutdown — a deploy — runs terminate/2 and
    # writes the partial minute rather than dropping it.
    Process.flag(:trap_exit, true)
    clock = Keyword.get(opts, :clock, fn -> System.os_time(:second) end)
    now = clock.()
    schedule_tick()
    schedule_flush(now)

    {:ok,
     %{
       org_id: Keyword.fetch!(opts, :org_id),
       clock: clock,
       coverage: Keyword.get(opts, :coverage, Coverage),
       ring: %{},
       minutes: %{},
       watchers: %{},
       started_at: now,
       last_activity: now
     }}
  end

  @impl true
  def handle_call({:ingest, reporter_id, rows}, _from, state) do
    now = state.clock.()
    zero = %{accepted: 0, duplicate: 0, out_of_window: 0}
    {state, counts} = Enum.reduce(rows, {state, zero}, &ingest_row(&1, reporter_id, now, &2))
    {:reply, {:ok, counts}, %{state | last_activity: now}}
  end

  # What the ring is built from; `ring/1` builds it in the caller.
  def handle_call({:watch, watcher}, _from, state) do
    ref = Process.monitor(watcher)
    now = state.clock.()
    state = %{state | watchers: Map.put(state.watchers, ref, watcher), last_activity: now}
    publish_watched(state)
    first = Window.earliest(now)

    {:reply,
     %{from: first, observations: observations(state.ring, first, now), coverage: state.coverage},
     state}
  end

  def handle_call({:rows, since}, _from, state), do: {:reply, ring_rows(state.ring, since), state}

  def handle_call(:started_at, _from, state), do: {:reply, state.started_at, state}

  def handle_call(:flush, _from, state), do: {:reply, :ok, flush_minutes(state, :all)}

  @impl true
  def handle_cast({:unwatch, watcher}, state) do
    refs = for {ref, ^watcher} <- state.watchers, do: ref
    Enum.each(refs, &Process.demonitor(&1, [:flush]))
    {:noreply, forget(state, refs)}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state),
    do: {:noreply, forget(state, [ref])}

  def handle_info(:tick, state) do
    now = state.clock.()
    earliest = Window.earliest(now)
    state = %{state | ring: Map.reject(state.ring, fn {second, _cells} -> second < earliest end)}

    cond do
      map_size(state.watchers) > 0 ->
        broadcast(state, now)
        schedule_tick()
        {:noreply, state}

      now - state.last_activity >= @idle_after ->
        {:stop, :normal, state}

      true ->
        schedule_tick()
        {:noreply, state}
    end
  end

  def handle_info(:flush, state) do
    now = state.clock.()
    schedule_flush(now)
    {:noreply, flush_minutes(state, Window.minute(now))}
  end

  # Exits are trapped for terminate/2; a linked process's exit still stops it.
  def handle_info({:EXIT, _pid, reason}, state), do: {:stop, reason, state}

  @impl true
  def terminate(_reason, state) do
    flush_minutes(state, :all)
    :ok
  end

  defp forget(state, refs) do
    state = %{
      state
      | watchers: Map.drop(state.watchers, refs),
        last_activity: state.clock.()
    }

    publish_watched(state)
    state
  end

  defp ingest_row(row, reporter_id, now, acc) do
    key = {reporter_id, row.peer_address}

    row.rx
    |> Enum.zip(row.tx)
    |> Enum.with_index(row.from)
    |> Enum.reduce(acc, fn {{rx, tx}, second}, {state, counts} ->
      cond do
        not Window.in_window?(second, now) ->
          {state, bump(counts, :out_of_window)}

        state.ring |> Map.get(second, %{}) |> Map.has_key?(key) ->
          {state, bump(counts, :duplicate)}

        true ->
          {record(state, key, second, row, {rx, tx}), bump(counts, :accepted)}
      end
    end)
  end

  defp bump(counts, field), do: Map.update!(counts, field, &(&1 + 1))

  defp record(state, {reporter_id, address} = key, second, row, {rx, tx}) do
    cell = %{peer_node_id: row.peer_node_id, rx: rx, tx: tx}
    minute = Window.minute(second)

    fresh = %{
      peer_node_id: row.peer_node_id,
      rx: rx,
      tx: tx,
      seconds: 1,
      last_handshake_at: row.last_handshake_at
    }

    minutes =
      Map.update(state.minutes, {minute, reporter_id, address}, fresh, fn sums ->
        %{
          sums
          | rx: sums.rx + rx,
            tx: sums.tx + tx,
            seconds: sums.seconds + 1,
            last_handshake_at: latest(sums.last_handshake_at, row.last_handshake_at)
        }
      end)

    %{
      state
      | ring: Map.update(state.ring, second, %{key => cell}, &Map.put(&1, key, cell)),
        minutes: minutes
    }
  end

  defp latest(nil, other), do: other
  defp latest(one, nil), do: one
  defp latest(one, other), do: if(DateTime.compare(one, other) == :lt, do: other, else: one)

  defp flush_minutes(state, before) do
    minutes =
      Window.flush(
        state.minutes,
        before,
        fn {minute, _reporter, _address} -> minute end,
        fn due ->
          due |> Enum.map(&entry(state.org_id, &1)) |> Store.add()
        end
      )

    %{state | minutes: minutes}
  end

  defp entry(org_id, {{minute, reporter_id, address}, sums}) do
    %{
      organization_id: org_id,
      bucket_start: Store.at(minute),
      bucket_seconds: 60,
      reporter_node_id: reporter_id,
      peer_node_id: sums.peer_node_id,
      peer_address: address,
      rx_bytes: sums.rx,
      tx_bytes: sums.tx,
      seconds_seen: sums.seconds,
      last_handshake_at: sums.last_handshake_at
    }
  end

  # Each end's coverage decides both whose figure a flow takes and whether a
  # quiet second is 0 or a gap.
  defp ring(%{from: first, observations: observations, coverage: coverage}) do
    ends = observations |> Enum.flat_map(&[&1.reporter, &1.peer]) |> Enum.uniq()
    covered = Coverage.covered_seconds(ends, first, coverage)

    senders =
      for {node, seconds} <- covered, second <- seconds, into: MapSet.new(), do: {second, node}

    flows = observations |> Flows.measure(senders) |> Map.fetch!(:flows)

    pairs =
      flows
      |> Map.keys()
      |> Enum.map(fn {_at, from, to} -> ordered(from, to) end)
      |> Enum.uniq()

    edges =
      Enum.map(pairs, fn {a, b} ->
        %{
          a: a,
          b: b,
          a_to_b_bytes: per_second(flows, covered, {a, b}, first),
          b_to_a_bytes: per_second(flows, covered, {b, a}, first)
        }
      end)

    %{from: first, seconds: Window.seconds(), edges: edges}
  end

  # Bytes where any were observed; 0 where either end was measuring and none
  # moved; nil — a gap — where neither was. The rule `Read` applies to a
  # link's bins.
  defp per_second(flows, covered, {from, to}, first) do
    measured = MapSet.union(Map.fetch!(covered, from), Map.fetch!(covered, to))

    Enum.map(first..(first + Window.seconds() - 1)//1, fn second ->
      case Map.fetch(flows, {second, from, to}) do
        {:ok, bytes} -> bytes
        :error -> if MapSet.member?(measured, second), do: 0
      end
    end)
  end

  defp broadcast(state, now) do
    last = now - @rate_lag
    first = last - @rate_seconds + 1

    # No coverage here: this process never calls the global coverage process
    # (see the moduledoc), so a receiver's figure fills any second its sender
    # filed no row for. Rates over three seconds barely notice a burst that
    # straddles two; the ring a watcher starts from does ask coverage.
    directed =
      state.ring
      |> observations(first, last)
      |> Flows.measure(MapSet.new())
      |> Map.fetch!(:flows)
      |> Enum.reduce(%{}, fn {{_at, from, to}, bytes}, acc ->
        Map.update(acc, {from, to}, bytes, &(&1 + bytes))
      end)

    edges =
      directed
      |> Map.keys()
      |> Enum.map(fn {from, to} -> ordered(from, to) end)
      |> Enum.uniq()
      |> Enum.map(fn {a, b} ->
        %{a: a, b: b, a_to_b_bps: bps(directed, {a, b}), b_to_a_bps: bps(directed, {b, a})}
      end)
      |> Enum.reject(&(&1.a_to_b_bps == 0 and &1.b_to_a_bps == 0))

    :ok =
      Phoenix.PubSub.broadcast(
        @pubsub,
        topic(state.org_id),
        {:traffic_rates, %{at: now, edges: edges}}
      )
  end

  defp bps(directed, key), do: div(Map.get(directed, key, 0) * 8, @rate_seconds)

  defp ordered(one, other) when one < other, do: {one, other}
  defp ordered(one, other), do: {other, one}

  defp observations(ring, first, last) do
    for {second, cells} <- ring,
        second >= first,
        second <= last,
        {{reporter, _address}, cell} <- cells do
      %{at: second, reporter: reporter, peer: cell.peer_node_id, rx: cell.rx, tx: cell.tx}
    end
  end

  defp ring_rows(ring, since) do
    for {second, cells} <- ring, second >= since, {{reporter, address}, cell} <- cells do
      %{
        bucket_start: Store.at(second),
        reporter_node_id: reporter,
        peer_node_id: cell.peer_node_id,
        peer_address: address,
        rx_bytes: cell.rx,
        tx_bytes: cell.tx
      }
    end
  end

  defp publish_watched(state) do
    {_new, _old} =
      Registry.update_value(@registry, state.org_id, fn _watched ->
        map_size(state.watchers) > 0
      end)

    :ok
  end

  defp schedule_tick, do: Process.send_after(self(), :tick, 1_000)

  defp schedule_flush(now), do: Process.send_after(self(), :flush, Window.next_minute_ms(now))
end
