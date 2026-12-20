defmodule Sixnet.Api.Inspection do
  @moduledoc """
  What a tenant may read about how its networks are doing.

  `Sixnet.Overlay` answers these for an operator, who may see the platform's
  gateway and the head whole. A tenant gets its own nodes whole, and of the
  gateway only that it is there and can be reached.
  """

  alias Sixnet.Api.Lookup
  alias Sixnet.Overlay
  alias Sixnet.Overlay.TenantView
  alias Sixnet.Tenants.Tenant

  @type error :: {:error, atom() | {atom(), map()}}

  @doc "One node in the network's list."
  @spec get_node(Tenant.t(), term(), term()) :: {:ok, map()} | error()
  def get_node(tenant, network_id, id) do
    with {:ok, network} <- Lookup.network(tenant, network_id),
         {:ok, id} <- Lookup.uuid(id) do
      case Enum.find(Overlay.machines_for_display(network), &(&1.node_id == id)) do
        nil -> {:error, :not_found}
        node -> {:ok, node}
      end
    end
  end

  @doc """
  The documents the head and the node were last given, or those numbered
  `revision`. Only for the tenant's own node: the gateway's name every network
  it is in. Where the device is another tenant's too, only what is in this
  tenant's networks (`Sixnet.Overlay.TenantView`).
  """
  @spec world(Tenant.t(), term(), term(), String.t() | nil) :: {:ok, map()} | error()
  def world(tenant, network_id, node_id, revision) do
    with {:ok, network} <- Lookup.network(tenant, network_id),
         {:ok, node} <- Lookup.node(tenant, network, node_id),
         {:ok, revision} <- revision(revision) do
      case Overlay.world(network, node.id, revision) do
        {:error, {:no_such_revision, _asked}} -> {:error, :not_found}
        {:ok, documents} -> {:ok, TenantView.documents(documents, node.id, tenant.id)}
      end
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
           stale_config_revisions:
             Enum.filter(health.stale_config_revisions, &(&1.node_id in own))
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

  @doc "Whether `from` may reach `to` on `port`, and by which path or why not."
  @spec check(Tenant.t(), term(), map()) :: {:ok, map()} | error()
  def check(tenant, network_id, %{"from" => from, "to" => to, "port" => port})
      when is_binary(from) and is_binary(to) do
    with {:ok, network} <- Lookup.network(tenant, network_id),
         {:ok, port} <- positive(port, 65_535) do
      case Overlay.check(network, from, to, port) do
        {:allowed, path} ->
          {:ok, path |> Map.take([:reach_grant_id, :basis, :service]) |> Map.put(:allowed, true)}

        {:denied, %{reason: :cross_org}} ->
          {:ok, %{allowed: false, reason: :not_in_network}}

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
