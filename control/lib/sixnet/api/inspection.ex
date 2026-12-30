defmodule Sixnet.Api.Inspection do
  @moduledoc """
  What a tenant may read about how its networks are doing.

  `Sixnet.Overlay` answers these for an operator, who may see the platform's
  gateway and the head whole. A tenant gets its own nodes whole, and of the
  gateway only that it is there and can be reached.
  """

  alias Sixnet.Api.Lookup
  alias Sixnet.Api.Params
  alias Sixnet.Overlay
  alias Sixnet.Overlay.TenantView
  alias Sixnet.Snapshot
  alias Sixnet.Tenants.Tenant

  @type error :: {:error, atom() | {atom(), map()}}

  @doc """
  The documents the head and the node were last given, or those numbered
  `revision`. Only for a node the tenant has now: the gateway's name every
  network it is in, and one the tenant has let go of goes on being given more for
  as long as another tenant has it, so it is `{:error, :not_found}` from then on.
  And only in a network the node holds an address in now: where its place there
  has ended it is `{:error, :not_found}`, current or numbered, as it is among
  the network's nodes. What it was last given there named the address it held,
  and is not the network's to show once the node is not in it.
  Where the device is another tenant's too, only what is in this tenant's
  networks, with the gateway and egress those networks give it and numbered
  as this tenant has seen it change (`Sixnet.Overlay.TenantView`).

  The answer is of one moment (`Sixnet.Snapshot`): whose the device is, which
  networks the tenant has, what is stored and its number. The gateway and egress
  of a device another tenant has too are those of that moment, whichever
  revision is asked for.
  """
  @spec world(Tenant.t(), term(), term(), String.t() | nil) :: {:ok, map()} | error()
  def world(tenant, network_id, node_id, revision) do
    Snapshot.transact(fn ->
      with {:ok, network} <- Lookup.network(tenant, network_id),
           {:ok, node} <- Lookup.node(tenant, network, node_id),
           {:ok, revision} <- revision(revision) do
        if TenantView.shared?(node.id, tenant.id),
          do: shared_world(tenant, node, revision),
          else: own_world(tenant, network, node, revision)
      end
    end)
  end

  defp own_world(tenant, network, node, revision) do
    case Overlay.world(network, node.id, revision) do
      {:error, {:no_such_revision, _asked}} -> {:error, :not_found}
      {:ok, documents} -> {:ok, TenantView.documents(documents, node.id, tenant.id)}
    end
  end

  # A numbered World there is none of is not found, as for any device.
  defp shared_world(tenant, node, revision) do
    case TenantView.own(node.id, tenant.id, revision) do
      %{world: nil} when revision != :current -> {:error, :not_found}
      documents -> {:ok, documents}
    end
  end

  defp revision(nil), do: {:ok, :current}
  defp revision(revision), do: positive(revision, 2_147_483_647)

  @doc "The network's nodes and the connections its policy permits."
  @spec map(Tenant.t(), term()) :: {:ok, map()} | error()
  def map(tenant, network_id) do
    with {:ok, network} <- Lookup.network(tenant, network_id) do
      own = Lookup.node_ids(tenant, network)
      map = Overlay.network(network)

      # `local_network` is the addresses of the host a node runs on.
      machines =
        Enum.map(map.machines, fn machine ->
          if machine.node_id in own, do: machine, else: %{machine | local_network: nil}
        end)

      {:ok, %{map | machines: machines}}
    end
  end

  @doc "Whether the head answers and is keeping up, and which nodes need attention."
  @spec health(Tenant.t(), term()) :: {:ok, map()} | error()
  def health(tenant, network_id) do
    with {:ok, network} <- Lookup.network(tenant, network_id) do
      own = Lookup.node_ids(tenant, network)
      health = Overlay.health(network)

      {:ok,
       %{
         health
         | # The sequence numbers count every tenant's changes.
           fan_out: Map.take(health.fan_out, [:lag, :served_at]),
           below_capver_floor: Enum.filter(health.below_capver_floor, &(&1.node_id in own)),
           # A config another tenant's change wrote is not this one's to hear of.
           stale_config_revisions:
             health.stale_config_revisions
             |> Enum.filter(&(&1.node_id in own))
             |> TenantView.stale(tenant.id)
       }}
    end
  end

  @doc "Bytes to and from `machine`, or between it and `peer`, over `window`."
  @spec traffic(Tenant.t(), term(), map()) :: {:ok, map()} | error()
  def traffic(tenant, network_id, params) do
    with {:ok, network} <- Lookup.network(tenant, network_id) do
      Overlay.organization_traffic(network, Map.take(params, ~w(machine peer window top)))
    end
  end

  @timeline_default 50
  @timeline_max 200

  @doc """
  What happened in the network, newest first: at most `limit` events, and those
  before the time `before`. `node_id` narrows it to a node the tenant has, or
  had, in the network. A node's own events are told for as long as the tenant
  had it and it had a place in the network (`Sixnet.Overlay.Inspection.timeline/2`,
  "What is told of a device itself"), and the gateway's, which say what the
  platform's operators did, not at all.

  The answer is the same whether or not another tenant has the node too.
  """
  @spec timeline(Tenant.t(), term(), map()) :: {:ok, [map()]} | error()
  def timeline(tenant, network_id, params) do
    with {:ok, network} <- Lookup.network(tenant, network_id),
         {:ok, limit} <- limit(params["limit"]),
         {:ok, before} <- before(params["before"]),
         {:ok, node} <- timeline_node(tenant, network, params["node_id"]) do
      events =
        Overlay.timeline(network, limit: limit, before: before, node: node, platform_nodes: false)

      {:ok, Enum.map(events, &as_told/1)}
    end
  end

  # A node is `revoked` by the last tenant to let it go, and by any other only
  # its claim is ended. Which of the two it was says whether another has it.
  defp as_told(%{ledger: :node_events, type: "claim_ended"} = event),
    do: %{event | type: "revoked"}

  defp as_told(event), do: event

  defp limit(nil), do: {:ok, @timeline_default}
  defp limit(limit), do: positive(limit, @timeline_max)

  defp before(nil), do: {:ok, nil}
  defp before(at), do: Params.queried_time(at)

  defp timeline_node(_tenant, _network, nil), do: {:ok, nil}

  defp timeline_node(tenant, network, id),
    do: with({:ok, node} <- Lookup.past_node(tenant, network, id), do: {:ok, node.id})

  @doc """
  Whether `from` may reach `to` on `port`, and by which path or why not.

  A closed network carries nothing: the renderer leaves its paths out of every
  document (`Sixnet.Overlay.RenderWorker`, "A closed organization"), while its
  grants, services and policy stay as they were for a reopening. So between
  two of its nodes the answer is `network_closed` whatever those rows would
  permit, and it is the rows' answer again once the network is reopened. A
  request that cannot be read, and an end that is not the network's, are
  answered as in an open one.
  """
  @spec check(Tenant.t(), term(), map()) :: {:ok, map()} | error()
  def check(tenant, network_id, %{"from" => from, "to" => to, "port" => port} = params)
      when is_binary(from) and is_binary(to) do
    proto = Map.get(params, "proto", "tcp")

    with {:ok, network} <- Lookup.network(tenant, network_id),
         {:ok, port} <- positive(port, 65_535) do
      case Overlay.check(network, from, to, port, proto) do
        {:denied, %{reason: :invalid_proto}} ->
          {:error, :invalid}

        {:denied, %{reason: :cross_org}} ->
          {:ok, %{allowed: false, reason: :not_in_network}}

        _path_or_refusal when not is_nil(network.closed_at) ->
          {:ok, %{allowed: false, reason: :network_closed}}

        {:allowed, path} ->
          {:ok, path |> Map.take([:reach_grant_id, :basis, :service]) |> Map.put(:allowed, true)}

        {:denied, %{reason: reason}} ->
          {:ok, %{allowed: false, reason: reason}}
      end
    end
  end

  def check(tenant, network_id, _params) do
    with {:ok, _network} <- Lookup.network(tenant, network_id), do: {:error, :invalid}
  end

  defp positive(value, max) when is_binary(value) do
    case Integer.parse(value) do
      {number, ""} when number in 1..max//1 -> {:ok, number}
      _out_of_range -> {:error, :invalid}
    end
  end

  defp positive(_value, _max), do: {:error, :invalid}
end
