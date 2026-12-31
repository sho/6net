defmodule Sixnet.Overlay.ChangeStream do
  @moduledoc """
  The long poll behind `GET /overlay/head/changes?since=<seq>` (master §2.3):
  replay what the cursor has missed, then wait for what happens next.

  The head keeps one cursor for the whole installation and walks it forever.
  Everything it needs is three numbers per event — which change, whose World,
  and which revision of it — because the World itself is fetched back by head
  node id. A payload here would be a second, unordered copy of a stream whose
  only value is that it is ordered.

  ## Two ways out and no third

  The loop ends when the deadline passes or when the reader goes away, and
  neither is a failure: a head that closed its connection has finished with
  this response, and a head that reached the deadline reconnects with the
  cursor it has. `:deadline_ms` is a real bound rather than a formality —
  `SixnetWeb.Overlay.HeadController` sets it below every proxy idle timeout
  between here and the head, so the response is ended by the side that knows
  what it means rather than cut by a middlebox that does not.

  The one refusal is `{:error, :behind_horizon}`: the cursor is below the
  compaction horizon and the events it missed no longer exist, or it is past
  the end of the stream and was not issued by it. `admit/1` is how a caller
  asks BEFORE it commits to a status code, since a 410 cannot be sent halfway
  through a 200. The rule itself lives in
  `Sixnet.Overlay.Render.Store.changes_since/2` and is not restated here.

  ## Waking, and the keepalive that is also a re-read

  `Sixnet.Overlay.Render.Store.subscribe_changes/0` is what ends the wait
  early: a World write announces itself after its commit, and this is the only
  subscriber. Subscription happens **before** the first read, so a change that
  lands between the read and the wait is a wake this loop still receives.

  A wake is the fast path, not the only one. The announcement travels on the
  PubSub of the node that made the write, so a write from anywhere else — an
  operator's `kamal app exec` container, a second app instance not clustered
  with this one — adds the row and tells nobody here. The S9 live-fire found
  exactly that: a change appended from an eval container sat unserved while
  this loop keepalived at a cursor one seq behind it. So the keepalive is a
  re-read as well: every `:keepalive_ms` the loop drains from its cursor again,
  which bounds how long a change nobody announced can go unserved by one
  heartbeat rather than by the fifteen-minute deadline. It stays a heartbeat
  and not a poll knob — a quiet installation costs one indexed read per
  connected head per interval, and the wake is still what makes an ordinary
  render immediate.

  ## The subscription is given back, and so is the mailbox

  Every path out of `stream/4` unsubscribes and then drains whatever
  `{:resource_changed, _}` is still queued. The caller is a request process
  that outlives this response — a head reconnects onto whatever process the
  pool hands it — so neither half is optional. Left subscribed, the process
  goes on being woken by every render in the installation for as long as it
  lives; left with messages, the NEXT stream on that process reads them as its
  own wakes and drains the database once for each before it settles.

  Draining every such message rather than counting them is deliberate: this
  loop is the only thing in a request process that subscribes to anything, so
  what is in that mailbox is what this loop asked for and nothing else.

  ## Emitting is the caller's

  `stream/4` is a reducer: it decides WHEN an event and a heartbeat are owed
  and hands both to the caller, which decides what they look like on the wire.
  That is what keeps the SSE framing in the controller and the loop testable
  without one.
  """

  import Ecto.Query

  alias Sixnet.Overlay.Change
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.Render.Store
  alias Sixnet.Repo

  # Long enough that a quiet installation is not a stream of heartbeats, short
  # enough to keep an idle proxy from deciding the connection is dead.
  @keepalive_ms 15_000

  # Below every proxy idle timeout between a head and this app.
  @deadline_ms :timer.minutes(15)

  # One page per read. The head drains, so a bigger page only means a longer
  # message.
  @limit 500

  @typedoc "What the head is told about one change (master §2.3)."
  @type event :: %{seq: pos_integer(), head_node_id: String.t(), world_revision: pos_integer()}

  @typedoc """
  `{:change, event}` is an event to send. `:keepalive` is a heartbeat owed
  because nothing has happened for `:keepalive_ms`.
  """
  @type emission :: {:change, event()} | :keepalive

  @doc """
  Whether a cursor is still on the stream, asked before a response is opened.

  `{:error, {:behind_horizon, horizon}}` carries the oldest seq the stream
  still holds, or `nil` when it holds none, which is what a 410 reports so the
  head can say how far it fell behind. The decision is
  `Sixnet.Overlay.Render.Store.changes_since/2`'s; this only asks it early
  enough to matter.
  """
  @spec admit(non_neg_integer()) :: :ok | {:error, {:behind_horizon, pos_integer() | nil}}
  def admit(cursor) when is_integer(cursor) and cursor >= 0 do
    case Store.changes_since(cursor, limit: 1) do
      {:ok, _changes} -> :ok
      {:error, {:behind_horizon, _horizon}} = refusal -> refusal
    end
  end

  @doc """
  The heartbeat interval: how often a quiet stream signs the connection and
  re-reads from its cursor.

  Public because it is a bound other code is sized against.
  `Sixnet.Overlay.LiveFire.MissedEvent` holds its outage open for longer
  than one interval, since an idle stream emits nothing in between and an
  outage that nothing ran into is not evidence of anything.
  """
  @spec keepalive_ms() :: pos_integer()
  def keepalive_ms, do: @keepalive_ms

  @doc """
  Where a head with no cursor of its own starts: the current tail, no replay.
  """
  @spec tail() :: non_neg_integer()
  def tail, do: Store.tail()

  @doc """
  Replays everything after `cursor`, then waits for more until the deadline.

  `emit` is called with each `t:emission/0` and the accumulator, and answers
  `{:ok, acc}` or `{:error, reason}`. Any error ends the loop and the loop
  still answers `{:ok, acc}`: the only caller writes to a socket, so a refusal
  means either the reader has gone or the caller has decided this response is
  over — the S9 live-fire's pause is the second — and neither is a fault.

  Options: `:deadline_ms` (#{@deadline_ms}), `:keepalive_ms` (#{@keepalive_ms})
  and `:limit` (#{@limit}).
  """
  @spec stream(
          non_neg_integer(),
          acc,
          (emission(), acc -> {:ok, acc} | {:error, term()}),
          keyword()
        ) :: {:ok, acc} | {:error, :behind_horizon}
        when acc: var
  def stream(cursor, acc, emit, opts \\ [])
      when is_integer(cursor) and cursor >= 0 and is_function(emit, 2) do
    # Before the first read, so a change that lands between the read and the
    # wait still wakes it.
    :ok = Store.subscribe_changes()

    config = %{
      emit: emit,
      keepalive_ms: Keyword.get(opts, :keepalive_ms, @keepalive_ms),
      limit: Keyword.get(opts, :limit, @limit),
      deadline:
        System.monotonic_time(:millisecond) + Keyword.get(opts, :deadline_ms, @deadline_ms)
    }

    finish(drain(cursor, acc, config))
  end

  # Both halves, on every path out. See "The subscription is given back" above.
  defp finish(result) do
    :ok = Store.unsubscribe_changes()
    flush()

    result
  end

  defp flush do
    receive do
      {:resource_changed, _event} -> flush()
    after
      0 -> :ok
    end
  end

  defp drain(cursor, acc, config) do
    case read(cursor, config.limit) do
      {:error, :behind_horizon} ->
        {:error, :behind_horizon}

      {:ok, []} ->
        wait(cursor, acc, config)

      {:ok, events} ->
        case emit_all(events, acc, config) do
          {:ok, acc} -> drain(List.last(events).seq, acc, config)
          {:error, acc} -> {:ok, acc}
        end
    end
  end

  defp wait(cursor, acc, config) do
    remaining = config.deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      {:ok, acc}
    else
      receive do
        {:resource_changed, _event} -> drain(cursor, acc, config)
      after
        min(remaining, config.keepalive_ms) -> heartbeat(cursor, acc, config, remaining)
      end
    end
  end

  # The wait ran out. Either that was the deadline — in which case the response
  # is over — or it was the heartbeat interval, and the connection is owed a
  # sign of life and the cursor another read: a change written by a node whose
  # announcement never reached this one is found here or not at all. See "the
  # keepalive that is also a re-read" above.
  defp heartbeat(cursor, acc, config, remaining) when remaining > config.keepalive_ms do
    case config.emit.(:keepalive, acc) do
      {:ok, acc} -> drain(cursor, acc, config)
      {:error, _gone} -> {:ok, acc}
    end
  end

  defp heartbeat(_cursor, acc, _config, _remaining), do: {:ok, acc}

  defp emit_all(events, acc, config) do
    Enum.reduce_while(events, {:ok, acc}, fn event, {:ok, acc} ->
      case config.emit.({:change, event}, acc) do
        {:ok, acc} -> {:cont, {:ok, acc}}
        {:error, _gone} -> {:halt, {:error, acc}}
      end
    end)
  end

  # `Store.changes_since/2` decides the horizon; this only puts the head's own
  # name on each row. One query for the batch, and `head_node_id` is fetched
  # rather than defaulted: a change row cannot outlive its node (the foreign
  # key cascades), so a change with no node is a database that has moved under
  # this read and is worth crashing on rather than silently skipping an event
  # the head would then never hear about.
  #
  # The horizon the store reports is dropped here rather than carried out:
  # `admit/1` is where a caller learns it, before it has committed to a status
  # code, and a stream that hits the horizon mid-response has already sent a
  # 200 and can only end.
  defp read(cursor, limit) do
    case Store.changes_since(cursor, limit: limit) do
      {:error, {:behind_horizon, _horizon}} -> {:error, :behind_horizon}
      {:ok, []} -> {:ok, []}
      {:ok, changes} -> {:ok, named(changes)}
    end
  end

  defp named(changes) do
    node_ids = Enum.map(changes, & &1.node_id)

    head_node_ids =
      Repo.all(
        from(node in Node, where: node.id in ^node_ids, select: {node.id, node.head_node_id})
      )
      |> Map.new()

    Enum.map(changes, fn %Change{} = change ->
      %{
        seq: change.seq,
        head_node_id: Map.fetch!(head_node_ids, change.node_id),
        world_revision: change.world_revision,
        kind: change.kind
      }
    end)
  end
end
