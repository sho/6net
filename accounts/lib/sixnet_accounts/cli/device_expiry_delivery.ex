defmodule SixnetAccounts.Cli.DeviceExpiryDelivery do
  @moduledoc """
  Tells the control API of one device's sign-in expiry, after a login on it
  (`SixnetAccounts.Cli.DeviceExpiry.deliver/1`).

  A login queues one of these in the transaction that issues its token. So
  the login is answered without waiting for the control API, and the job
  cannot start before the login has committed. It has no unique key: a job
  that takes the place of another's insert can start before the transaction
  that wanted it has committed, and would then find nothing to send. Two
  logins queue two, and the second finds nothing left.

  Its queue, `sign_ins`, runs two at a time. A delivery holds a database
  connection while the control API answers, and the minute's worker
  (`SixnetAccounts.Cli.DeviceExpiryWorker`) makes one delivery at a time
  beside these. So a control API that does not answer takes three of an
  instance's connections for this and no more: two jobs and the worker's
  pass. What a job does not get confirmed is left to that worker.
  """

  use Oban.Worker, queue: :sign_ins

  alias SixnetAccounts.Cli.DeviceExpiry
  alias SixnetAccounts.Control.State

  # Another delivery of the device is on its way: a few seconds, a few times.
  @again_seconds 5
  @turns 5

  @doc "Queues the device's delivery, in the caller's transaction."
  @spec queue(Ecto.UUID.t()) :: :ok
  def queue(node_id) do
    {:ok, _job} = %{node_id: node_id} |> new() |> Oban.insert()
    :ok
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"node_id" => node_id}, meta: meta}) do
    # A snooze is not an attempt, and is counted in the job's `meta`.
    turns = Map.get(meta || %{}, "snoozed", 0)

    with :ok <- State.admit(),
         :busy when turns < @turns <- DeviceExpiry.deliver(node_id) do
      {:snooze, @again_seconds}
    else
      _sent_or_left_to_the_worker -> :ok
    end
  end
end
