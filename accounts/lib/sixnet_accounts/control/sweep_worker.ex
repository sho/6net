defmodule SixnetAccounts.Control.SweepWorker do
  @moduledoc """
  Each minute: sends on any lane that was left behind, says if a removal is
  late, and checks that the control API is still the one we left.
  """

  use Oban.Worker, queue: :maintenance, max_attempts: 1

  alias SixnetAccounts.Alarm
  alias SixnetAccounts.Control.Anchor
  alias SixnetAccounts.Control.Commands
  alias SixnetAccounts.Control.DeliverWorker
  alias SixnetAccounts.Control.State

  @late_seconds 60

  @impl Oban.Worker
  def perform(_job) do
    case Commands.oldest_removal_seconds() do
      seconds when is_integer(seconds) and seconds > @late_seconds ->
        Alarm.sound(:removal_late, seconds: seconds)

      _none_or_recent ->
        :ok
    end

    if State.admit() == :ok and Anchor.check() != :paused do
      # Beside a job that is waiting for later, since this lane is due now.
      now = [unique: [period: :infinity, keys: [:lane], states: [:available, :executing]]]
      Enum.each(Commands.due_lanes(), &DeliverWorker.queue(&1, now))
    end

    :ok
  end
end
