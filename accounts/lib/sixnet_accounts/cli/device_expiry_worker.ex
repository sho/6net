defmodule SixnetAccounts.Cli.DeviceExpiryWorker do
  @moduledoc """
  Each minute: tells the control API of any device's sign-in expiry it has
  not been told of yet (`SixnetAccounts.Cli.DeviceExpiry`). That is the one
  every device was given when expiry began, and any renewal whose sending
  after its login got no answer.
  """

  use Oban.Worker, queue: :maintenance, max_attempts: 1

  alias SixnetAccounts.Cli.DeviceExpiry
  alias SixnetAccounts.Control.State

  @impl Oban.Worker
  def perform(_job) do
    if State.admit() == :ok, do: DeviceExpiry.deliver_waiting()
    :ok
  end
end
