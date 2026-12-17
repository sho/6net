defmodule SixnetAccounts.Control.DeliverWorker do
  @moduledoc """
  Delivers one lane, and comes back when its first command is due again.

  It starts a few seconds after it is queued, to let the request that queued
  it go first.
  """

  use Oban.Worker,
    queue: :control,
    unique: [period: :infinity, keys: [:lane], states: [:available, :scheduled, :retryable]]

  alias SixnetAccounts.Control.Lanes

  @head_start_seconds 5

  @doc "Queues the lane's delivery, in the caller's transaction."
  @spec queue(Ecto.UUID.t(), keyword()) :: :ok
  def queue(lane, opts \\ [schedule_in: @head_start_seconds]) do
    {:ok, _job} = %{lane: lane} |> new(opts) |> Oban.insert()
    :ok
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"lane" => lane}}) do
    case Lanes.deliver(lane) do
      :done -> :ok
      {:later, seconds} -> {:snooze, seconds}
      :busy -> {:snooze, @head_start_seconds}
      # Until an operator has reconciled, after which the sweep finds it.
      held when held in [:stopped, :paused] -> :ok
    end
  end
end
