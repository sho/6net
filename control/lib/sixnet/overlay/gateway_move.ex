defmodule Sixnet.Overlay.GatewayMove do
  @moduledoc """
  Moves the installation's gateway from the node it is on to another.

  The gateway is one node with a listener in every network it serves, and the
  listener in the platform's own network says which node it is. A move is
  three acts, each an operator's, and a job:

    1. another node joins as the gateway's machine, with a key
       `Sixnet.Overlay.GatewayBootstrap.another/1` mints;
    2. `begin/1` takes the old node's listener out of the platform's own
       network and places the new node there. From then the new node is the
       installation's gateway, and every network still holds the old node's
       listener;
    3. `out_of/2` removes the old node's listener from a network, or from all.
       The old node keeps its place there, with its address.
       `Sixnet.Overlay.GatewayPlacementWorker` then places the new node in
       each such network, within its minute.

  Nothing here removes a listener unless there is a node to place after it.
  `begin/1` does nothing until a node has joined after the gateway's, and
  `out_of/2` removes only the listener of a node that is not the
  installation's gateway, and only where the gateway can be placed. Each can
  be run again: a second run finds nothing to remove. Each has a `:dry_run`
  that says what it would do and writes nothing.

  Operators reach these through `Sixnet.Release`. `docs/gateway-move.md` is
  the whole procedure.
  """

  import Ecto.Query

  alias Sixnet.Actor
  alias Sixnet.Overlay
  alias Sixnet.Overlay.GatewayBootstrap
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.Services
  alias Sixnet.Repo

  @reason "the gateway moved to another node"

  @typedoc """
  What `begin/1` did, or with `:dry_run` would do: `from` is the node the
  gateway was on, `nil` where an earlier run had removed its listener already.
  """
  @type begun :: {:moved | :would_move, %{from: Node.t() | nil, to: Node.t()}}

  @doc """
  Names the node that joined for the move the installation's gateway.

    * `{:ok, {:moved, %{from: old, to: new}}}`: the old node's listener is out
      of the platform's own network and the new node is placed there. Between
      the two the installation has no gateway, and an enrolment is refused
      `no_gateway`.
    * `{:ok, {:would_move, …}}` with `dry_run: true`, and nothing written.
    * `{:ok, {:nothing, gateway}}`: no node has joined after the gateway's, so
      there is nothing to move to and nothing is removed. This is also what a
      second run answers.
    * `{:error, :no_gateway}`: there is no gateway and none was moved from.
    * `{:error, :no_successor}`: an earlier run removed the old node's
      listener, and the node it was to place is no longer there to place.

  A run that removed the listener and could not place the new node answers
  that placement's error. Run again, it finds the removal done and places the
  node.
  """
  @spec begin(dry_run: boolean()) ::
          {:ok, begun() | {:nothing, Node.t()}} | {:error, term()}
  def begin(opts \\ []) do
    dry? = Keyword.get(opts, :dry_run, false)
    gateway = Overlay.platform_gateway_node()
    from = gateway || moved_from()
    new = from && GatewayBootstrap.successor(from)

    cond do
      is_nil(from) -> {:error, :no_gateway}
      is_nil(new) and is_nil(gateway) -> {:error, :no_successor}
      is_nil(new) -> {:ok, {:nothing, gateway}}
      dry? -> {:ok, {:would_move, %{from: gateway, to: new}}}
      true -> move(gateway, new)
    end
  end

  defp move(gateway, new) do
    actor = actor(Network.platform_id())

    with :ok <- remove(actor, gateway && standing(Network.platform_id(), gateway.id)),
         {:ok, _placed} <- Overlay.place_gateway(actor, new, Overlay.platform_organization()) do
      {:ok, {:moved, %{from: gateway, to: new}}}
    end
  end

  defp remove(_actor, nil), do: :ok

  defp remove(actor, %NodeService{} = listener) do
    with {:ok, _removed} <- Services.remove(actor, listener, @reason), do: :ok
  end

  # The node whose listener an earlier run took out of the platform's own
  # network, where that run did not get as far as placing the new one.
  defp moved_from do
    from(service in NodeService,
      join: node in Node,
      on: node.id == service.node_id,
      where: service.organization_id == ^Network.platform_id(),
      where: service.kind == :gateway and service.status == :removed,
      order_by: [desc: service.updated_at, desc: service.id],
      limit: 1,
      select: node
    )
    |> Repo.one()
  end

  @typedoc """
  One network's old listener and what became of it: `:removed`,
  `:would_remove` with `:dry_run`, `{:kept, reason}` where the gateway could
  not be placed after it, or the error its removal answered.
  """
  @type step :: %{
          network: Network.t(),
          node_id: Ecto.UUID.t(),
          result: :removed | :would_remove | {:kept, atom()} | {:error, term()}
        }

  @doc """
  Removes the old node's gateway listener from `target`: a network's id, or
  `:all` for every network. There is no default: every network is asked for
  by that word.

  The old node's listener is a gateway listener that is not removed, on a node
  that is not the installation's gateway. One gateway listener stands in a
  network at a time, so a network whose listener is the gateway's own has
  none: the platform's own network after `begin/1`, every network before it,
  and each network a second run comes to. A listener is kept, with `{:kept, :gateway_removed}`,
  where the gateway's own listener in that network was removed before: the
  job would not place it there again, and the network would be left with no
  gateway.

  `{:ok, %{gateway: node, steps: steps}}`, in the order of the networks' ids.
  `{:error, :no_gateway}` when the installation has none, and
  `{:error, :not_found}` for an id that is no network's.
  """
  @spec out_of(:all | Ecto.UUID.t(), dry_run: boolean()) ::
          {:ok, %{gateway: Node.t(), steps: [step()]}} | {:error, :no_gateway | :not_found}
  def out_of(target, opts \\ []) when target == :all or is_binary(target) do
    dry? = Keyword.get(opts, :dry_run, false)

    with %Node{} = gateway <- Overlay.platform_gateway_node() || {:error, :no_gateway},
         {:ok, listeners} <- old_listeners(target, gateway) do
      refused = removed_in(gateway)

      steps =
        for {listener, network} <- listeners do
          result =
            cond do
              MapSet.member?(refused, network.id) -> {:kept, :gateway_removed}
              dry? -> :would_remove
              true -> removed(listener)
            end

          %{network: network, node_id: listener.node_id, result: result}
        end

      {:ok, %{gateway: gateway, steps: steps}}
    end
  end

  # The networks the gateway's own listener was removed from. The job places
  # the gateway in none of them again (`Platform.place_gateway/3` refuses it
  # `gateway_removed`), whether or not another node's listener stands there
  # now, so this does not ask `Platform.gateway_removed_in/1`, which leaves
  # out a network where one does.
  defp removed_in(%Node{id: gateway}) do
    from(service in NodeService,
      where: service.node_id == ^gateway,
      where: service.kind == :gateway and service.status == :removed,
      select: service.organization_id
    )
    |> Repo.all()
    |> MapSet.new()
  end

  defp removed(%NodeService{organization_id: network} = listener) do
    case Services.remove(actor(network), listener, @reason) do
      {:ok, _removed} -> :removed
      {:error, reason} -> {:error, reason}
    end
  end

  defp old_listeners(target, %Node{id: gateway}) do
    listeners =
      from(service in NodeService,
        join: network in Network,
        on: network.id == service.organization_id,
        where: service.kind == :gateway and service.status != :removed,
        where: service.node_id != ^gateway,
        order_by: network.id,
        select: {service, network}
      )

    case target do
      :all ->
        {:ok, Repo.all(listeners)}

      id ->
        with {:ok, id} <- Ecto.UUID.cast(id),
             %Network{} <- Repo.get(Network, id) do
          {:ok, Repo.all(where(listeners, [_service, network], network.id == ^id))}
        else
          _none -> {:error, :not_found}
        end
    end
  end

  defp standing(network, node_id) do
    Repo.one(
      from(service in NodeService,
        where: service.organization_id == ^network and service.node_id == ^node_id,
        where: service.kind == :gateway and service.status != :removed
      )
    )
  end

  defp actor(network), do: Actor.system(:gateway_move, network_id: network)
end
