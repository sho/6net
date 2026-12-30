defmodule Sixnet.Overlay.UserGrantWorker do
  @moduledoc """
  Runs `Sixnet.Overlay.UserGrants.reconcile/1` for one person, off the
  request path that noticed them.

  Unique per person across `:available`, `:scheduled` and `:retryable` — the
  incomplete states MINUS `:executing`: a run already executing may have read
  the memberships, so a membership written while it runs queues a second. So
  a GenDesk that connects, fetches its organizations and reconnects still
  enqueues one run rather than three.

  A write that finds a run waiting queues none of its own, and the waiting
  run may be started before that write commits. What makes that safe is the
  person's advisory lock, and not the unique key. A membership write and a
  registration take the lock before they queue the run and hold it until
  they commit (`Sixnet.Overlay.UserGrants.lock/1`), and
  `UserGrants.reconcile/1` takes it before it reads a membership. So a run
  started early waits for the write and reads what it wrote. Two runs picked
  up together are serialised by the same lock, so the later one reads what
  the earlier wrote and changes nothing.

  A network that stops asking for approval does not hold the persons' locks,
  and queues a run for each whether or not one waits
  (`Sixnet.Overlay.DeviceApproval.put/2`).

  ## How long a failed run is retried

  A run that answers `{:error, reason}`, or raises, is tried ten times in
  all. Oban waits `15 + 2^attempt` seconds after each failed attempt and up
  to a tenth more: 17 seconds after the first, about nine minutes after the
  ninth. The nine waits add up to between 19 and 22 minutes, which rides out
  a deploy, a database restart, or a writer that holds a lock for a while.
  Three attempts spanned about 36 seconds, and did not.

  After the tenth the job is discarded. The next is queued as the person's
  memberships or devices change, or by the links' sweep where a place that is to
  be theirs is a link's still (`Sixnet.Overlay.OrgLinks.sweep/2`).

  The grants are one transaction (`Sixnet.Overlay.UserGrants.reconcile/1`),
  so one organization that refuses fails the whole run: the person's grants
  in every other organization stay as they were for as long as it refuses.
  """

  use Oban.Worker,
    queue: :overlay,
    max_attempts: 10,
    unique: [
      period: :infinity,
      fields: [:worker, :args],
      keys: [:user_id],
      states: [:available, :scheduled, :retryable]
    ]

  alias Sixnet.Overlay.UserGrants

  @spec enqueue(Ecto.UUID.t()) :: {:ok, Oban.Job.t()} | {:error, Ecto.Changeset.t()}
  def enqueue(user_id), do: %{user_id: user_id} |> new() |> Oban.insert()

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"user_id" => user_id}}) do
    case UserGrants.reconcile(user_id) do
      {:ok, _outcome} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end
end
