defmodule Sixnet.Overlay.NodeUpdate.Reconciler do
  @moduledoc """
  Re-renders the config document of every node whose last rendered `update`
  block differs from the one this deployment would render now: a different
  Connector version, floor, manifest url or checksum.

  A node's document is rendered when its inputs change; a deploy is not an
  input. Without this, a node would learn of a new release only when something
  else about it moved. Runs on a cron every ten minutes, which is also how
  soon a raised `connector_min_version` reaches the fleet.

  Each pass also logs an error when `connector_min_version` is set but not
  published (`NodeUpdate.unpublished_floor/0`). The alarm lives here, not on
  the read path, because the read path is reachable anonymously.
  """

  use Oban.Worker, queue: :overlay, max_attempts: 3

  import Ecto.Query

  require Logger

  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeConfigRevision
  alias Sixnet.Overlay.NodeUpdate
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Repo

  @impl Oban.Worker
  def perform(_job) do
    update = NodeUpdate.release()
    alarm_unpublished_floor(update.latest_version)

    latest_revisions =
      from(r in NodeConfigRevision,
        select: %{node_id: r.node_id, revision: max(r.revision)},
        group_by: r.node_id
      )

    stale =
      from(n in Node,
        join: l in subquery(latest_revisions),
        on: l.node_id == n.id,
        join: r in NodeConfigRevision,
        on: r.node_id == l.node_id and r.revision == l.revision,
        where: n.status == :active,
        where: fragment("?->'update' IS DISTINCT FROM ?", r.rendered, type(^update, :map)),
        select: n.id
      )
      |> Repo.all()

    {:ok, _jobs} = RenderWorker.enqueue(stale)
    {:ok, length(stale)}
  end

  defp alarm_unpublished_floor(latest) do
    case NodeUpdate.unpublished_floor() do
      nil ->
        :ok

      floor ->
        Logger.error(
          "connector_min_version #{inspect(floor)} is set but not published: " <>
            "the shipped Connector is #{inspect(latest)}, and a floor publishes only " <>
            "when both are semver and the floor is not above the shipped version"
        )
    end
  end
end
