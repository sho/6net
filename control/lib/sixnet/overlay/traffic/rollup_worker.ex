defmodule Sixnet.Overlay.Traffic.RollupWorker do
  @moduledoc """
  Hourly, at seven past: rolls finished hours of 6net traffic and coverage
  minute rows into hour rows — an hour once it is more than 1 h 5 min old
  (A3) — then deletes minute rows older than seven days. See
  `Sixnet.Overlay.Traffic.Store`.
  """

  use Oban.Worker,
    queue: :overlay,
    max_attempts: 3,
    unique: [period: 3600, states: [:available, :scheduled, :executing]]

  alias Sixnet.Overlay.Traffic.Store

  require Logger

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    now = DateTime.utc_now()
    {:ok, %{rolled: rolled, covered: covered}} = Store.rollup(now)
    {:ok, %{deleted: deleted}} = Store.prune_minutes(now)

    Logger.info(
      "traffic rollup: wrote #{rolled} traffic and #{covered} coverage hour row(s); " <>
        "deleted #{deleted} minute row(s) older than 7 days"
    )

    :ok
  end
end
