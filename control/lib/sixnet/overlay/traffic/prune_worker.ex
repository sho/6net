defmodule Sixnet.Overlay.Traffic.PruneWorker do
  @moduledoc """
  Daily: deletes 6net traffic and coverage hour rows older than thirteen
  months. Minute rows are the hourly `Sixnet.Overlay.Traffic.RollupWorker`'s
  to delete.
  """

  use Oban.Worker,
    queue: :overlay,
    max_attempts: 3,
    unique: [period: 3600, states: [:available, :scheduled, :executing]]

  alias Sixnet.Overlay.Traffic.Store

  require Logger

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    {:ok, %{deleted: deleted}} = Store.prune_hours(DateTime.utc_now())
    Logger.info("traffic prune: deleted #{deleted} hour row(s) older than 13 months")
    :ok
  end
end
