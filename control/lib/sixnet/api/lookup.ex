defmodule Sixnet.Api.Lookup do
  @moduledoc """
  Finds a tenant's records for `Sixnet.Api` and the modules beside it.

  Everything is found through the tenant, and anything that is not the
  tenant's is `{:error, :not_found}`, the same as an id that does not exist.

  A node is a tenant's because one of the tenant's subjects has it
  (`Sixnet.Overlay.NodeClaims`), and a device may be several tenants' at once.
  Each finds it as its own: with its own owner, name and status for it, and
  nothing that says another has it too. A tenant that has let a device go finds
  it no longer while it is still on the network for somebody else.

  One node is in every network and no tenant's: the platform's gateway. A
  tenant sees it there, but `node/3` does not find it, so no call that changes
  a node, or reads what only its owner should, can reach it.
  """

  import Ecto.Query

  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaim
  alias Sixnet.Overlay.NodeClaims
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.ReachGrant
  alias Sixnet.Repo
  alias Sixnet.Subjects.Subject
  alias Sixnet.Tenants.Tenant

  @type missing :: {:error, :not_found}

  @spec network(Tenant.t(), term()) :: {:ok, Network.t()} | missing()
  def network(%Tenant{id: tenant_id}, id) do
    with {:ok, id} <- uuid(id), do: found(Repo.get_by(Network, id: id, tenant_id: tenant_id))
  end

  @doc "A person, removed or not."
  @spec person(Tenant.t(), term()) :: {:ok, Subject.t()} | missing()
  def person(%Tenant{id: tenant_id}, id) do
    with {:ok, id} <- uuid(id),
         do: found(Repo.get_by(Subject, id: id, tenant_id: tenant_id, kind: "user"))
  end

  @spec live_person(Tenant.t(), term()) :: {:ok, Subject.t()} | missing()
  def live_person(tenant, id) do
    case person(tenant, id) do
      {:ok, %Subject{removed_at: nil} = person} -> {:ok, person}
      _removed_or_missing -> {:error, :not_found}
    end
  end

  @doc "A node one of the tenant's subjects owns, whatever network it is in."
  @spec node(Tenant.t(), term()) :: {:ok, Node.t()} | missing()
  def node(%Tenant{id: tenant_id} = tenant, id) do
    with {:ok, id} <- uuid(id),
         {:ok, node} <- found(Repo.one(from(n in owned_nodes(tenant), where: n.id == ^id))),
         do: {:ok, NodeClaims.seen_by(node, tenant_id)}
  end

  @doc """
  `node/2`, and also a device the tenant has let go of that somebody else still
  has. For what must answer the same whether or not anybody does: `node/2` finds
  such a device once the last tenant has let it go, which would tell this one
  when that was.
  """
  @spec revocable_node(Tenant.t(), term()) :: {:ok, Node.t()} | missing()
  def revocable_node(%Tenant{id: tenant_id}, id) do
    with {:ok, id} <- uuid(id),
         true <- NodeClaims.ever?(id, tenant_id) || {:error, :not_found},
         {:ok, node} <- found(Repo.get(Node, id)),
         do: {:ok, NodeClaims.seen_by(node, tenant_id)}
  end

  @doc "A node the tenant owns that has, or had, an address in the network."
  @spec node(Tenant.t(), Network.t(), term()) :: {:ok, Node.t()} | missing()
  def node(%Tenant{} = tenant, %Network{} = network, id),
    do: with({:ok, node} <- node(tenant, id), do: placed(node, network))

  @doc "`node/3`, of a node found as `revocable_node/2` does."
  @spec past_node(Tenant.t(), Network.t(), term()) :: {:ok, Node.t()} | missing()
  def past_node(%Tenant{} = tenant, %Network{} = network, id),
    do: with({:ok, node} <- revocable_node(tenant, id), do: placed(node, network))

  defp placed(%Node{id: node_id} = node, %Network{id: network_id}) do
    if Repo.exists?(
         from(g in NodeGrant, where: g.node_id == ^node_id and g.organization_id == ^network_id)
       ),
       do: {:ok, node},
       else: {:error, :not_found}
  end

  @doc "The ids of the tenant's own nodes that have, or had, an address in the network."
  @spec node_ids(Tenant.t(), Network.t()) :: MapSet.t(Ecto.UUID.t())
  def node_ids(%Tenant{} = tenant, %Network{id: network_id}) do
    from(n in owned_nodes(tenant),
      join: g in NodeGrant,
      on: g.node_id == n.id and g.organization_id == ^network_id,
      select: n.id
    )
    |> Repo.all()
    |> MapSet.new()
  end

  defp owned_nodes(%Tenant{id: tenant_id}) do
    claims =
      from(claim in NodeClaim,
        where: claim.node_id == parent_as(:node).id and claim.tenant_id == ^tenant_id,
        where: is_nil(claim.ended_at) or parent_as(:node).status == :revoked
      )

    from(n in Node, as: :node, where: exists(claims))
  end

  @doc "A service on one of the tenant's own nodes."
  @spec service(Tenant.t(), Network.t(), term()) :: {:ok, NodeService.t()} | missing()
  def service(tenant, %Network{id: network_id} = network, id) do
    with {:ok, id} <- uuid(id),
         {:ok, service} <- found(Repo.get_by(NodeService, id: id, organization_id: network_id)),
         {:ok, _node} <- node(tenant, network, service.node_id) do
      {:ok, service}
    end
  end

  @spec path(Network.t(), term()) :: {:ok, ReachGrant.t()} | missing()
  def path(%Network{id: network_id}, id) do
    with {:ok, id} <- uuid(id),
         do: found(Repo.get_by(ReachGrant, id: id, organization_id: network_id))
  end

  @spec uuid(term()) :: {:ok, Ecto.UUID.t()} | missing()
  def uuid(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> {:ok, id}
      :error -> {:error, :not_found}
    end
  end

  defp found(nil), do: {:error, :not_found}
  defp found(record), do: {:ok, record}
end
