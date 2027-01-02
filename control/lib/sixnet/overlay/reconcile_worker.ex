defmodule Sixnet.Overlay.ReconcileWorker do
  @moduledoc """
  Every minute, queues a render for every node whose facts have outrun it.

  `Sixnet.Overlay.RenderWorker.enqueue/1` is the outbox and this is the net
  under it. The outbox is transactional, so it cannot lose a render to a
  process that died after commit — but it can lose one to a job discarded past
  `max_attempts`, to a renderer bug fixed by a later deploy, to a
  `mix ledger.rebuild` that moved a projection underneath documents nobody
  re-rendered, and to a node that existed before any of this shipped.
  `Sixnet.Overlay.Renders.stale_node_ids/1` derives the answer from the
  ledgers instead of trusting the queue, which is what makes it a second
  opinion rather than a second copy.

  Every minute because master §4 measures a revocation in seconds: a minute is
  the longest a lost render may leave a filter standing.

  Enqueueing is free of duplicates — a pass runs outside any transaction, so
  `Sixnet.Overlay.RenderWorker.enqueue/1` joins a render already waiting for
  the node — so a pass that finds the same node twice in a row queues one job,
  and a node the outbox already queued costs this nothing. The one waiting
  job it does not join is one a running render has already cancelled, which
  would never run. The rest of the batch goes in one `Oban.insert_all/2`.

  One question the ledgers cannot answer is asked beside it: whether a
  computer's own node still has the World its computer's state calls for
  (`Sixnet.Overlay.ComputerNodes.mismatched_node_ids/1`).

  ## What only the slack names waits behind

  The comparison answers two lists (`Sixnet.Overlay.Renders.stale_nodes/1`):
  the nodes owed a render on the raw comparison, and the nodes only the slack
  suspects. The first, and a computer's node that is mismatched, are queued
  where every render is. The second are queued behind
  (`Sixnet.Overlay.RenderWorker.behind/0`): each has been rendered since its
  last signal as far as the clocks say, and after an event that moved a whole
  network the slack names that whole network on every pass for five minutes.
  Queued with the rest, each of those passes put the network in front of a
  render another organization's fact had just queued.

  ## It says which networks have a slug that is not one label

  A pass ends by asking for the open networks whose slug is not one DNS label
  (`Sixnet.Overlay.Network.slug_not_one_label/0`). While there is one it writes
  a line at error level, with their count and the first ids, and never a slug.
  Here and not in a render, because a network whose devices are quiet has no
  render. It changes nothing: their nodes are rendered as any other's.

  ## A pass is bounded

  Each of the two answers at most `:reconcile_batch` nodes (500 by
  default, `config :sixnet, Sixnet.Overlay`), oldest node id first. So a
  pass costs the same whatever the fleet has been doing, and an installation
  where everything is stale at once — the day this ships, the morning after a
  `mix ledger.rebuild` — works through the fleet at 500 nodes a minute instead
  of trying to queue all of it in one statement.

  Nothing is lost by the cap. A node the pass did not reach is still stale on
  the next one, and the order is stable, so the batch is a prefix that advances
  rather than a sample that reshuffles.

  The question about slugs has no such cap. It reads the ids of the open
  networks whose slug is not one label, which in a sound installation is none,
  by a scan of `networks`.

  ## The discard ceiling

  A node whose LAST render was `discarded` inside the last hour is skipped.

  A discard means five attempts failed, and the thing that failed them is
  almost always about that node: a document it cannot render, a row the loader
  raises on. Without a ceiling this worker would re-queue it sixty times an
  hour, each one burning five attempts, and the queue would fill with retries
  of a job nobody has fixed yet. The skip is counted into the
  `#{inspect([:sixnet, :overlay, :reconcile])}` telemetry event, so a node
  stuck behind it is visible rather than silent — as a count in the
  measurements, and by id in the metadata, because "one node was skipped" and
  "which node" are different questions and only the second one can be acted on.

  An hour, and it is the LAST job that decides: a fix deployed now is picked up
  at the top of the next hour without anybody touching the queue, and a node
  whose render has since succeeded is not held back by a discard from before it.
  """

  use Oban.Worker, queue: :overlay, max_attempts: 3

  import Ecto.Query

  require Logger

  alias Sixnet.Overlay.ComputerNodes
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Overlay.Renders
  alias Sixnet.Repo

  @telemetry [:sixnet, :overlay, :reconcile]

  # How long a discarded render holds its node back. See the moduledoc.
  @discard_ceiling_seconds 3_600

  # How many networks the line about slugs names. The report names them all.
  @named_networks 10

  @doc """
  Queues the renders the ledgers say are owed, and reports what it found.

  `:ok` once the enqueue and the question about slugs succeed — a pass that
  finds nothing stale is not a failure, and neither is one that skips every
  node it found. Where the question fails, the renders are queued and the job
  is tried again, which joins the renders still waiting. What
  happened is the `#{inspect(@telemetry)}` telemetry event: `stale` is what was
  found owed, `skipped` how many of those are behind the discard
  ceiling, and `enqueued` the rest. The metadata carries `skipped_node_ids` —
  the ids themselves, because a count tells an operator that something is stuck
  and nothing else, and this is the only place the answer exists.
  """
  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    started = System.monotonic_time(:millisecond)

    %{owed: certain, suspected: suspected} = Renders.stale_nodes()
    mismatched = ComputerNodes.mismatched_node_ids(Renders.batch())
    stale = Enum.uniq(certain ++ suspected ++ mismatched)

    skipped = recently_discarded(stale, DateTime.utc_now())
    owed = Enum.reject(stale, &MapSet.member?(skipped, &1))

    {first, later} = in_two(owed, suspected, mismatched)
    {:ok, _jobs} = RenderWorker.enqueue(first)
    {:ok, _jobs} = RenderWorker.enqueue(later, Oban, RenderWorker.behind())

    :telemetry.execute(
      @telemetry,
      %{
        stale: length(stale),
        skipped: MapSet.size(skipped),
        enqueued: length(owed),
        duration_ms: System.monotonic_time(:millisecond) - started
      },
      # In the order the pass found them, which is the order
      # `Renders.stale_node_ids/1` answers in, so two passes reporting the same
      # stuck nodes report the same list.
      %{skipped_node_ids: Enum.filter(stale, &MapSet.member?(skipped, &1))}
    )

    say_slugs_not_one_label()
  end

  # Last, so that the renders are queued whatever comes of it.
  defp say_slugs_not_one_label do
    ids =
      Network.slug_not_one_label()
      |> Network.open()
      |> order_by([n], n.id)
      |> select([n], n.id)
      |> Repo.all()

    if ids != [] do
      {named, more} = Enum.split(ids, @named_networks)

      Logger.error(
        "#{length(ids)} open networks have a slug that is not one DNS label: " <>
          Enum.join(named, ", ") <>
          if(more == [], do: "", else: " and #{length(more)} more") <>
          ". Sixnet.Release.slugs_not_one_label_report() lists them, and " <>
          "control/README.md says what to do"
      )
    end

    :ok
  end

  @doc """
  The nodes a pass queues, `owed`, in two and in their order: those queued
  where every render is, and those queued behind
  (`Sixnet.Overlay.RenderWorker.behind/0`). Behind go the nodes only the slack
  suspects, `suspected`. A computer's node that is `mismatched` is owed a
  render whatever the slack says of it, so it is never among them.
  """
  @spec in_two([Ecto.UUID.t()], [Ecto.UUID.t()], [Ecto.UUID.t()]) ::
          {[Ecto.UUID.t()], [Ecto.UUID.t()]}
  def in_two(owed, suspected, mismatched) do
    behind = MapSet.new(suspected -- mismatched)
    {later, first} = Enum.split_with(owed, &MapSet.member?(behind, &1))
    {first, later}
  end

  # The newest render job per node, and the ones among them that are a discard
  # from inside the ceiling. `DISTINCT ON` rather than a filter on state,
  # because "the last job is a discard" and "there is a discard somewhere in
  # this node's history" are different questions and only the first one should
  # hold a node back.
  #
  # COUPLING: `oban_jobs_overlay_node_id_idx` is a PARTIAL expression index on
  # `((args->>'node_id'), id DESC)` whose predicate is
  # `worker = 'Sixnet.Overlay.RenderWorker'` (migration 20261229000110). Three
  # things below are what let Postgres read it, and none of them is
  # decoration:
  #
  #   * the `job.worker ==` clause — a partial index is only read when the
  #     query provably implies its predicate, and without this clause this
  #     becomes a sequential scan of every job the installation has ever run,
  #     once a minute. The worker's name is a LITERAL here and not a bound
  #     parameter, so the implication is proved on a generic plan as well as
  #     on a custom one, and does not rest on which of the two Postgres
  #     chooses for a prepared statement;
  #   * `distinct` and `order_by` leading on `args->>'node_id'` ASC, which is
  #     the index's first column, so the planner may walk the groups rather
  #     than sort them;
  #   * `id` DESC second, which is the index's second column, so the first row
  #     of each group is that node's newest job.
  #
  # What it buys is that the lookup reads the render jobs of the nodes in the
  # batch and not every job in the table. It does read all of those, newest
  # and older: for a batch of hundreds of nodes the planner fetches them
  # through the index and sorts them, 13 ms against 0.3 s without the index
  # over 55,000 jobs, and 0.3 s against 1.3 s over 550,000.
  #
  # Changing any of the three means reading the migration first.
  # `Sixnet.Overlay.ReconcileWorkerTest` plans this statement as it is sent
  # and fails if it stops reading the index.
  defp recently_discarded([], _now), do: MapSet.new()

  defp recently_discarded(node_ids, now) do
    cutoff = DateTime.add(now, -@discard_ceiling_seconds, :second)

    from(job in Oban.Job,
      where: job.worker == "Sixnet.Overlay.RenderWorker",
      where: fragment("?->>'node_id'", job.args) in ^node_ids,
      distinct: [asc: fragment("?->>'node_id'", job.args)],
      order_by: [asc: fragment("?->>'node_id'", job.args), desc: job.id],
      select: %{
        node_id: fragment("?->>'node_id'", job.args),
        state: job.state,
        discarded_at: job.discarded_at
      }
    )
    |> Repo.all()
    |> Enum.filter(&(&1.state == "discarded" and DateTime.after?(&1.discarded_at, cutoff)))
    |> MapSet.new(& &1.node_id)
  end
end
