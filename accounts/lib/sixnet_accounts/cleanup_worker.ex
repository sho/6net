defmodule SixnetAccounts.CleanupWorker do
  @moduledoc "Deletes, once an hour, the rows that have stopped meaning anything."

  use Oban.Worker, queue: :maintenance, max_attempts: 1

  @impl Oban.Worker
  def perform(_job) do
    SixnetAccounts.RateLimit.prune()
    SixnetAccounts.Orgs.Invites.prune()
    SixnetAccounts.Accounts.prune()
    SixnetAccounts.Cli.DeviceAuth.prune()
  end
end
