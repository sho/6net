defmodule Sixnet.Api.Lookup do
  @moduledoc """
  Finds a tenant's records for `Sixnet.Api` and the modules beside it.

  Everything is found through the tenant, and anything that is not the
  tenant's is `{:error, :not_found}`, the same as an id that does not exist.

  A node is a tenant's because one of the tenant's subjects has it
  (`Sixnet.Overlay.NodeClaims`), and a device may be several tenants' at once.
  Each finds it as its own: with its own owner, name and status for it, and
  nothing that says another has it too.

  **Whether a tenant finds a node is decided by its own claim alone**, and never
  by `nodes.status`. That stays `:active` until the last tenant lets a device go,
  so a lookup that read it would tell one that had let go when another did.
  There are two, and the caller picks by what it is asked for:

    * `node/2` and `node/3` find a node the tenant has now. For what a node is:
      its World, and what it last reported.
    * `past_node/2` and `past_node/3` also find one it has let go of, as
      `:revoked`. For what a node was, and for changes, which are then refused
      for what they are (`:node_not_active`, `:service_removed`).

  One node is in every network and no tenant's: the platform's gateway. A
  tenant sees it there, but `node/3` does not find it, so no call that changes
  a node, or reads what only its owner should, can reach it.
  """

  import Ecto.Query

  alias Sixnet.Overlay.Enrollment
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

  @doc "A node one of the tenant's subjects has now, whatever network it is in."
  @spec node(Tenant.t(), term()) :: {:ok, Node.t()} | missing()
  def node(%Tenant{id: tenant_id} = tenant, id) do
    with {:ok, id} <- uuid(id),
         {:ok, node} <- found(Repo.one(from(n in owned_nodes(tenant), where: n.id == ^id))),
         do: {:ok, NodeClaims.seen_by(node, tenant_id)}
  end

  @doc "`node/2`, and also a node the tenant has let go of, as `:revoked`."
  @spec past_node(Tenant.t(), term()) :: {:ok, Node.t()} | missing()
  def past_node(%Tenant{id: tenant_id}, id) do
    with {:ok, id} <- uuid(id),
         true <- NodeClaims.ever?(id, tenant_id) || {:error, :not_found},
         {:ok, node} <- found(Repo.get(Node, id)),
         do: {:ok, NodeClaims.seen_by(node, tenant_id)}
  end

  @doc """
  A node the tenant has now that holds an address in the network now: one
  `Sixnet.Api.Nodes.in_network/3` lists. A node that had a place there and has
  none is not found, as it is not found among the network's nodes.
  """
  @spec node(Tenant.t(), Network.t(), term()) :: {:ok, Node.t()} | missing()
  def node(%Tenant{} = tenant, %Network{id: network_id}, id) do
    with {:ok, %Node{id: node_id} = node} <- node(tenant, id) do
      if Repo.exists?(
           from(g in NodeGrant,
             where:
               g.node_id == ^node_id and g.organization_id == ^network_id and
                 g.status == :active
           )
         ),
         do: {:ok, node},
         else: {:error, :not_found}
    end
  end

  @doc "`node/3`, and also a node the tenant has let go of, as `:revoked`."
  @spec past_node(Tenant.t(), Network.t(), term()) :: {:ok, Node.t()} | missing()
  def past_node(%Tenant{} = tenant, %Network{} = network, id),
    do: with({:ok, node} <- past_node(tenant, id), do: placed(node, network))

  defp placed(%Node{id: node_id} = node, %Network{id: network_id}) do
    if Repo.exists?(
         from(g in NodeGrant, where: g.node_id == ^node_id and g.organization_id == ^network_id)
       ),
       do: {:ok, node},
       else: {:error, :not_found}
  end

  @doc "The ids of the nodes the tenant has now that have, or had, an address in the network."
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
        where: is_nil(claim.ended_at)
      )

    from(n in Node, as: :node, where: exists(claims))
  end

  @doc "A service on a node the tenant has, or had. Letting a node go removes its services."
  @spec service(Tenant.t(), Network.t(), term()) :: {:ok, NodeService.t()} | missing()
  def service(tenant, %Network{id: network_id} = network, id) do
    with {:ok, id} <- uuid(id),
         {:ok, service} <- found(Repo.get_by(NodeService, id: id, organization_id: network_id)),
         {:ok, _node} <- past_node(tenant, network, service.node_id) do
      {:ok, service}
    end
  end

  @doc "An enrolment in one of the tenant's networks, whatever became of it."
  @spec enrollment(Tenant.t(), term()) :: {:ok, Enrollment.t()} | missing()
  def enrollment(%Tenant{id: tenant_id}, id) do
    with {:ok, id} <- uuid(id) do
      found(
        Repo.one(
          from(enrollment in Enrollment,
            join: network in Network,
            on: network.id == enrollment.organization_id,
            where: enrollment.id == ^id and network.tenant_id == ^tenant_id,
            where: network.id != ^Network.platform_id()
          )
        )
      )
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
