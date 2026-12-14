defmodule Sixnet.Overlay.UserGrantWorker do
  @moduledoc """
  Runs `Sixnet.Overlay.UserGrants.reconcile/1` for one person, off the
  request path that noticed them.

  Unique per person across `:available`, `:scheduled` and `:retryable` — the
  incomplete states MINUS `:executing`, for `Sixnet.Overlay.RenderWorker`'s
  reason: a run already executing has read the memberships, and a membership
  that commits while it runs would otherwise be coalesced into a job that
  never saw it. So a GenDesk that connects, fetches its organizations and
  reconnects still enqueues one run rather than three, and a membership
  written mid-run queues a second. The two may be picked up together;
  `UserGrants.reconcile/1` serialises them under the person's advisory lock,
  so the later one reads what the earlier wrote and changes nothing.
  """

  use Oban.Worker,
    queue: :overlay,
    max_attempts: 3,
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
