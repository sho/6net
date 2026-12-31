defmodule SixnetWeb.Overlay.HeadController do
  @moduledoc """
  The head ↔ Sixnet channel (master §2.3), on the public endpoint behind
  `SixnetWeb.Plugs.OverlayHeadAuth`.

  Four routes and no logic. The head is the one caller, the shared secret is
  what says so, and every decision below this line belongs to
  `Sixnet.Overlay`:

    * `world/2` — the document the head rewrites its netmaps from;
    * `changes/2` — the cursor it follows to know when that document moved;
    * `register/2` and `rotate/2` — the two callbacks it makes from **inside
      its own write transaction**, which is why both are synchronous and why a
      refusal here rolls the head's write back rather than leaving the two
      stores disagreeing (plan reading 5).

  ## The status codes are the contract

  The head is not a browser and cannot be told to look at a page, so each
  refusal has to say what it means on the wire:

    * **401** — not the head. `SixnetWeb.Plugs.OverlayHeadAuth`.
    * **404** — a head node id or a pre-auth key id this installation has never
      heard of, or has forgotten. The head has state we do not.
    * **409** — the request contradicts what is recorded: a head node id moved
      after the node has already exchanged its material, a rotation computed
      against a key the node has moved on from, an enrollment somebody has
      already ended or whose network is closed, a person or machine no longer
      in the network its key was minted for (`not_in_network`), a node key or
      head node id another node holds, or a rotation to a node key that is on
      record already, whichever node it is on record for (`conflict`, which
      does not say whose it is), a key that is not a computer's on a session
      head marked as through the computer listener (`computer_listener: true`,
      `not_a_computer`), or a World asked for on a node the renderer has not
      written yet. All but the last are for a human to look at; the last one is
      the only 409 here the head simply waits out, because the change stream is
      about to tell it the document exists.
    * **410** — spent. A pre-auth key past its ten minutes, or a change cursor
      below the compaction horizon or past the end of the stream. Each means
      "start again" rather than "try again".
    * **403** — compromised. A different machine presented itself for a
      pre-auth key that is already bound, and the enrollment is now dead in a
      way nothing can talk it back out of.
    * **422** — a body missing a field the contract names, or a
      `computer_listener` that is not a boolean. The head is a
      program we ship, so this is a bug report rather than a user error, and it
      is answered rather than raised so a malformed callback cannot take a
      request process down.
    * **503** — paused. The S9 live-fire's simulated head outage, on the change
      stream alone, and the only status here nothing in the product path can
      produce: `overlay_head_cursors.paused_until` has one writer,
      `Sixnet.Overlay.Head.Cursor.pause/2`, which refuses to run against
      production. The fork treats any non-410 as a fault — it backs off from
      three seconds to sixty and reconnects from its cursor, full-refreshing
      every cached World when it does — so a refusal here is an outage the head
      converges out of by design. `retry-after` carries what is left of it.

  ## The change stream is one long response, ended by the side that knows

  `changes/2` is Server-Sent Events over a chunked 200: the events after the
  cursor, then whatever happens next, then a clean end at a deadline set below
  every proxy idle timeout between here and the head. A `: keepalive` comment
  every fifteen quiet seconds keeps the middle of that from looking idle.

  `since` is optional and means what it says — a head that omits it is asking
  about what happens NEXT, so the cursor starts at the tail and nothing is
  replayed. A `since` below the compaction horizon is a **410**, decided
  before the response is opened: a status cannot be revised halfway through a
  200, so the check comes first and carries the horizon so the head can say
  how far it fell behind. A `since` past the newest change is answered the
  same way. A `since` above what `overlay_changes.seq` can hold is a **422**
  like any other cursor that does not parse — the column is an `int8` and a
  parameter past its ceiling is not a cursor this stream could ever have
  issued.

  The stream's two bounds are `Sixnet.Overlay.ChangeStream`'s own unless
  something in front of this controller puts `:overlay_changes_opts` in
  `conn.private` — the seam for a deployment sitting behind a tighter proxy,
  and the only way anything can ask this response to be finite.

  ## A registration answers `null` rather than inventing a World

  `register/2` returns `{node_id, world}` and `world` is `null` whenever
  `Sixnet.Overlay.EnrollmentFlow.register/1` had none to give — a first
  registration whose render is queued in the transaction that just committed,
  or a rebind whose stored World still names the head node id the head has
  just abandoned. Neither is a failure and neither may be papered over: a
  document the renderer has not written is a document nothing can reconcile
  against, so the head is told there is none and the change stream delivers
  the real one when the render lands.

  `world/2` says the same thing with a **409** rather than a `null`, because
  it has no envelope to put a `null` in: a 200 there is a World document and
  an empty 200 would be one the head could parse into an empty netmap. The
  status is the answer, and 409 is the one that means "the state you are
  asking about is not the state that is recorded" without also meaning "and
  nothing here will ever answer" (404) or "stop asking" (410).
  """

  use SixnetWeb, :controller

  alias Sixnet.Overlay
  alias Sixnet.Overlay.ChangeStream
  alias Sixnet.Overlay.Head.Cursor
  alias Sixnet.Overlay.WorldRevision

  @registration [:preauth_key_id, :node_key, :machine_key, :head_node_id]
  @rotation [:head_node_id, :old_key, :new_key]

  # `overlay_changes.seq` is an int8. A cursor above its ceiling is refused
  # here rather than handed to Postgres, which would answer a parameter it
  # cannot represent by killing the request process.
  @max_cursor 9_223_372_036_854_775_807

  @doc """
  The current World for one head node id: 200 with the document, 404 for an id
  this installation does not know, 409 for a node nothing has rendered yet.
  """
  def world(conn, %{"head_node_id" => head_node_id}) do
    case Overlay.head_world(head_node_id) do
      {:ok, %WorldRevision{rendered: rendered}} -> json(conn, rendered)
      {:error, :not_rendered} -> refuse(conn, 409, "not_rendered")
      {:error, :removed} -> refuse(conn, 404, "removed")
      {:error, :unknown_node} -> refuse(conn, 404, "unknown_node")
    end
  end

  @doc """
  The change stream: SSE from `since`, or from the tail when it is omitted.
  """
  def changes(conn, params) do
    case cursor(params) do
      {:ok, cursor} -> follow(conn, cursor)
      :error -> refuse(conn, 422, "invalid_request")
    end
  end

  @doc """
  Binds a pre-auth key to the node the head has just allocated, synchronously.
  """
  def register(conn, params) do
    with {:ok, callback} <- cast(params, @registration),
         {:ok, marked?} <- computer_listener(params) do
      registered(
        conn,
        Overlay.head_register(Map.put(callback, :computer_listener, marked?))
      )
    else
      :error -> refuse(conn, 422, "invalid_request")
    end
  end

  @doc "Records the key rotation the head is about to commit, synchronously."
  def rotate(conn, params) do
    case cast(params, @rotation) do
      {:ok, callback} -> rotated(conn, Overlay.head_rotate(callback))
      :error -> refuse(conn, 422, "invalid_request")
    end
  end

  # A paused head is refused before its cursor is admitted, let alone recorded:
  # the outage the live-fire is buying has to look like one from the head's
  # side, and a connection Sixnet refused acked nothing.
  defp follow(conn, cursor) do
    if Cursor.paused?(Cursor.default_head_id()) do
      paused(conn, Cursor.get())
    else
      admitted(conn, cursor)
    end
  end

  defp paused(conn, %Cursor{paused_until: until}) do
    conn
    |> put_resp_header("retry-after", Integer.to_string(retry_after(until)))
    |> put_status(503)
    |> json(%{error: "paused", paused_until: DateTime.to_iso8601(until)})
  end

  # Whole seconds and never zero: a `retry-after: 0` reads as "immediately",
  # which is the one thing the head must not do while the deadline stands.
  defp retry_after(until), do: max(DateTime.diff(until, DateTime.utc_now(), :second), 1)

  defp admitted(conn, cursor) do
    case ChangeStream.admit(cursor) do
      {:error, {:behind_horizon, horizon}} ->
        conn
        |> put_status(410)
        |> json(%{error: "behind_horizon", compaction_horizon: horizon})

      :ok ->
        # The cursor the head resumes from is what it has acked, so the
        # resume point is recorded here and each change served advances it
        # from `frame/2`. That pair is what `Sixnet.Overlay.Health` reads
        # fan-out lag from; it never moves the recorded position backwards.
        _cursor = Cursor.record(Cursor.default_head_id(), cursor)

        chunked =
          conn
          |> put_resp_content_type("text/event-stream")
          |> put_resp_header("cache-control", "no-cache")
          |> send_chunked(200)

        case ChangeStream.stream(cursor, chunked, &frame/2, stream_opts(conn)) do
          {:ok, chunked} -> chunked
          # Compaction caught up with a cursor mid-response. The status is
          # spent; the head reconnects and is told 410 properly.
          {:error, :behind_horizon} -> chunked
        end
    end
  end

  # A pause has to reach the stream that is ALREADY open, not just the next
  # connect. The response is bounded at fifteen minutes, so a head connected
  # when the pause lands would otherwise go on being served for as long as a
  # quarter of an hour — and the S9 live-fire, which can only be run against a
  # connected head, would be measuring nothing. Ending the response is the
  # outage: `Sixnet.Overlay.ChangeStream` treats any refusal from here as
  # the reader having gone and closes cleanly, and the head reconnects into
  # the 503 above. It is asked once per emission, so a pause with no change in
  # it still takes the head off within a keepalive.
  defp frame(emission, conn) do
    if Cursor.paused?(Cursor.default_head_id()) do
      {:error, :paused}
    else
      emit(emission, conn)
    end
  end

  # A change is acked once it is on the wire, not once the response is over:
  # the stream is long-lived, so a cursor stamped only at connect leaves
  # `Sixnet.Overlay.Health` reporting a healthy head as ever further behind.
  # A chunk the reader is gone for advances nothing.
  defp emit({:change, event}, conn) do
    case chunk(conn, "id: #{event.seq}\ndata: #{Jason.encode!(event)}\n\n") do
      {:ok, conn} ->
        _cursor = Cursor.record(Cursor.default_head_id(), event.seq)
        {:ok, conn}

      {:error, _gone} = gone ->
        gone
    end
  end

  defp emit(:keepalive, conn), do: chunk(conn, ": keepalive\n\n")

  defp stream_opts(conn), do: Map.get(conn.private, :overlay_changes_opts, [])

  # `since` is optional (master §2.3). Present, it is a non-negative integer
  # the seq column could hold and nothing else — a cursor that does not parse
  # is a bug in the head, not a reason to guess at one.
  defp cursor(%{"since" => since}) when is_binary(since) do
    case Integer.parse(since) do
      {value, ""} when value >= 0 and value <= @max_cursor -> {:ok, value}
      _unparseable -> :error
    end
  end

  defp cursor(%{"since" => _not_a_string}), do: :error
  defp cursor(_params), do: {:ok, ChangeStream.tail()}

  defp registered(conn, {:ok, %{node_id: node_id, world: world}}) do
    json(conn, %{node_id: node_id, world: document(world)})
  end

  defp registered(conn, {:error, :unknown_key}), do: refuse(conn, 404, "unknown_key")
  defp registered(conn, {:error, :expired}), do: refuse(conn, 410, "expired")
  defp registered(conn, {:error, :compromised}), do: refuse(conn, 403, "compromised")
  defp registered(conn, {:error, :refused}), do: refuse(conn, 409, "refused")
  defp registered(conn, {:error, :not_a_computer}), do: refuse(conn, 409, "not_a_computer")

  # Revoked while this call was deciding: what `:refused` says a moment later.
  defp registered(conn, {:error, :node_not_active}), do: refuse(conn, 409, "refused")

  defp registered(conn, {:error, :subject_not_in_organization}),
    do: refuse(conn, 409, "not_in_network")

  # The database refusing a second holder of a node key or head node id.
  defp registered(conn, {:error, %Ecto.Changeset{}} = result),
    do: conflict(conn, result, "a registration")

  defp rotated(conn, :ok), do: send_resp(conn, 204, "")
  defp rotated(conn, {:error, :unknown_node}), do: refuse(conn, 404, "unknown_node")
  defp rotated(conn, {:error, :refused}), do: refuse(conn, 409, "refused")

  # The database refusing to record a node key twice. A key a node has moved on
  # from stays on record, that node's own included.
  defp rotated(conn, {:error, %Ecto.Changeset{}} = result),
    do: conflict(conn, result, "a rotation")

  # A row the database refused as a second of its kind is a conflict, and the
  # answer does not say with what. Any other invalid row is no conflict and
  # raises.
  defp conflict(conn, {:error, %Ecto.Changeset{errors: errors}} = result, what) do
    if Enum.any?(errors, fn {_field, {_message, opts}} -> opts[:constraint] == :unique end),
      do: refuse(conn, 409, "conflict"),
      else: raise("#{what} was not recorded: #{inspect(result)}")
  end

  defp document(nil), do: nil
  defp document(%WorldRevision{rendered: rendered}), do: rendered

  # Every field the contract names, present and a non-empty string. Anything
  # else is answered 422 rather than pattern-matched against, because the one
  # caller here is unauthenticated until the plug above says otherwise and a
  # body it controls must not be able to raise.
  defp cast(params, keys) when is_map(params) do
    values = Enum.map(keys, &Map.get(params, Atom.to_string(&1)))

    if Enum.all?(values, &(is_binary(&1) and &1 != "")) do
      {:ok, keys |> Enum.zip(values) |> Map.new()}
    else
      :error
    end
  end

  # Head sends it for a session that came through the computer listener. A
  # value it does not mean must never read as unmarked.
  defp computer_listener(%{"computer_listener" => marked?}) when is_boolean(marked?),
    do: {:ok, marked?}

  defp computer_listener(%{"computer_listener" => _other}), do: :error
  defp computer_listener(_params), do: {:ok, false}

  defp refuse(conn, status, reason) do
    conn
    |> put_status(status)
    |> json(%{error: reason})
  end
end
