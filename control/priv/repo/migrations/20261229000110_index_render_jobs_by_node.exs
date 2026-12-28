defmodule Sixnet.Repo.Migrations.IndexRenderJobsByNode do
  @moduledoc """
  Every render job, by the node it renders, newest first.

  `Sixnet.Overlay.ReconcileWorker` asks once a minute for the newest render
  job of each node it is about to queue, to hold back a node whose last render
  was discarded. Its comment has long named this index, and no migration made
  it: the question was answered by reading every job in `oban_jobs`, 0.3 s
  over 55,000 jobs and 1.3 s over 550,000 for a batch of 500 nodes. With the
  index it reads the render jobs of those nodes only, in 13 ms and 0.3 s.

  It matters more now. `Sixnet.Overlay.RenderWorker` keeps a row for each
  transaction that queued a node, and the ones a render cancelled, where it
  used to keep one for each time a node was waiting.

  Unlike `oban_jobs_overlay_render_waiting_index` this one holds every render
  job, whatever its state, until the pruner deletes the row.

  The predicate is the worker's name, a literal in the index and in the
  reconciler's query, and the columns are the query's order.
  `Sixnet.Overlay.ReconcileWorkerTest` fails if the two drift apart.

  ## What it locks

  A plain `CREATE INDEX`, as Oban's own migrations use. It blocks inserts,
  updates and deletes on `oban_jobs` while it builds, and reads go on, so no
  job is queued, started or completed for that long. It also has to wait for
  every transaction that has written to `oban_jobs` and not yet ended, and
  writers that arrive meanwhile queue behind it. The build took 47 to 52 ms
  over 55,000 jobs where it was measured, and 1.6 to 2.1 s over 550,000. The
  pruner keeps a week of jobs, so that is the table it will meet.
  """

  use Ecto.Migration

  @name :oban_jobs_overlay_node_id_idx
  @columns ["(args->>'node_id')", "id DESC"]

  def up do
    create index(:oban_jobs, @columns,
             name: @name,
             where: "worker = 'Sixnet.Overlay.RenderWorker'"
           )
  end

  def down do
    drop index(:oban_jobs, @columns, name: @name)
  end
end
