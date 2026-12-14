defmodule Sixnet.Overlay.Traffic.WorkersTest do
  use Sixnet.DataCase, async: true

  alias Sixnet.Overlay.Traffic.PruneWorker
  alias Sixnet.Overlay.Traffic.RollupWorker

  test "both workers run on an empty table" do
    assert RollupWorker.perform(%Oban.Job{}) == :ok
    assert PruneWorker.perform(%Oban.Job{}) == :ok
  end

  test "both are on the crontab" do
    crontab =
      :sixnet
      |> Application.fetch_env!(Oban)
      |> Keyword.fetch!(:plugins)
      |> Enum.find_value(fn
        {Oban.Plugins.Cron, opts} -> Keyword.fetch!(opts, :crontab)
        _plugin -> nil
      end)

    assert {"7 * * * *", RollupWorker} in crontab
    assert {"29 4 * * *", PruneWorker} in crontab
  end
end
