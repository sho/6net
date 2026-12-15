defmodule Sixnet.Idempotency.PruneWorker do
  @moduledoc "Daily: deletes idempotency keys past their retention (`Sixnet.Idempotency.prune/1`)."

  use Oban.Worker, queue: :maintenance, max_attempts: 3

  alias Sixnet.Idempotency

  require Logger

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    deleted = Idempotency.prune()
    Logger.info("idempotency prune: deleted #{deleted} key(s)")
    :ok
  end
end
