defmodule Sixnet.Overlay.FarEndsWorker do
  @moduledoc """
  Queues a render of every node that holds a rule to a port a service has
  shut or opened: the nodes placed in the service's organization, and the
  nodes of every organization it exports to.

  `Sixnet.Overlay.Services` decides which event owes them a render
  (`enqueue_far_ends/2` there) and inserts one of these for it. The nodes are
  queued when it runs, and not by the event: ten runners that first declare a
  door in a network of three hundred insert ten of these, where a render for
  each node of each event would be three thousand rows.

  ## In the event's transaction

  `enqueue/1` is called in the transaction that appends the event, so the job
  exists if and only if the event does, and no queue can start it before the
  event commits. That is the rule of `Sixnet.Overlay.RenderWorker` ("Durable,
  never `AfterCommit`"), one step back: the fact leaves this job owed, and
  this job leaves the renders owed.

  ## Outside any transaction when it runs

  `perform/1` opens no transaction. Everything it knows of has committed, so
  `RenderWorker.enqueue/3` joins a node's waiting render and inserts one only
  for a node that has none, as it does for the reconciler's pass. So one run
  queues at most one waiting render for each node, and a run that starts once
  another has queued its nodes joins those that wait still. Runs a queue starts
  together do not see each other's renders and may each queue one for a node.
  The first of a node's renders to run cancels the others that wait ("What a
  render absorbs" in `Sixnet.Overlay.RenderWorker`).

  A render queued here is behind every other (`RenderWorker.behind/0`), and a
  node whose render is waiting already is left where it is: at 0 if a fact
  queued it for its own sake, as the host of the service is, or if a pass of
  the reconciler ran after the event committed and before this job did. Such
  a pass finds the far ends owed a render and none waiting.

  This job itself is not behind. It reads two lists of nodes and inserts
  rows, and until it has run nothing says the far ends are owed but the
  reconciler.

  ## One that runs stands for those that wait

  Before it queues a node it reads which other jobs of its organization are
  waiting, and once the renders are queued it cancels those that are waiting
  still. Each of them was committed, and so was its event, before the first
  render was queued here, so those renders read it. A job a queue has started
  meanwhile is passed over and runs. A `retryable` one that is due as it is
  stood for can be put back by Oban's stager and run once more, harmlessly, as
  `Sixnet.Overlay.RenderWorker` says of renders.

  The cancelling comes last so that nothing depends on it: a run that stops
  anywhere before it leaves every other job to run for itself.

  ## Safe to run again

  A run that fails part of the way has queued some nodes and not others, and
  is retried. The retry queues every node again: the ones the first attempt
  queued are joined to the job they have, or given one if it has run since,
  which renders nothing new. After the last attempt the job is discarded and
  `Sixnet.Overlay.ReconcileWorker` is what finds the nodes: its comparison
  names the far ends of such an event by the event, whether or not any job
  was queued for them (`Sixnet.Overlay.Renders`).
  """

  use Oban.Worker, queue: :overlay, max_attempts: 5

  import Ecto.Query

  alias Sixnet.Overlay.OrgLinks
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Repo

  @doc """
  Leaves the far ends of `organization_id` owed a render. Call it in the
  transaction that writes the event.

  It raises if the job is not inserted, so the event is rolled back with it.
  An error answered instead would be the caller's to pass on, and a heartbeat
  would answer the node 422 for a fault that is not the node's.
  """
  @spec enqueue(Ecto.UUID.t()) :: {:ok, Oban.Job.t()}
  def enqueue(organization_id) when is_binary(organization_id),
    do: {:ok, %{organization_id: organization_id} |> new() |> Oban.insert!()}

  @impl Oban.Worker
  def perform(%Oban.Job{} = job), do: run(job, steps())

  @doc """
  What `perform/1` does, in the order it does it: read which other jobs of
  the organization wait, queue the renders, and stand for those that wait
  still. `steps` is for a test that stops between two of them, or has
  something happen there.
  """
  @spec run(Oban.Job.t(), [(Ecto.UUID.t(), keyword() -> {:ok, [Oban.Job.t()]})]) :: :ok
  def run(%Oban.Job{id: id, args: %{"organization_id" => organization_id}}, steps) do
    behind = waiting_behind(organization_id, id)
    {:ok, _renders} = fan_out(organization_id, steps)
    stand_for(behind, id)
    :ok
  end

  @doc """
  Queues the renders: the organization's own nodes, then the nodes of the
  organizations it exports to.
  """
  @spec fan_out(Ecto.UUID.t()) :: {:ok, [Oban.Job.t()]}
  @spec fan_out(Ecto.UUID.t(), [(Ecto.UUID.t(), keyword() -> {:ok, [Oban.Job.t()]})]) ::
          {:ok, [Oban.Job.t()]}
  def fan_out(organization_id, steps \\ steps()) do
    {:ok,
     Enum.flat_map(steps, fn step ->
       {:ok, renders} = step.(organization_id, RenderWorker.behind())
       renders
     end)}
  end

  @doc false
  def steps, do: [&RenderWorker.enqueue_organization/2, &OrgLinks.enqueue_consumers/2]

  # The other jobs of this organization that are waiting to start. The states
  # are `RenderWorker`'s, and for its reason: one that is `executing` has read
  # its lists, or is about to, and is left to run.
  defp waiting(organization_id) do
    from(job in Oban.Job,
      where: job.worker == "Sixnet.Overlay.FarEndsWorker",
      where: job.state in ["available", "scheduled", "retryable"],
      where: fragment("?->>'organization_id'", job.args) == ^organization_id
    )
  end

  defp waiting_behind(organization_id, id) do
    organization_id |> waiting() |> select([job], job.id) |> Repo.all() |> List.delete(id)
  end

  # `SKIP LOCKED`, so this waits for nobody: a job a queue is fetching is left
  # to run. What is set is what `RenderWorker` sets on a render it absorbs.
  defp stand_for([], _id), do: :ok

  defp stand_for(ids, id) do
    Repo.transaction(fn ->
      still =
        from(job in Oban.Job,
          where: job.id in ^ids,
          where: job.state in ["available", "scheduled", "retryable"],
          select: job.id,
          lock: "FOR UPDATE SKIP LOCKED"
        )
        |> Repo.all()

      absorbed_by = %{"absorbed_by" => id}

      Repo.update_all(
        from(job in Oban.Job,
          where: job.id in ^still,
          update: [set: [meta: fragment("? || ?", job.meta, ^absorbed_by)]]
        ),
        set: [state: "cancelled", cancelled_at: DateTime.utc_now()]
      )
    end)

    :ok
  end
end
