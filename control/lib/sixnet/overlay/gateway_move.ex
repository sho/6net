defmodule Sixnet.Overlay.GatewayMove do
  @moduledoc """
  Moves the installation's gateway from the node it is on to another.

  The gateway is one node with a listener in every network it serves, and the
  listener in the platform's own network says which node it is. A move is
  four acts, each an operator's, and a job:

    1. another node joins as the gateway's machine, with a key
       `Sixnet.Overlay.GatewayBootstrap.another/1` mints;
    2. `begin/1` takes the old node's listener out of the platform's own
       network and places the new node there. From then the new node is the
       installation's gateway, and every network still holds the old node's
       listener;
    3. `out_of/2` moves a network, or all of them: it removes the old node's
       listener there, revokes the ways the old node had to services there as
       the gateway, and places the new node, which is given them. The old
       node keeps its place there, with its address;
    4. `finish/2` ends the old node's places, once it is the gateway nowhere
       and another node is the installation's, and revokes it. The move is over.

  In each network, the platform's own among them, the removal, the
  revocations and the placement are one transaction. So no network is committed without a
  gateway by a move: its nodes do not wait for one, and each is rendered with
  the new gateway's rules where it had the old one's. Where the placement is
  refused the removal is taken back with it, and the network is as it was.
  `Sixnet.Overlay.GatewayPlacementWorker` places the gateway in a network
  that has none, within its minute, as it does for any network: after a move
  it has nothing to do.

  Nothing here removes a listener unless there is a node to place after it.
  `begin/1` does nothing until a node has joined after the gateway's, and
  `out_of/2` removes only the listener of a node that is not the
  installation's gateway. Each can be run again: a second run finds nothing
  to remove. Each has a `:dry_run` that says what it would do and writes
  nothing.

  Two things end a move part way. A node that joined and is not the one that
  was meant is ended by `discard/1`, before it is named. A new node that is
  revoked after it was named leaves the installation with no gateway: every
  network not yet moved keeps the old node, and those that were moved have
  none. Another move ends that. A key is minted, `begin/1` places the node that
  joins with it, `out_of/2` moves the networks that kept the old node, and
  `Sixnet.Overlay.GatewayPlacementWorker` places it in those that have none.

  Operators reach these through `Sixnet.Release`. `docs/gateway-move.md` is
  the whole procedure.
  """

  import Ecto.Query

  alias Sixnet.Actor
  alias Sixnet.AfterCommit
  alias Sixnet.Overlay
  alias Sixnet.Overlay.GatewayBootstrap
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.Nodes
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.Platform
  alias Sixnet.Overlay.ReachGrants
  alias Sixnet.Overlay.Services
  alias Sixnet.Repo

  @reason "the gateway moved to another node"
  @finished "the gateway moved to another node, and the move is over"
  @discarded "it joined to take the gateway and was discarded"

  @typedoc """
  What `begin/1` did, or with `:dry_run` would do: `from` is the node the
  gateway was on, `nil` where its listener had been removed already.
  """
  @type begun :: {:moved | :would_move, %{from: Node.t() | nil, to: Node.t()}}

  @doc """
  Names the node that joined for the move the installation's gateway.

    * `{:ok, {:moved, %{from: old, to: new}}}`: the old node's listener is out
      of the platform's own network and the new node is placed there, in one
      transaction: the installation is not committed without a gateway.
    * `{:ok, {:would_move, …}}` with `dry_run: true`, and nothing written.
    * `{:ok, {:nothing, gateway}}`: no node has joined after the gateway's, so
      there is nothing to move to and nothing is removed. This is also what a
      second run answers.
    * `{:error, :no_gateway}`: there is no gateway and none was moved from.
    * `{:error, :no_successor}`: the old node's listener was removed before,
      and no node that joined after it is there to place.

  A run that cannot place the new node takes the removal back and answers
  the placement's error: the old node is the gateway still. Where the old
  node's listener was removed before, by some other act, `from` is `nil` and
  the new node is placed.
  """
  @spec begin(dry_run: boolean()) ::
          {:ok, begun() | {:nothing, Node.t()}} | {:error, term()}
  def begin(opts \\ []) do
    dry? = Keyword.get(opts, :dry_run, false)
    gateway = Overlay.platform_gateway_node()
    from = gateway || GatewayBootstrap.moved_from()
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

    together(Network.platform_id(), fn ->
      with :ok <- remove(actor, gateway && standing(Network.platform_id(), gateway.id)),
           {:ok, _placed} <- Overlay.place_gateway(actor, new, Overlay.platform_organization()) do
        {:ok, {:moved, %{from: gateway, to: new}}}
      end
    end)
  end

  defp remove(_actor, nil), do: :ok

  # The listener, and then the paths its node held as the gateway there. The
  # paths are drawn for the gateway alone (`Sixnet.Overlay.Render`), so what
  # this ends is the rows: none is left active that opens nothing.
  defp remove(actor, %NodeService{node_id: node_id, organization_id: network} = listener) do
    with {:ok, _removed} <- Services.remove(actor, listener, @reason),
         {:ok, _revoked} <-
           ReachGrants.revoke_defaults_for_grantee_in_org(actor, node_id, network, @reason),
         do: :ok
  end

  @doc """
  Ends a node that joined for a move and is not the one that was meant, before
  it is any network's gateway. It is revoked, which is final: it leaves the
  network, `begin/1` no longer finds it, and
  `Sixnet.Overlay.GatewayBootstrap.another/1` mints a key again. No network
  loses anything by it, since the node was given nothing by joining.

    * `{:ok, {:revoked, node}}`, or `{:ok, {:already_revoked, node}}` with
      nothing written.
    * `{:error, :not_found}`: there is no such node.
    * `{:error, :not_the_gateways}`: the node did not join as the gateway's
      machine, so no move would go to it: a tenant's device, or another
      machine of the platform's.
    * `{:error, :gateway}`: it is the installation's gateway.
    * `{:error, {:gateway_of, networks}}`: it has the gateway's listener in
      these networks, as the old node has until each is moved.
    * `{:error, :was_gateway}`: it had the listener somewhere and has it
      nowhere now, so a move came from it.

  What it refuses is asked under the lock `begin/1` takes first, so a node is
  not named the gateway while it is discarded.
  """
  @spec discard(Ecto.UUID.t()) ::
          {:ok, {:revoked | :already_revoked, Node.t()}}
          | {:error,
             :not_found
             | :not_the_gateways
             | :gateway
             | {:gateway_of, [Network.t()]}
             | :was_gateway
             | term()}
  def discard(node_id) when is_binary(node_id) do
    with {:ok, node} <- fetch(node_id), do: revoke(node, @discarded, &discardable/1)
  end

  defp fetch(node_id) do
    with {:ok, id} <- Ecto.UUID.cast(node_id),
         %Node{} = node <- Repo.get(Node, id) do
      {:ok, node}
    else
      _none -> {:error, :not_found}
    end
  end

  # Revokes the node where `allowed` answers `:ok` for it under the locks.
  defp revoke(%Node{id: id}, reason, allowed),
    do: Nodes.with_fresh_orgs(fn -> revoke_together(id, reason, allowed) end)

  # The placement's lock first and the ledgers after it, as in `together/2`.
  # The ledgers are those of every network the node is in, for a revocation.
  defp revoke_together(id, reason, allowed) do
    platform = Overlay.platform_organization()

    AfterCommit.transact(fn ->
      Platform.placing(platform.id, fn ->
        seeded = MapSet.new(Nodes.revocation_org_ids(id))

        with :ok <- Grants.lock_organizations(MapSet.to_list(seeded)),
             %Node{status: :active} = node <- Repo.get!(Node, id),
             :ok <- allowed.(node),
             {:ok, revoked} <-
               Nodes.release(actor(platform.id), node, platform.tenant_id, reason, seeded) do
          {:ok, {:revoked, revoked}}
        else
          %Node{} = node -> {:ok, {:already_revoked, node}}
          {:error, reason} -> {:error, reason}
        end
      end)
    end)
  end

  defp discardable(%Node{} = node) do
    case listened(node) do
      :was_gateway -> {:error, :was_gateway}
      :never -> if GatewayBootstrap.joined?(node), do: :ok, else: {:error, :not_the_gateways}
      {:error, reason} -> {:error, reason}
    end
  end

  # What the node is to the networks as their gateway: an error where it is
  # the gateway of one, and otherwise whether it ever was.
  defp listened(%Node{id: id}) do
    listeners =
      Repo.all(
        from(service in NodeService,
          join: network in Network,
          on: network.id == service.organization_id,
          where: service.node_id == ^id and service.kind == :gateway,
          order_by: network.id,
          select: {service.status, network}
        )
      )

    serves = for {status, network} <- listeners, status != :removed, do: network

    cond do
      Enum.any?(serves, &(&1.id == Network.platform_id())) -> {:error, :gateway}
      serves != [] -> {:error, {:gateway_of, serves}}
      listeners != [] -> :was_gateway
      true -> :never
    end
  end

  @typedoc """
  The places a run of `finish/2` ended, or with `:dry_run` would end, by their
  networks in the order of their ids, and how many had ended before it.
  """
  @type ended :: %{networks: [Network.t()], before: non_neg_integer()}

  @doc """
  Ends a move: the node the gateway was moved from leaves every network and is
  revoked, once it is the gateway of none and another node is the installation's
  gateway. The revocation is final, and the node's addresses are not given out
  again. It needs nothing of the node's own,
  so it is the way where its state directory is lost.

  The node's place in each network but the platform's own is ended first, each
  in a transaction of its own. The revocation is the last, and ends the place in
  the platform's own. A run that stops part way leaves the node active with the
  places that are left, and the next run ends those.

    * `{:ok, {:revoked, node, ended}}`, or `{:ok, {:already_revoked, node}}`
      with nothing written.
    * `{:ok, {:already_revoked, node, ended}}`: something else, such as another
      run, revoked it after this one had ended the places in `ended`.
    * `{:ok, {:would_revoke, node, ended}}` with `dry_run: true`, and nothing
      written.
    * `{:error, :not_found}`: there is no such node.
    * `{:error, :gateway}`: it is the installation's gateway.
    * `{:error, {:gateway_of, networks}}`: it has the gateway's listener in
      these networks, which `out_of/2` has not moved.
    * `{:error, :never_gateway}`: it has had the listener nowhere, so no move
      came from it. `discard/1` ends one that joined for a move.
    * `{:error, :no_gateway}`: the installation has no gateway. A listener that
      was removed can be put back, and a node that was revoked cannot.
    * `{:error, {:part_way, reason, ended}}`: it stopped for `reason`, any of
      these or another, and `ended` are the places it had ended by then. An
      error the database raised at a place or in the revocation is told so
      where no place had ended too, and `reason` is its exception.

  All of it is asked before the first place, under the locks of each place that
  is ended, and under `discard/1`'s for the revocation.
  """
  @spec finish(Ecto.UUID.t(), dry_run: boolean()) ::
          {:ok,
           {:revoked | :would_revoke | :already_revoked, Node.t(), ended()}
           | {:already_revoked, Node.t()}}
          | {:error,
             :not_found
             | :gateway
             | {:gateway_of, [Network.t()]}
             | :never_gateway
             | :no_gateway
             | {:part_way, term(), ended()}
             | term()}
  def finish(node_id, opts \\ []) when is_binary(node_id) do
    with {:ok, %Node{status: :active} = node} <- fetch(node_id),
         :ok <- finishable(node) do
      places = places(node)
      before = ended_places(node)

      if Keyword.get(opts, :dry_run, false),
        do: {:ok, {:would_revoke, node, %{networks: networks(places), before: before}}},
        else: finish(node, places, before)
    else
      {:ok, %Node{} = node} -> {:ok, {:already_revoked, node}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp finish(%Node{} = node, places, before) do
    {last, first} =
      Enum.split_with(places, fn {_place, network} -> network.id == Network.platform_id() end)

    {ended, stopped} = end_each(node, first)
    told = fn networks -> %{networks: networks, before: before} end

    with nil <- stopped,
         {:ok, {done, revoked}} <-
           answered(fn -> revoke(node, @finished, &finishable/1) end) do
      cond do
        done == :revoked ->
          {:ok, {:revoked, revoked, told.(Enum.sort_by(networks(last) ++ ended, & &1.id))}}

        ended == [] ->
          {:ok, {:already_revoked, revoked}}

        true ->
          {:ok, {:already_revoked, revoked, told.(ended)}}
      end
    else
      {:error, reason} when ended == [] and not is_exception(reason) -> {:error, reason}
      {:error, reason} -> {:error, {:part_way, reason, told.(ended)}}
    end
  end

  # What the database raised, as an error, so that a run says what it had ended.
  defp answered(step) do
    step.()
  rescue
    error in [Postgrex.Error, DBConnection.ConnectionError] -> {:error, error}
  end

  # The networks whose place this ended, and the error it stopped at or nil. A
  # place that another run ended meanwhile is that run's.
  defp end_each(node, places) do
    {ended, stopped} =
      Enum.reduce_while(places, {[], nil}, fn {place, network}, {ended, nil} ->
        case answered(fn -> end_place(node, place) end) do
          {:ok, :ended} -> {:cont, {[network | ended], nil}}
          {:ok, :gone} -> {:cont, {ended, nil}}
          {:error, reason} -> {:halt, {ended, {:error, reason}}}
        end
      end)

    {Enum.reverse(ended), stopped}
  end

  # As a revocation ends it: the place names the node it ends with.
  defp end_place(%Node{id: node_id} = node, %NodeGrant{id: id, organization_id: network_id}) do
    together(network_id, fn ->
      with %NodeGrant{status: :active} = place <- Repo.get!(NodeGrant, id),
           :ok <- if(may_be_refused?(node), do: finishable(node), else: :ok),
           {:ok, _ended} <-
             Grants.deactivate(
               actor(network_id),
               place,
               "the node was revoked: #{@finished}",
               ended_with: node_id
             ) do
        {:ok, :ended}
      else
        %NodeGrant{} -> {:ok, :gone}
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  # `finishable/1` reads every network the node was the gateway of, which is too
  # much to ask again at each of them. This asks no more than whether it would
  # refuse now.
  defp may_be_refused?(%Node{id: id}) do
    is_nil(Overlay.platform_gateway_node()) or
      Repo.exists?(from(service in standing(), where: service.node_id == ^id))
  end

  # That the installation's gateway is this node is `listened/1`'s to say.
  defp finishable(%Node{} = node) do
    case listened(node) do
      :never -> {:error, :never_gateway}
      {:error, :gateway} -> {:error, :gateway}
      heard -> if Overlay.platform_gateway_node(), do: over(heard), else: {:error, :no_gateway}
    end
  end

  defp over(:was_gateway), do: :ok
  defp over({:error, reason}), do: {:error, reason}

  # The node's places that stand, each with its network.
  defp places(%Node{id: id}) do
    Repo.all(
      from(place in NodeGrant,
        join: network in Network,
        on: network.id == place.organization_id,
        where: place.node_id == ^id and place.status == :active,
        order_by: network.id,
        select: {place, network}
      )
    )
  end

  defp networks(places), do: for({_place, network} <- places, do: network)

  defp ended_places(%Node{id: id}) do
    Repo.aggregate(
      from(place in NodeGrant, where: place.node_id == ^id and place.status != :active),
      :count
    )
  end

  @typedoc """
  One network's old listener and what became of it: `:removed`, with the
  gateway placed in its stead; `:would_remove` with `:dry_run`;
  `{:kept, :gateway_removed}` where the gateway would not be placed after it,
  so nothing was tried; `:gone` where another run removed it while this one
  ran, and nothing was written; or `{:error, reason}` where the removal or
  the placement was refused or failed, and the network is as it was.
  """
  @type step :: %{
          network: Network.t(),
          node_id: Ecto.UUID.t(),
          result: :removed | :would_remove | :gone | {:kept, atom()} | {:error, term()}
        }

  @doc """
  Moves `target` to the installation's gateway: a network's id, or `:all` for
  every network. There is no default: every network is asked for by that
  word. In each network the old node's listener is removed and the gateway is
  placed, in one transaction, so no state that is committed has the network
  without a gateway. A network whose move is refused or fails is left as it
  was, with `{:error, reason}`, and the others go on.

  The old node's listener is a gateway listener that is not removed, on a node
  that is not the installation's gateway. One gateway listener stands in a
  network at a time, so a network whose listener is the gateway's own has
  none: the platform's own network after `begin/1`, every network before it,
  and each network a second run comes to. A listener is kept, with
  `{:kept, :gateway_removed}`, where the gateway's own listener in that
  network was removed before: a placement does not put it back, so the move
  is not tried.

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
              true -> moved(listener, network, gateway)
            end

          %{network: network, node_id: listener.node_id, result: result}
        end

      {:ok, %{gateway: gateway, steps: steps}}
    end
  end

  # The networks the gateway's own listener was removed from. The gateway is
  # placed in none of them again (`Platform.place_gateway/3` refuses it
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

  # One network's move: the old node's listener out and the gateway in, or
  # neither. The listener is read again under the locks: one that another run
  # removed meanwhile is not removed a second time.
  defp moved(%NodeService{id: id}, %Network{} = network, %Node{} = gateway) do
    move =
      together(network.id, fn ->
        with %NodeService{} = listener <-
               Repo.one(where(standing(), [service], service.id == ^id)),
             :ok <- remove(actor(network.id), listener),
             {:ok, _placed} <-
               Overlay.place_gateway(actor(Network.platform_id()), gateway, network) do
          {:ok, :removed}
        else
          nil -> {:ok, :gone}
          {:error, reason} -> {:error, reason}
        end
      end)

    case move do
      {:ok, result} -> result
      {:error, reason} -> {:error, reason}
    end
  end

  # A removal and a placement in one network, as one transaction. The
  # placement's own writes are three transactions when it is called by itself
  # and are this one here.
  #
  # The locks are taken first and in the order every other writer takes them:
  # the placement's (`Sixnet.Overlay.Platform.placing/2`), then the
  # network's ledgers (`Sixnet.Overlay.Grants.lock_organizations/1`). The
  # removal alone would take the services' ledger and the placement after it
  # the grants', which is the other way round from a device that is enrolling
  # there. The placement inside asks for its lock again and has it already.
  defp together(network_id, fun) do
    AfterCommit.transact(fn ->
      Platform.placing(network_id, fn ->
        with :ok <- Grants.lock_organizations([network_id]), do: fun.()
      end)
    end)
  end

  defp old_listeners(target, %Node{id: gateway}) do
    listeners =
      from(service in standing(),
        join: network in Network,
        on: network.id == service.organization_id,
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
      from(service in standing(),
        where: service.organization_id == ^network and service.node_id == ^node_id
      )
    )
  end

  defp standing,
    do:
      from(service in NodeService, where: service.kind == :gateway and service.status != :removed)

  defp actor(network), do: Actor.system(:gateway_move, network_id: network)
end
