defmodule Sixnet.Overlay.Head.Cursor do
  @moduledoc """
  How far the head has walked the change stream, and when it last served.

  One moving cursor per head — like `Sixnet.Overlay.NodePresence`, it holds a
  position rather than a history, and `record/2` replaces that position on
  conflict rather than appending. There is one head today, so one row; `head_id`
  is a column, not a singleton, so a second head is a row and not a migration.

  `Sixnet.Overlay.Health` reads `acked_seq` to answer fan-out lag —
  `max(overlay_changes.seq) - acked_seq`, global because there is one head. The
  S2 changes-stream controller stamps it twice over: once at connect, with the
  cursor the head resumed from, and again for each change it serves. The stream
  outlives the batch it opens with, so a cursor advanced only at connect would
  report a head that is keeping up as falling further behind.

  `paused_until` is the one column here nothing in the product writes. The S9
  live-fire pauses a head to give it a genuine outage — while the deadline is in
  the future the changes stream is refused with a 503 — and then measures that
  the head reconciles from its own cursor once it is back, rather than needing
  the events it missed replayed to it. `resume/1` ends the outage early and the
  deadline ends it regardless, so a scenario that dies mid-run cannot leave a
  head refused; `pause/2` refuses to run against production for the same reason
  the scenario only ever runs in dev and on staging.
  """

  use Sixnet.Schema

  import Ecto.Query

  alias Sixnet.Overlay.LiveFire
  alias Sixnet.Repo

  # The single head this installation runs. A second head is a second row under
  # its own id; nothing here assumes there is only one beyond the default.
  @default_head_id "primary"

  schema "overlay_head_cursors" do
    field :head_id, :string
    field :acked_seq, :integer
    field :served_at, :utc_datetime_usec
    field :paused_until, :utc_datetime_usec

    timestamps()
  end

  @doc "The id of the one head this installation runs."
  @spec default_head_id() :: String.t()
  def default_head_id, do: @default_head_id

  @doc """
  Records that `head_id` has served up to `seq`.

  Upserts the cursor row, guarded so `acked_seq` never moves backwards: a
  reconnect that resumes from an older cursor than the one already recorded
  leaves the recorded position where it was. `served_at` is stamped on every
  call — a head that reconnected at the same seq still proved it is alive.

  The guard is `GREATEST` in the `SET` rather than a `WHERE` on the conflict
  query, and that is not a style choice. A conflict clause whose `WHERE`
  rejects the row updates nothing, and an `INSERT ... ON CONFLICT DO UPDATE`
  that touches no row returns no row, which Ecto raises `Ecto.StaleEntryError`
  for — a 500 out of the change stream for the ordinary case it is supposed to
  absorb. `frame/2` records each change as it goes on the wire, so a head whose
  connection drops mid-stream reconnects from a cursor BELOW the recorded one
  every time; so does a head that cleared its cursor after a 410. Both are
  reconnects to be served, not faults.

  `returning: true` because the position the caller gets back is then the row's
  and not the one it asked for: `GREATEST` is computed by Postgres, so without
  it a reconnect from an older cursor would be answered with the older number
  while the database kept the newer one.
  """
  @spec record(String.t(), non_neg_integer()) :: {:ok, t()} | {:error, term()}
  def record(head_id, seq) when is_binary(head_id) and is_integer(seq) and seq >= 0 do
    now = DateTime.utc_now()

    %__MODULE__{}
    |> Ecto.Changeset.change(head_id: head_id, acked_seq: seq, served_at: now)
    |> Repo.insert(
      on_conflict:
        from(cursor in __MODULE__,
          update: [
            set: [
              acked_seq: fragment("GREATEST(?, ?)", cursor.acked_seq, ^seq),
              served_at: ^now,
              updated_at: ^now
            ]
          ]
        ),
      conflict_target: :head_id,
      returning: true
    )
  end

  @doc "The cursor for `head_id`, or `nil` if the head has never served."
  @spec get(String.t()) :: t() | nil
  def get(head_id \\ @default_head_id) when is_binary(head_id),
    do: Repo.get_by(__MODULE__, head_id: head_id)

  @doc """
  Refuses `head_id`'s changes stream for the next `seconds` — the live-fire's
  simulated head outage, and nothing a product path calls.

  Creates the row when the head has never served, so the outage can be set up
  before the head first connects. The position and `served_at` are left exactly
  where they were: the head resuming from its own cursor is the thing under
  test. Raises rather than running against production.
  """
  @spec pause(String.t(), pos_integer()) :: {:ok, t()} | {:error, term()}
  def pause(head_id, seconds) when is_binary(head_id) and is_integer(seconds) and seconds > 0 do
    LiveFire.refuse_production!()

    now = DateTime.utc_now()
    deadline = DateTime.add(now, seconds, :second)

    %__MODULE__{}
    |> Ecto.Changeset.change(head_id: head_id, paused_until: deadline)
    |> Repo.insert(
      on_conflict: [set: [paused_until: deadline, updated_at: now]],
      conflict_target: :head_id,
      returning: true
    )
  end

  @doc """
  Ends `head_id`'s pause now rather than at its deadline.

  `{:error, :not_found}` for a head with no row: that is a scenario resuming
  something it never paused, not a head to be created.
  """
  @spec resume(String.t()) :: {:ok, t()} | {:error, :not_found}
  def resume(head_id) when is_binary(head_id) do
    query = from(cursor in __MODULE__, where: cursor.head_id == ^head_id, select: cursor)
    updates = [set: [paused_until: nil, updated_at: DateTime.utc_now()]]

    case Repo.update_all(query, updates) do
      {1, [cursor]} -> {:ok, cursor}
      {0, []} -> {:error, :not_found}
    end
  end

  @doc """
  Whether `head_id`'s changes stream is refused right now.

  True only while a recorded deadline is still in the future — the deadline is
  what ends the outage, so a scenario that died before `resume/1` cannot leave a
  head refused for good.
  """
  @spec paused?(String.t()) :: boolean()
  def paused?(head_id \\ @default_head_id) when is_binary(head_id) do
    now = DateTime.utc_now()

    Repo.exists?(
      from(cursor in __MODULE__, where: cursor.head_id == ^head_id and cursor.paused_until > ^now)
    )
  end
end
