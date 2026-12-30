defmodule Sixnet.Overlay.ReplacementWorker do
  @moduledoc """
  Takes a machine's older nodes out once the node that replaces them has joined.

  An enrollment made with `replace: true` (`Sixnet.Overlay.enroll_machine/3`)
  revokes nothing when it is minted. Its `minting` event says that it replaces,
  why, and who asked. The transaction that spends it, an exchange or an attach,
  queues one of these, so the job is there if and only if the node has joined.
  An enrollment that is never used, lapses or is taken back unused queues none.

  ## What it revokes

  Every live node of the machine whose claim is older than the new node's, all
  or none, in one transaction (`Sixnet.Overlay.Nodes.release_older/3`). A node
  that another tenant has too is let go of by this one only. The nodes are read
  when the job runs, and not when the enrollment was minted: one that joined in
  between is replaced too.

  Of two nodes the one that registered last stays, in whichever order their
  jobs run. A job that finds its own node let go of already revokes nothing, so
  it never takes a machine's last node. Running it again revokes nothing more.

  The revocation is written as whoever asked for the replacement, with the
  reason they gave. It is made in a closed network as well: the node that
  replaces the others had joined before the close.

  ## How long a failed run is retried

  Ten times in all, over about twenty minutes, as
  `Sixnet.Overlay.UserGrantWorker` is and for its reasons: a deploy is one of
  them, where a release that does not have this worker fails the job. After the
  tenth the job is discarded and nothing queues another. The machine then has
  its older nodes beside the new one until the next replacement joins, which
  takes them all, or until each is revoked by itself.
  """

  use Oban.Worker, queue: :overlay, max_attempts: 10

  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Overlay.Enrollments
  alias Sixnet.Overlay.Nodes
  alias Sixnet.Repo

  @doc """
  Queues the job if the enrollment was made to replace, in the caller's
  transaction: the one that spends the enrollment.
  """
  @spec enqueue(Enrollment.t()) :: :ok | {:error, Ecto.Changeset.t()}
  def enqueue(%Enrollment{id: id} = enrollment) do
    true = Repo.in_transaction?()

    with %{} <- Enrollments.replacement(enrollment),
         {:ok, _job} <- %{enrollment_id: id} |> new() |> Oban.insert() do
      :ok
    else
      nil -> :ok
      {:error, changeset} -> {:error, changeset}
    end
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"enrollment_id" => id}}) do
    with %Enrollment{} = enrollment <- Repo.get(Enrollment, id),
         %{actor: actor, reason: reason} <- Enrollments.replacement(enrollment),
         {:ok, _revoked} <- Nodes.release_older(actor, enrollment, reason) do
      :ok
    else
      # Deleted with its network since.
      nil -> :ok
      {:error, reason} -> {:error, reason}
    end
  end
end
