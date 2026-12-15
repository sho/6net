defmodule Sixnet.Overlay.Traffic.Store do
  @moduledoc """
  Writes and reads `overlay_traffic`, the 6net throughput summaries.

  A metrics table, not a ledger (design decision 5): a row is a summary that
  merges, so a second write to the same bucket ADDS its bytes and seconds
  rather than replacing them. That is what lets a batch arriving after its
  minute was flushed still count.

  `rollup/1` sums each finished hour of minute rows into one hour row,
  traffic and coverage alike; minute rows are kept seven days
  (`prune_minutes/1`), hour rows thirteen months (`prune_hours/1`).
  """

  import Ecto.Query

  alias Sixnet.AfterCommit
  alias Sixnet.Overlay.ResourceChanges
  alias Sixnet.Overlay.Traffic.Bucket
  alias Sixnet.Overlay.Traffic.CoverageBucket
  alias Sixnet.Repo

  @coverage_conflict_target [:reporter_node_id, :bucket_seconds, :bucket_start]

  @conflict_target [
    :organization_id,
    :bucket_seconds,
    :bucket_start,
    :reporter_node_id,
    :peer_address
  ]

  # Ten columns a row; Postgres takes at most 65_535 parameters a statement.
  @chunk 1_000

  @type entry :: %{
          organization_id: Ecto.UUID.t(),
          bucket_start: DateTime.t(),
          bucket_seconds: 60 | 3600,
          reporter_node_id: Ecto.UUID.t(),
          peer_node_id: Ecto.UUID.t() | nil,
          peer_address: String.t(),
          rx_bytes: non_neg_integer(),
          tx_bytes: non_neg_integer(),
          seconds_seen: non_neg_integer(),
          last_handshake_at: DateTime.t() | nil
        }

  @type row :: %{
          bucket_start: DateTime.t(),
          reporter_node_id: Ecto.UUID.t(),
          peer_node_id: Ecto.UUID.t() | nil,
          peer_address: String.t(),
          rx_bytes: non_neg_integer(),
          tx_bytes: non_neg_integer()
        }

  @type coverage_entry :: %{
          reporter_node_id: Ecto.UUID.t(),
          bucket_start: DateTime.t(),
          bucket_seconds: 60 | 3600,
          seconds_seen: pos_integer()
        }

  @type coverage_row :: %{
          bucket_start: DateTime.t(),
          reporter_node_id: Ecto.UUID.t(),
          seconds_seen: pos_integer()
        }

  @doc "A unix second as the microsecond-precision instant the columns hold."
  @spec at(integer()) :: DateTime.t()
  def at(unix_seconds) when is_integer(unix_seconds),
    do: DateTime.from_unix!(unix_seconds * 1_000_000, :microsecond)

  @doc """
  Writes `entries`, adding bytes and seconds into any row already holding the
  same bucket, keeping the later handshake and filling in a peer node a later
  write resolved. The count of rows inserted or updated.

  Each organization the batch names is told its traffic changed, in the same
  transaction. Once for the batch and for no one node: a summary is written
  every minute for every pair that spoke, and an event for each would make the
  feed as long as the table. The rollup tells nobody, because it changes how
  the same bytes are kept and not what a reader is answered.
  """
  @spec add([entry()]) :: non_neg_integer()
  def add(entries) when is_list(entries) do
    {:ok, written} =
      AfterCommit.transact(fn ->
        written = insert_chunked(Bucket, entries, merge(), @conflict_target)

        entries
        |> Enum.map(& &1.organization_id)
        |> Enum.uniq()
        |> Enum.each(&ResourceChanges.announce(&1, "overlay_traffic", nil))

        {:ok, written}
      end)

    written
  end

  defp merge do
    from(bucket in Bucket,
      update: [
        set: [
          rx_bytes: fragment("? + EXCLUDED.rx_bytes", bucket.rx_bytes),
          tx_bytes: fragment("? + EXCLUDED.tx_bytes", bucket.tx_bytes),
          seconds_seen: fragment("? + EXCLUDED.seconds_seen", bucket.seconds_seen),
          last_handshake_at:
            fragment("GREATEST(?, EXCLUDED.last_handshake_at)", bucket.last_handshake_at),
          peer_node_id: fragment("COALESCE(EXCLUDED.peer_node_id, ?)", bucket.peer_node_id)
        ]
      ]
    )
  end

  @doc """
  One organization's rows of one resolution that name one of `node_ids`, as
  reporter or as peer; `since` inclusive, `until` exclusive.
  """
  @spec rows(Ecto.UUID.t(), [Ecto.UUID.t()], 60 | 3600, DateTime.t(), DateTime.t()) :: [row()]
  def rows(org_id, node_ids, bucket_seconds, since, until) do
    Repo.all(
      from(bucket in Bucket,
        where: bucket.organization_id == ^org_id and bucket.bucket_seconds == ^bucket_seconds,
        where: bucket.bucket_start >= ^since and bucket.bucket_start < ^until,
        where: bucket.reporter_node_id in ^node_ids or bucket.peer_node_id in ^node_ids,
        select: %{
          bucket_start: bucket.bucket_start,
          reporter_node_id: bucket.reporter_node_id,
          peer_node_id: bucket.peer_node_id,
          peer_address: bucket.peer_address,
          rx_bytes: bucket.rx_bytes,
          tx_bytes: bucket.tx_bytes
        }
      )
    )
  end

  @doc """
  Writes coverage, adding `seconds_seen` into any row already holding the
  same reporter's bucket. `Sixnet.Overlay.Traffic.Coverage` sends only
  newly covered seconds, so the sum never counts a second twice.
  """
  @spec add_coverage([coverage_entry()]) :: non_neg_integer()
  def add_coverage(entries) when is_list(entries),
    do: insert_chunked(CoverageBucket, entries, merge_coverage(), @coverage_conflict_target)

  defp merge_coverage do
    from(coverage in CoverageBucket,
      update: [set: [seconds_seen: fragment("? + EXCLUDED.seconds_seen", coverage.seconds_seen)]]
    )
  end

  # One `insert_all` a chunk, each upserting with `on_conflict`, all in one
  # transaction: a write ADDS, so a later chunk failing after an earlier one
  # committed would have the caller's retry add that earlier chunk twice.
  # The count of rows inserted or updated across every chunk.
  defp insert_chunked(schema, entries, on_conflict, conflict_target) do
    opts = [on_conflict: on_conflict, conflict_target: conflict_target]

    {:ok, written} =
      Repo.transact(fn ->
        written =
          entries
          |> Enum.chunk_every(@chunk)
          |> Enum.reduce(0, fn chunk, written ->
            {count, _rows} = Repo.insert_all(schema, chunk, opts)
            written + count
          end)

        {:ok, written}
      end)

    written
  end

  @doc """
  The coverage of `reporter_ids` at one resolution, `since` inclusive,
  `until` exclusive. The table has no organization: the caller names the
  nodes it already resolved inside its organization, and nothing else is
  read.
  """
  @spec coverage([Ecto.UUID.t()], 60 | 3600, DateTime.t(), DateTime.t()) :: [coverage_row()]
  def coverage(reporter_ids, bucket_seconds, since, until) do
    Repo.all(
      from(coverage in CoverageBucket,
        where:
          coverage.reporter_node_id in ^reporter_ids and
            coverage.bucket_seconds == ^bucket_seconds,
        where: coverage.bucket_start >= ^since and coverage.bucket_start < ^until,
        select: %{
          bucket_start: coverage.bucket_start,
          reporter_node_id: coverage.reporter_node_id,
          seconds_seen: coverage.seconds_seen
        }
      )
    )
  end

  @doc """
  The end of the newest hour row among this organization's traffic and these
  reporters' coverage, or nil: where a long window stops reading hour rows
  and starts reading minute rows. The rollup writes both tables' hours in one
  job, so one frontier serves both.
  """
  @spec hour_frontier(Ecto.UUID.t(), [Ecto.UUID.t()]) :: DateTime.t() | nil
  def hour_frontier(org_id, reporter_ids) do
    traffic =
      Repo.one(
        from(bucket in Bucket,
          where: bucket.organization_id == ^org_id and bucket.bucket_seconds == 3600,
          select: max(bucket.bucket_start)
        )
      )

    covered =
      Repo.one(
        from(coverage in CoverageBucket,
          where: coverage.reporter_node_id in ^reporter_ids and coverage.bucket_seconds == 3600,
          select: max(coverage.bucket_start)
        )
      )

    case Enum.reject([traffic, covered], &is_nil/1) do
      [] -> nil
      newest -> newest |> Enum.max(DateTime) |> DateTime.add(3600, :second)
    end
  end

  # Hour H is rolled once now > H + 1 h + 5 min (A3), so a batch up to 120 s
  # late and the minute flush are in before the hour is summed. An
  # organization-hour that already has hour rows is skipped: upsert-add alone
  # would double an hour the job saw twice. A minute row that lands after its
  # hour was rolled is not rolled — monitoring, not billing. The lower bound
  # is truncated to the hour, so the oldest hour is summed whole or not at
  # all; the peer node is the latest minute's that resolved one, as in the
  # minute upsert.
  @rollup """
  INSERT INTO overlay_traffic
    (organization_id, bucket_start, bucket_seconds, reporter_node_id, peer_node_id,
     peer_address, rx_bytes, tx_bytes, seconds_seen, last_handshake_at)
  SELECT m.organization_id,
         date_trunc('hour', m.bucket_start),
         3600,
         m.reporter_node_id,
         (array_agg(m.peer_node_id ORDER BY m.bucket_start DESC)
           FILTER (WHERE m.peer_node_id IS NOT NULL))[1],
         m.peer_address,
         sum(m.rx_bytes),
         sum(m.tx_bytes),
         sum(m.seconds_seen),
         max(m.last_handshake_at)
  FROM overlay_traffic m
  WHERE m.bucket_seconds = 60
    AND m.bucket_start >= date_trunc('hour', $1::timestamp)
    AND date_trunc('hour', m.bucket_start) < $2
    AND NOT EXISTS (
      SELECT 1 FROM overlay_traffic h
      WHERE h.organization_id = m.organization_id
        AND h.bucket_seconds = 3600
        AND h.bucket_start = date_trunc('hour', m.bucket_start)
    )
  GROUP BY m.organization_id, date_trunc('hour', m.bucket_start), m.reporter_node_id,
           m.peer_address
  ON CONFLICT (organization_id, bucket_seconds, bucket_start, reporter_node_id, peer_address)
  DO UPDATE SET
    rx_bytes = overlay_traffic.rx_bytes + EXCLUDED.rx_bytes,
    tx_bytes = overlay_traffic.tx_bytes + EXCLUDED.tx_bytes,
    seconds_seen = overlay_traffic.seconds_seen + EXCLUDED.seconds_seen,
    last_handshake_at = GREATEST(overlay_traffic.last_handshake_at, EXCLUDED.last_handshake_at),
    peer_node_id = COALESCE(EXCLUDED.peer_node_id, overlay_traffic.peer_node_id)
  """

  # The same rule for coverage, keyed per reporter: a reporter-hour that
  # already has its hour row is skipped, so it is never summed twice.
  @rollup_coverage """
  INSERT INTO overlay_traffic_coverage
    (reporter_node_id, bucket_start, bucket_seconds, seconds_seen)
  SELECT m.reporter_node_id,
         date_trunc('hour', m.bucket_start),
         3600,
         sum(m.seconds_seen)
  FROM overlay_traffic_coverage m
  WHERE m.bucket_seconds = 60
    AND m.bucket_start >= date_trunc('hour', $1::timestamp)
    AND date_trunc('hour', m.bucket_start) < $2
    AND NOT EXISTS (
      SELECT 1 FROM overlay_traffic_coverage h
      WHERE h.reporter_node_id = m.reporter_node_id
        AND h.bucket_seconds = 3600
        AND h.bucket_start = date_trunc('hour', m.bucket_start)
    )
  GROUP BY m.reporter_node_id, date_trunc('hour', m.bucket_start)
  ON CONFLICT (reporter_node_id, bucket_seconds, bucket_start)
  DO UPDATE SET seconds_seen = overlay_traffic_coverage.seconds_seen + EXCLUDED.seconds_seen
  """

  @minute_retention_days 7
  @hour_retention_months 13
  @rollup_grace_minutes 65

  @doc """
  Rolls every finished hour of minute rows into hour rows (A3), traffic and
  coverage in one transaction: `rolled` traffic hour rows, `covered`
  coverage hour rows.
  """
  @spec rollup(DateTime.t()) ::
          {:ok, %{rolled: non_neg_integer(), covered: non_neg_integer()}}
  def rollup(%DateTime{} = now) do
    since = now |> DateTime.add(-@minute_retention_days, :day) |> DateTime.to_naive()
    before = now |> DateTime.add(-@rollup_grace_minutes, :minute) |> DateTime.to_naive()

    Repo.transact(fn ->
      # The guard is check-then-act: a second rollup at once would pass it
      # too and add every in-flight hour again.
      Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended('overlay_traffic:rollup', 0))")
      %Postgrex.Result{num_rows: rolled} = Repo.query!(@rollup, [since, before])
      %Postgrex.Result{num_rows: covered} = Repo.query!(@rollup_coverage, [since, before])
      {:ok, %{rolled: rolled, covered: covered}}
    end)
  end

  @doc "Deletes minute rows older than seven days, in both tables."
  @spec prune_minutes(DateTime.t()) :: {:ok, %{deleted: non_neg_integer()}}
  def prune_minutes(%DateTime{} = now) do
    cutoff = now |> DateTime.add(-@minute_retention_days, :day) |> usec()
    prune(60, cutoff)
  end

  @doc "Deletes hour rows older than thirteen months, in both tables."
  @spec prune_hours(DateTime.t()) :: {:ok, %{deleted: non_neg_integer()}}
  def prune_hours(%DateTime{} = now) do
    cutoff = now |> DateTime.shift(month: -@hour_retention_months) |> usec()
    prune(3600, cutoff)
  end

  defp prune(bucket_seconds, cutoff) do
    {traffic, _rows} =
      Repo.delete_all(
        from(bucket in Bucket,
          where: bucket.bucket_seconds == ^bucket_seconds and bucket.bucket_start < ^cutoff
        )
      )

    {covered, _rows} =
      Repo.delete_all(
        from(coverage in CoverageBucket,
          where: coverage.bucket_seconds == ^bucket_seconds and coverage.bucket_start < ^cutoff
        )
      )

    {:ok, %{deleted: traffic + covered}}
  end

  defp usec(%DateTime{} = instant), do: instant |> DateTime.to_unix() |> at()
end
