defmodule SixnetAccounts.Control do
  @moduledoc """
  Keeps the control API in step with what was decided here.

  Our database decides, and the control API is made to match. No request
  changes both: a change writes a command beside itself
  (`SixnetAccounts.Control.Commands`), and the command is then delivered
  (`SixnetAccounts.Control.Lanes`), by whichever comes first of

    * the request that made the change, which gives it up to three seconds;
    * a job written in the same transaction;
    * a sweep, each minute, of anything those two left behind.
  """

  alias SixnetAccounts.Control.Lanes
  alias SixnetAccounts.Repo

  @doc """
  Delivers the lanes a request has just written to. Call it after the
  transaction has committed.

  `:in_force` when everything in them was delivered in time. Otherwise
  `:taking_effect`: what was begun goes on without the request. `wait_ms` is
  how long to wait, three seconds unless the caller says.
  """
  @spec deliver([Ecto.UUID.t()], non_neg_integer() | nil) :: :in_force | :taking_effect
  def deliver(lanes, wait_ms \\ nil) do
    false = Repo.in_transaction?()
    wait = wait_ms || Application.fetch_env!(:sixnet_accounts, __MODULE__)[:request_wait_ms]

    tasks =
      for lane <- Enum.uniq(lanes) do
        Task.Supervisor.async_nolink(SixnetAccounts.TaskSupervisor, Lanes, :deliver, [lane])
      end

    results =
      for {task, result} <- Task.yield_many(tasks, wait) do
        # Not stopped, only no longer waited for.
        result || Task.ignore(task)
      end

    if Enum.all?(results, &(&1 == {:ok, :done})), do: :in_force, else: :taking_effect
  end
end
