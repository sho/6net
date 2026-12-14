defmodule Sixnet.Overlay.Traffic.Coverage do
  @moduledoc """
  Which seconds each reporter node said it was measuring — a traffic batch's
  `covered` ranges — deduped and summed per minute into
  `overlay_traffic_coverage` (Architecture Manager ruling, 2026-10-31). It is
  what tells an idle link, 0, from a silent one, a gap.

  **Coverage is a node's, not an organization's.** A gateway's batch covers
  every organization it serves and is filed here once: one row a minute per
  reporter, however many organizations read it. A reader scopes it at read
  time, asking only for nodes it already resolved inside its organization —
  the machine, or either end of a link — so the table needs no organization.
  A1 holds without a check: a batch only ever covers the node whose
  credential sent it.

  **The window is the dedupe (A2).** For each reporter it holds the last
  fifteen minutes (`Sixnet.Overlay.Traffic.Window`) as one integer per
  minute, a bit per second. A resent batch's seconds are already set and
  count nothing; only newly set bits add to the minute's pending count. Once
  a minute it writes the finished minutes' pending counts
  (`Store.add_coverage/1`, which adds) and forgets minutes wholly past the
  window. It traps exits and writes what it holds on terminate, so a deploy
  loses less.

  **Single host.** One local process because production runs one web host,
  the same assumption `Sixnet.Overlay.Traffic.Live`'s registry makes. A
  second host would hold a second window: each would dedupe only its own
  share, and a resend landing on the other host would count twice. The fix
  then is a global registration.

  `autoflush: false` (set for the application's instance in config/test.exs)
  keeps it from writing on its own or on terminate: a global process has no
  sandbox connection in the test suite. `flush/1` always writes.
  """

  use GenServer, shutdown: 10_000

  import Bitwise

  require Logger

  alias Sixnet.Overlay.Traffic.Store
  alias Sixnet.Overlay.Traffic.Window

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @type counts :: %{covered: non_neg_integer(), out_of_window: non_neg_integer()}

  @doc """
  Marks `reporter_id` as measuring through `ranges` (inclusive `{first,
  last}` unix seconds). Answers how many seconds were newly covered — one
  already covered counts nothing — and how many fell outside the window by
  our clock and covered nothing, for the caller to count and log.
  """
  @spec cover(Ecto.UUID.t(), [{integer(), integer()}], GenServer.server()) :: {:ok, counts()}
  def cover(reporter_id, ranges, server \\ __MODULE__),
    do: GenServer.call(server, {:cover, reporter_id, ranges})

  @doc "Each reporter's covered seconds from `since` within the window; every reporter asked is a key."
  @spec covered_seconds([Ecto.UUID.t()], integer(), GenServer.server()) ::
          %{Ecto.UUID.t() => MapSet.t(integer())}
  def covered_seconds(reporter_ids, since, server \\ __MODULE__),
    do: GenServer.call(server, {:covered, reporter_ids, since})

  @doc "Writes every pending minute, the current one included."
  @spec flush(GenServer.server()) :: :ok
  def flush(server \\ __MODULE__), do: GenServer.call(server, :flush)

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    clock = Keyword.get(opts, :clock, fn -> System.os_time(:second) end)

    configured =
      :sixnet |> Application.get_env(__MODULE__, []) |> Keyword.get(:autoflush, true)

    schedule_tick(clock.())

    {:ok,
     %{
       clock: clock,
       autoflush: Keyword.get(opts, :autoflush, configured),
       # reporter => %{minute => bits}
       seen: %{},
       # {reporter, minute} => newly covered seconds not yet written
       pending: %{}
     }}
  end

  @impl true
  def handle_call({:cover, reporter_id, ranges}, _from, state) do
    now = state.clock.()
    zero = %{covered: 0, out_of_window: 0}
    {state, counts} = Enum.reduce(ranges, {state, zero}, &cover_range(&1, reporter_id, now, &2))
    {:reply, {:ok, counts}, state}
  end

  def handle_call({:covered, reporter_ids, since}, _from, state) do
    answer =
      Map.new(reporter_ids, fn reporter_id ->
        {reporter_id, seconds(Map.get(state.seen, reporter_id, %{}), since)}
      end)

    {:reply, answer, state}
  end

  def handle_call(:flush, _from, state), do: {:reply, :ok, write(state, :all)}

  @impl true
  def handle_info(:tick, state) do
    now = state.clock.()
    schedule_tick(now)
    state = if state.autoflush, do: write(state, Window.minute(now)), else: state
    {:noreply, forget(state, now)}
  end

  # Exits are trapped for terminate/2; a linked process's exit still stops it.
  def handle_info({:EXIT, _pid, reason}, state), do: {:stop, reason, state}

  # The one process for every reporter: a stray message must not stop it.
  def handle_info(message, state) do
    Logger.warning("6net traffic coverage ignored an unexpected message: #{inspect(message)}")
    {:noreply, state}
  end

  @impl true
  def terminate(_reason, state) do
    if state.autoflush, do: write(state, :all)
    :ok
  end

  defp cover_range({first, last}, reporter_id, now, {state, counts}) do
    inside = max(first, Window.earliest(now))..min(last, Window.latest(now))//1
    outside = Range.size(first..last//1) - Range.size(inside)
    {state, covered} = Enum.reduce(inside, {state, counts.covered}, &mark(&1, reporter_id, &2))
    {state, %{covered: covered, out_of_window: counts.out_of_window + outside}}
  end

  defp mark(second, reporter_id, {state, added}) do
    minute = Window.minute(second)
    bit = 1 <<< (second - minute)
    minutes = Map.get(state.seen, reporter_id, %{})
    bits = Map.get(minutes, minute, 0)

    if (bits &&& bit) != 0 do
      {state, added}
    else
      state = %{
        state
        | seen: Map.put(state.seen, reporter_id, Map.put(minutes, minute, bits ||| bit)),
          pending: Map.update(state.pending, {reporter_id, minute}, 1, &(&1 + 1))
      }

      {state, added + 1}
    end
  end

  defp seconds(minutes, since) do
    for {minute, bits} <- minutes,
        offset <- 0..59,
        (bits &&& 1 <<< offset) != 0,
        minute + offset >= since,
        into: MapSet.new(),
        do: minute + offset
  end

  defp write(state, before) do
    pending =
      Window.flush(state.pending, before, fn {_reporter, minute} -> minute end, fn due ->
        due
        |> Enum.map(fn {{reporter_id, minute}, count} ->
          %{
            reporter_node_id: reporter_id,
            bucket_start: Store.at(minute),
            bucket_seconds: 60,
            seconds_seen: count
          }
        end)
        |> Store.add_coverage()
      end)

    %{state | pending: pending}
  end

  # A minute whose last second is out of the window can no longer be resent
  # into it, and its count was written at the tick it finished.
  defp forget(state, now) do
    seen =
      for {reporter_id, minutes} <- state.seen,
          kept =
            Map.filter(minutes, fn {minute, _bits} -> Window.current_minute?(minute, now) end),
          kept != %{},
          into: %{},
          do: {reporter_id, kept}

    pending =
      Map.filter(state.pending, fn {{_reporter, minute}, _count} ->
        Window.current_minute?(minute, now)
      end)

    %{state | seen: seen, pending: pending}
  end

  defp schedule_tick(now), do: Process.send_after(self(), :tick, Window.next_minute_ms(now))
end
