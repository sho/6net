defmodule Sixnet.Overlay.Gateway.ProbeWorker do
  @moduledoc """
  Runs `Sixnet.Overlay.Gateway.Probe`, and finds it its work.

  Two job shapes, one worker, because the pass and the measurement are the same
  concern seen at two widths — the pattern
  `Sixnet.DataProducts.SchemaSnapshotWorker` already uses here:

    * `%{"node_service_id" => id}` — measure that one service, write the
      reading onto its node's presence row.
    * `%{}` — the cron pass. Ask `Probe.due/1` what is owed and queue one job
      of the first kind for each.

  ## It never fails, so nothing retries a measurement

  A probe's whole output is a reading, and an unreachable reading is the
  answer rather than an error (see `Probe`). So `perform/1` is `:ok` whatever
  the node did, and Oban's retry is left for what it is for: a job that could
  not run at all. Retrying a probe would not repair anything — it would take a
  second measurement and call it the first one's second attempt.

  Nothing here logs a reason. The reading is in `node_presence` and in the
  `#{inspect([:sixnet, :overlay, :probe])}` telemetry event, and neither
  carries a lease bearer or a body: `Lease` refuses with a status and never
  with an upstream's words, so there is nothing in a reason for a log to leak.

  ## The unique key, and what a pass costs

  Unique per `node_service_id` across every incomplete state, `:executing`
  **included** — the opposite of `Sixnet.Overlay.RenderWorker`, and for the
  opposite reason. A render coalesced into one already executing would render
  a World missing the fact that queued it; a probe coalesced into one already
  executing is a second measurement of the same thing a moment later, which is
  exactly the pile-up to avoid. The cron pass takes the same key with no id, so
  one pass runs at a time.

  A pass is bounded by `:probe_batch` and ordered oldest-measurement-first, so
  a fleet larger than the batch is worked through a batch at a time rather
  than probed all at once (`Probe.due/1`).

  ## The queue is `overlay`, not `maintenance`

  Probes are overlay work and they are the queue's own shape: small, keyed per
  subject, and mostly spent waiting on a socket. `maintenance` is width 1 and
  shared with the rest of the installation, so a fleet's worth of probes there
  would serialise behind whatever else was maintaining something.

  The `overlay` Oban queue (width 5) is shared with `RenderWorker`, so a
  fleet-wide slow probe pass delays renders. Whether a separate queue is
  warranted is left as a future consideration.
  """

  # Every incomplete state, `:executing` included. See the moduledoc: the
  # inclusion is the point, and spelling the list out rather than deriving it
  # from `Oban.Job.unique_states/1` is what makes a state added by a later Oban
  # release something to consider rather than inherit.
  @unique_states [:scheduled, :available, :executing, :retryable]

  use Oban.Worker,
    queue: :overlay,
    max_attempts: 3,
    unique: [
      period: :infinity,
      fields: [:worker, :args],
      keys: [:node_service_id],
      states: @unique_states
    ]

  # Orphaned `:executing` jobs (from a killed node) are rescued by
  # `Oban.Plugins.Lifeline` configured in `config/config.exs`. Without
  # that plugin, a killed node would stop all probing permanently, as the unique
  # key would block new jobs while the orphaned one remains `:executing`.
  # This dependency makes the lifeline's presence a hard requirement for probing.

  alias Sixnet.Overlay.Gateway.Probe
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.Presence
  alias Sixnet.Repo

  @telemetry [:sixnet, :overlay, :probe]

  @doc """
  Measures one service, or queues a measurement for every service that is owed.

  Always `:ok`. What actually happened is the `#{inspect(@telemetry)}`
  telemetry event: `duration_ms` covers the lease and the dial together, and
  the metadata names the node, the service, whether it was reachable, the
  reason if it was not, and whether there was a presence row to write the
  reading onto.
  """
  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"node_service_id" => node_service_id}}) do
    # `get!` and not `get`: `node_services` rows are a ledger's projection and
    # are never deleted — a withdrawn listener is `status: :removed`, still
    # there — so a missing row is a broken database rather than a race.
    service = Repo.get!(NodeService, node_service_id)

    started = System.monotonic_time(:millisecond)
    reading = Probe.probe(service)
    recorded = Presence.record_probe(service.node_id, reading.reachable)

    :telemetry.execute(
      @telemetry,
      %{duration_ms: System.monotonic_time(:millisecond) - started},
      %{
        node_id: service.node_id,
        node_service_id: service.id,
        reachable: reading.reachable,
        reason: Map.get(reading, :reason),
        recorded: recorded
      }
    )

    :ok
  end

  def perform(%Oban.Job{args: args}) when args == %{} do
    batch()
    |> Probe.due()
    |> Enum.each(&(%{node_service_id: &1.id} |> new() |> Oban.insert!()))

    :ok
  end

  defp batch do
    :sixnet
    |> Application.fetch_env!(Sixnet.Overlay)
    |> Keyword.fetch!(:probe_batch)
  end
end
