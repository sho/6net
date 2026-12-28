defmodule Sixnet.Repo.Migrations.IndexWaitingRenders do
  @moduledoc """
  The renders that are waiting to start, by the node they render.

  `Sixnet.Overlay.RenderWorker` asks for them in two places: `enqueue/1`, to
  find a job it may join, and every render as it starts, to cancel the ones
  waiting behind it. Without this each of those reads every waiting job in
  the installation, whichever node it is about.

  Only waiting renders are in it, so it stays as small as the backlog: a job
  leaves it when a queue starts it.

  The predicate is the one those queries are written with, the worker's name
  and the three states as literals in both, which is what lets the planner
  use it. `Sixnet.Overlay.RenderWorkerTest` fails if the two drift apart.

  ## What it locks

  A plain `CREATE INDEX`, as Oban's own migrations use. It blocks inserts,
  updates and deletes on `oban_jobs` while it builds, and reads go on, so no
  job is queued, started or completed for that long. It also has to wait for
  every transaction that has written to `oban_jobs` and not yet ended, and
  writers that arrive meanwhile queue behind it. The build took between 10
  and 42 ms over 55,000 jobs in the two sets of measurements made of it, and
  between 50 and 133 ms over 550,000.
  """

  use Ecto.Migration

  @name :oban_jobs_overlay_render_waiting_index

  def up do
    create index(:oban_jobs, ["(args->>'node_id')"],
             name: @name,
             where:
               "worker = 'Sixnet.Overlay.RenderWorker' AND " <>
                 "state IN ('available', 'scheduled', 'retryable')"
           )
  end

  def down do
    drop index(:oban_jobs, ["(args->>'node_id')"], name: @name)
  end
end
