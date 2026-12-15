defmodule Sixnet.Overlay.ReachRefusalSweeper do
  @moduledoc """
  Refused 6net attempts are kept thirty days, then deleted whole. A refusal
  is never edited (`reach_refusals_append_only` refuses UPDATE) and expires
  by the row; this is the one DELETE the table sees, daily.
  """

  use Oban.Worker,
    queue: :overlay,
    max_attempts: 3,
    unique: [period: 3600, states: [:available, :scheduled, :executing]]

  import Ecto.Query

  alias Sixnet.AfterCommit
  alias Sixnet.Overlay.ReachRefusal
  alias Sixnet.Overlay.ResourceChanges
  alias Sixnet.Repo

  require Logger

  @retention_days 30

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    {:ok, _deleted} = sweep()
    :ok
  end

  @doc "Deletes every refusal recorded more than thirty days before `now`."
  @spec sweep(DateTime.t()) :: {:ok, %{deleted: non_neg_integer()}}
  def sweep(now \\ DateTime.utc_now()) do
    cutoff = DateTime.add(now, -@retention_days, :day)

    {:ok, deleted} =
      AfterCommit.transact(fn ->
        {deleted, organizations} =
          Repo.delete_all(
            from(r in ReachRefusal, where: r.inserted_at < ^cutoff, select: r.organization_id)
          )

        # Once a day, so every organization that lost a row hears it, whether or
        # not a whole edge went.
        organizations
        |> Enum.uniq()
        |> Enum.each(&ResourceChanges.announce(&1, "reach_refusals", nil))

        {:ok, deleted}
      end)

    Logger.info("reach refusal sweep: deleted #{deleted} row(s) recorded before #{cutoff}")
    {:ok, %{deleted: deleted}}
  end
end
