defmodule Sixnet.Overlay.RuntimeRevocationWorker do
  @moduledoc """
  Durable retry for a requested runtime revocation
  (`Sixnet.Overlay.RuntimeRevocation.request/1`). The job commits with that
  decision and shares the synchronous revocation path.
  """
  use Oban.Worker,
    queue: :overlay,
    max_attempts: 5,
    unique: [
      period: :infinity,
      fields: [:worker, :args],
      keys: [:runtime_id],
      states: [:available, :scheduled, :executing, :retryable]
    ]

  require Logger
  import Ecto.Query
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.Revocation
  alias Sixnet.Repo
  alias Sixnet.Subjects.Subject

  def enqueue(runtime_id), do: %{runtime_id: runtime_id} |> new() |> Oban.insert()

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"runtime_id" => id}} = job) do
    case Repo.get(Subject, id) do
      nil ->
        Logger.debug("Runtime revocation already absent - runtime_id: #{id}")
        :ok

      run ->
        case Revocation.revoke_runtime(run) do
          {:ok, :already_revoked} ->
            Logger.debug("Runtime revocation already complete - runtime_id: #{id}")
            :ok

          {:ok, _revoked} ->
            :ok

          {:error, reason} ->
            if job.attempt >= job.max_attempts do
              ids = Repo.all(from(n in Node, where: n.case_runtime_id == ^id, select: n.id))

              Logger.error(
                "Runtime revocation exhausted - runtime_id: #{id}, node_ids: #{Enum.join(ids, ",")}"
              )
            end

            {:error, reason}
        end
    end
  end
end
