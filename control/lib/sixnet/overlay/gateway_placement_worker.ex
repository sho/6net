defmodule Sixnet.Overlay.GatewayPlacementWorker do
  @moduledoc """
  Every minute, places the installation's gateway in every open network that
  holds a place and has no gateway.

  A node is rendered for all its networks or for none, and the gateway is one
  node with a place in every network it serves. So one network left with the
  gateway placed and no approved listener makes the gateway's own node wait,
  and while it waits it is told of no new device in any network. Before this
  worker, what ended that was the next enrolment minted in that network, or a
  membership of a person with a device there: a quiet network held the gateway
  for every other. Now it is a minute.

  A pass asks one question, `Sixnet.Overlay.Grants.networks_without_gateway/0`,
  and for each network it answers calls
  `Sixnet.Overlay.Platform.place_gateway/3` with the node that is the
  installation's gateway (`Sixnet.Overlay.Platform.gateway_node/0`), which is
  what an enrolment there does. A steady pass is that one question and the two
  reads that find the gateway, and writes nothing. The actor is the system
  principal with source `:gateway_placement`, so the facts say what placed
  them.

  ## What it finishes

    * a placement that stopped half way: the address given and no listener, or
      the listener declared and not approved. A network holding nothing but the
      gateway's own address is one of these, since an enrolment places the
      gateway before its device exists;
    * a network the gateway was never placed in though a device has a place
      there;
    * in a move of the gateway, each network whose old listener was removed:
      it is given the new node, once the platform's own network names it.

  ## What it leaves

    * **A listener removed on the node that is still the gateway.** A removal
      is somebody's act and a job does not undo it. The network is reported
      here, and its `health` says `gateway.status: "removed"`.
    * **A network whose gateway is another node's.** Replacing it is a swap an
      operator makes.
    * **An installation with no gateway**, which includes the time in a move
      between the old node's listener leaving the platform's own network and
      the new node's being placed there. Somebody has to say which node the
      gateway is.

  ## Beside an enrolment or a reconcile

  A placement is not an event: a second one finds what the first wrote. Two at
  once in one network are taken one at a time (the placement's session lock),
  so the second finds the first's work and writes nothing. One that is refused
  all the same, in a network that has its gateway by the time it is asked
  again, was beaten to it and is not reported.

  ## One network does not hold the others

  A placement that is refused, or that raises, is that network's alone: the
  pass goes on to the next. A cause is logged at error when first found and at
  info when gone, held in this node's `:persistent_term` as
  `Sixnet.Overlay.RunnerDoorWorker` holds its own, so a restart, or another
  node taking the pass, may log a standing cause again.
  """

  use Oban.Worker, queue: :overlay, max_attempts: 1

  alias Sixnet.Actor
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.Platform

  require Logger

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    case Platform.gateway_node() do
      %Node{} = gateway ->
        report(Enum.flat_map(Grants.networks_without_gateway(), &unplaced(gateway, &1)))

      nil ->
        report([])
    end
  end

  defp unplaced(%Node{id: gateway_id} = gateway, %Network{id: network_id} = network) do
    case place(gateway, network) do
      {:ok, _placement} -> []
      {:error, :gateway_removed} -> [{:removed, network_id, gateway_id}]
      {:error, reason} -> refused(network_id, gateway_id, reason)
    end
  end

  defp place(gateway, network) do
    actor = Actor.system(:gateway_placement, network_id: Network.platform_id())
    Platform.place_gateway(actor, gateway, network)
  rescue
    error -> {:error, {:raised, error.__struct__}}
  end

  defp refused(network_id, gateway_id, reason) do
    if Grants.gateway_service(network_id),
      do: [],
      else: [{:refused, network_id, gateway_id, brief(reason)}]
  end

  # A cause is compared with the last pass's, so it is the refusal's name and
  # not the whole of what a writer answered.
  defp brief(%Ecto.Changeset{errors: errors}), do: {:invalid, Keyword.keys(errors)}
  defp brief(reason), do: reason

  defp report(causes) do
    key = {__MODULE__, :causes}
    standing = :persistent_term.get(key, [])

    Enum.each(causes -- standing, &Logger.error(text(&1)))
    Enum.each(standing -- causes, &Logger.info("No longer so: " <> text(&1)))

    if causes != standing, do: :persistent_term.put(key, causes)
    :ok
  end

  defp text({:removed, network_id, gateway_id}) do
    "Network #{network_id} has no gateway: the listener of the gateway's node #{gateway_id} " <>
      "there was removed, and it is left as it is until an operator puts it back"
  end

  defp text({:refused, network_id, gateway_id, reason}) do
    "Network #{network_id} has no gateway: node #{gateway_id} could not be placed there, " <>
      inspect(reason)
  end
end
