defmodule Sixnet.Overlay.LinkSweepWorker do
  @moduledoc """
  Every minute, brings the guests of the organization links into line with the
  links: `Sixnet.Overlay.OrgLinks.sweep/2`.

  A link's guests are made and ended by the writer that changes what the link
  exports, after that writer's own commit. This is the net under those second
  steps, and under a guest's write that was refused: a link accepted whose
  guests were not made, an export withdrawn whose guest was not ended, a guest
  a revoke could not end. It is its own worker and not part of
  `Sixnet.Overlay.ReconcileWorker`, which asks only whether a node's facts
  have outrun its render and writes no fact itself.

  A minute is how long such a guest waits where one pass reaches every link,
  which it does up to a few hundred of them. Beyond that the links take
  turns, and `Sixnet.Overlay.OrgLinks.sweep/2` says how long a turn is. It is
  not how long a provider's node stays open: the render the writer queued in
  its own transaction closes the node, with or without this, but for the one
  case `Sixnet.Overlay.OrgLinks` names.

  A guest's write that is refused, and a link that cannot be reconciled, are
  counted and passed over by the pass, so neither fails this job nor keeps
  it from writing down where it stopped.

  ## A pass is bounded, and the next one carries on

  A pass stops taking links once it has run for #{2_000} ms. Where it stopped
  is written into this job's `meta`, and the next pass reads it from the
  newest completed job and starts after it. So an installation with more links
  than one pass reaches checks them in turn, the one checked longest ago
  first. A pass that reached every link writes nothing, and the next starts at
  the beginning.

  The people whose device's place in an organization is to become their own take
  turns in the same way, 500 a pass, and the last of them is written beside the
  last link.

  The stopping place is read from jobs scheduled in the last ten minutes.
  After a longer silence a pass starts at the beginning, which is as good a
  place as any.

  A job whose args carry `"links"` takes at most that many links as well. The
  crontab's job carries none; it is for an operator who wants a pass of a
  known size, and for the tests of the carrying on.

  ## What a pass reports

  `#{inspect([:sixnet, :overlay, :link_sweep])}`, with how many links it
  took, how many guests it made and ended, how many writes were refused, how
  many links could not be reconciled, and how long it took. A pass that
  changed something, was refused something or could not reconcile a link also
  logs one line. A refused write is its own event and its own error line,
  and a link that could not be reconciled its own error line, from
  `Sixnet.Overlay.OrgLinks`.

  ## No two within a minute

  The job is unique for a minute across waiting and executing: a pass asked
  for by hand, or queued twice when the scheduler changes hands, joins the
  one already there. It is not a lock. A pass that outlasts its minute can
  overlap the next one, and the two do the same repairs under the same grant
  locks, each reading a guest again before it ends it.
  """

  use Oban.Worker,
    queue: :overlay,
    max_attempts: 3,
    unique: [period: 60, states: [:available, :scheduled, :executing]]

  import Ecto.Query

  alias Sixnet.Actor
  alias Sixnet.Overlay.OrgLinks
  alias Sixnet.Repo

  require Logger

  @telemetry [:sixnet, :overlay, :link_sweep]

  # How long one pass takes links for. See the moduledoc.
  @budget_ms 2_000

  # How far back a pass looks for where the last one stopped.
  @remembered_seconds 600

  # Where a pass stopped, by the name `OrgLinks.sweep/2` answers it under.
  @meta_keys %{next: "link_sweep_next", owners_next: "link_sweep_owners_next"}

  @impl Oban.Worker
  def perform(%Oban.Job{id: id, args: args}) do
    started = System.monotonic_time(:millisecond)
    stopped = stopped_after()

    counts =
      OrgLinks.sweep(Actor.system(:link_sweep),
        after: stopped[@meta_keys.next],
        owners_after: stopped[@meta_keys.owners_next],
        budget_ms: @budget_ms,
        links: args["links"]
      )

    remember(id, counts)

    :telemetry.execute(
      @telemetry,
      counts
      |> Map.take([:links, :made, :ended, :refused, :failed])
      |> Map.put(:duration_ms, System.monotonic_time(:millisecond) - started),
      %{next: counts.next}
    )

    if counts.made + counts.ended + counts.refused + counts.failed > 0 do
      Logger.info(
        "link sweep: links=#{counts.links} made=#{counts.made} ended=#{counts.ended} " <>
          "refused=#{counts.refused} failed=#{counts.failed}"
      )
    end

    :ok
  end

  # The `meta` of the newest completed pass, which says where it stopped.
  defp stopped_after do
    queue = to_string(Keyword.fetch!(__opts__(), :queue))
    since = DateTime.add(DateTime.utc_now(), -@remembered_seconds, :second)

    Repo.one(
      from(job in Oban.Job,
        where: job.state == "completed" and job.queue == ^queue,
        where: job.worker == ^inspect(__MODULE__) and job.scheduled_at > ^since,
        order_by: [desc: job.id],
        limit: 1,
        select: job.meta
      )
    ) || %{}
  end

  defp remember(id, counts) do
    stopped =
      for {name, key} <- @meta_keys, last = Map.fetch!(counts, name), into: %{}, do: {key, last}

    if stopped != %{} do
      Repo.update_all(
        from(job in Oban.Job,
          where: job.id == ^id,
          update: [set: [meta: fragment("? || ?", job.meta, ^stopped)]]
        ),
        []
      )
    end

    :ok
  end
end
