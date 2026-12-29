defmodule Sixnet.Overlay.RunnerDoorWorker do
  @moduledoc """
  Every minute, declares the `vmrunner` door of every configured computer
  runner that lacks one (T-642 D3, X5).

  A runner is an entry in configuration (`Sixnet.Overlay.ComputerRunners`),
  and changing that entry is the act that registers it. This is what follows
  from it: not a second step somebody takes by hand, which could disagree with
  the first, and not part of boot, which runs for every release command and
  every node of a rolling deploy and would leave a node that was not ready
  waiting for the next one. A door is declared only on a configured runner's
  node that holds an active grant in the platform organization
  (`Sixnet.Overlay.Platform.place_runner/2`), and a steady pass writes
  nothing. The actor is the system principal with source
  `:computer_runner_config`, so the facts say what declared them.

  ## It approves only what it first declares

  A door is approved in the transaction that first declares it, and never again.
  One a person removed, or that went with its grant, is re-entered as
  `declared` and waits for a person's Approve: putting it back in service is a
  decision the worker does not overrule. A waiting door is reported.

  ## It never removes

  A deploy with `COMPUTER_RUNNERS` unset, or an old container in a rolling
  deploy, would otherwise cut off a live runner: a removal withdraws every path
  to the service with it. A `vmrunner` service in the platform organization, on
  a node no configured runner names, is reported instead. One in a tenant's
  network is that tenant's own runner, which nothing here configures.

  ## Once per cause, not once per run

  A runner that cannot be given its door, a door waiting for a person, and a
  door no runner is configured for, are each logged at error when first found,
  and at info when gone. The causes standing at the last pass are held in this
  node's `:persistent_term` (as `Sixnet.Desk.Releases.Poll` holds a feed's
  streak) and written only when they change, so a restart, or another node
  taking the pass, may log a standing cause again. A cause is the runner, its
  node and the reason, so a runner that starts failing for another reason says
  so; a waiting door's reason is its latest `removed`, so a second Remove is a
  second cause.
  """

  use Oban.Worker, queue: :overlay, max_attempts: 1

  import Ecto.Query

  alias Sixnet.Actor
  alias Sixnet.Overlay.ComputerRunners
  alias Sixnet.Overlay.FirstClient
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.NodeServiceEvent
  alias Sixnet.Overlay.Platform
  alias Sixnet.Overlay.Services
  alias Sixnet.Repo

  require Logger

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    runners = ComputerRunners.runners()
    report(Enum.flat_map(runners, &unserved/1) ++ unconfigured(runners))
  end

  defp unserved(%{id: runner_id, node_id: node_id}) do
    case place(Repo.get(Node, node_id)) do
      {:ok, %NodeService{status: :approved}} -> []
      {:ok, %NodeService{id: id}} -> [{:waiting, runner_id, node_id, id, removed_event_id(id)}]
      {:error, reason} -> [{:undeclared, runner_id, node_id, reason}]
    end
  end

  defp place(nil), do: {:error, :unknown_node}

  defp place(%Node{} = node),
    do: Platform.place_runner(Actor.system(:computer_runner_config), node)

  defp removed_event_id(service_id) do
    with %NodeServiceEvent{id: id} <- Services.latest_removed(service_id), do: id
  end

  defp unconfigured(runners) do
    configured = Enum.map(runners, & &1.node_id)

    NodeService
    |> where(^FirstClient.where_runner())
    |> where([service], service.status != :removed)
    |> where([service], service.organization_id == ^Network.platform_id())
    |> where([service], service.node_id not in ^configured)
    |> order_by([service], service.id)
    |> Repo.all()
    |> Enum.map(&{:unconfigured, &1.id, &1.node_id})
  end

  defp report(causes) do
    key = {__MODULE__, :causes}
    standing = :persistent_term.get(key, [])

    Enum.each(causes -- standing, &Logger.error(text(&1)))
    Enum.each(standing -- causes, &Logger.info("No longer so: " <> text(&1)))

    if causes != standing, do: :persistent_term.put(key, causes)
    :ok
  end

  defp text({:undeclared, runner_id, node_id, reason}) do
    "Computer runner #{runner_id} has no vmrunner door: node #{node_id} could not be given " <>
      "one, #{inspect(reason)}"
  end

  defp text({:waiting, runner_id, node_id, service_id, removed_id}) do
    "Computer runner #{runner_id}'s vmrunner door is declared and waits for a person to approve " <>
      "it: service #{service_id} on node #{node_id}, removed by event #{inspect(removed_id)}"
  end

  defp text({:unconfigured, service_id, node_id}) do
    "vmrunner service #{service_id} stands on node #{node_id}, which no configured computer " <>
      "runner names; it is left as it is"
  end
end
