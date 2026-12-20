defmodule Sixnet.Api.Nodes do
  @moduledoc """
  A tenant's nodes, found by what the client has in hand: a node's id, its
  address, the credential it presented, or the enrolment it joined with.

  A device may be several tenants' at once, and each of these answers for the
  calling tenant alone: its own claim, networks and owner for the node, and
  nothing that says another has it too. A tenant that has let a device go is
  told it is `revoked`, whether or not it is still on the network for somebody
  else, because the difference between the two is another tenant's business.

  The platform's gateway is no tenant's, and is not found here.
  """

  import Ecto.Query

  alias Sixnet.Actor
  alias Sixnet.Api.Lookup
  alias Sixnet.Api.Params
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Repo
  alias Sixnet.Tenants.Tenant

  @type error :: {:error, atom() | Ecto.Changeset.t()}

  @doc """
  The nodes holding an address in the network, with their owner, address and
  presence. `presence` says what a node last reported of itself where the node
  is the tenant's own, and of the gateway only when it was last heard from.
  """
  @spec list(Tenant.t(), term()) :: {:ok, [map()]} | error()
  def list(%Tenant{} = tenant, network_id) do
    with {:ok, network} <- Lookup.network(tenant, network_id) do
      reports =
        tenant |> Lookup.node_ids(network) |> MapSet.to_list() |> Overlay.presence_reports()

      {:ok,
       network
       |> Overlay.machines_for_display()
       |> Enum.map(&%{&1 | presence: Map.get(reports, &1.node_id, &1.presence)})}
    end
  end

  @doc "One node in `list/2`."
  @spec in_network(Tenant.t(), term(), term()) :: {:ok, map()} | error()
  def in_network(tenant, network_id, id) do
    with {:ok, nodes} <- list(tenant, network_id),
         {:ok, id} <- Lookup.uuid(id) do
      case Enum.find(nodes, &(&1.node_id == id)) do
        nil -> {:error, :not_found}
        node -> {:ok, node}
      end
    end
  end

  @doc """
  A node the tenant has, or had, across all of its networks. `network_ids` is
  the tenant's networks it has an address in, and `control_closed` whether the
  tenant has closed every one it could be served from.
  """
  @spec get(Tenant.t(), term()) :: {:ok, map()} | error()
  def get(%Tenant{} = tenant, id) do
    with {:ok, node} <- Lookup.past_node(tenant, id),
         do: {:ok, Map.merge(identity(tenant, node), %{id: node.id, presence: presence(node)})}
  end

  defp identity(%Tenant{id: tenant_id}, %Node{} = node) do
    %{
      name: node.name,
      status: node.status,
      owner: Overlay.node_owner(node),
      network_ids: network_ids(node, tenant_id),
      control_closed: Overlay.node_control_closed?(node, tenant_id)
    }
  end

  defp network_ids(%Node{id: node_id}, tenant_id) do
    Repo.all(
      from(grant in NodeGrant,
        join: network in Network,
        on: network.id == grant.organization_id,
        where: grant.node_id == ^node_id and grant.status == :active,
        where: network.tenant_id == ^tenant_id,
        order_by: network.id,
        select: network.id
      )
    )
  end

  # What a device says of itself is the tenant's to read while it has it.
  defp presence(%Node{status: :active, id: id}),
    do: [id] |> Overlay.presence_reports() |> Map.fetch!(id)

  defp presence(%Node{}), do: nil

  @doc """
  Lets go of a node: it leaves every network of the tenant's, and nothing
  anywhere else. The last tenant to let go of a device revokes it. Letting go
  again answers the same. See `Sixnet.Overlay.release_node/4`.
  """
  @spec release(Tenant.t(), Actor.t(), term(), map()) :: {:ok, Node.t()} | error()
  def release(%Tenant{} = tenant, %Actor{} = actor, id, attrs) do
    reason = Params.reason(attrs, "revoked through the control API")

    with {:ok, node} <- Lookup.past_node(tenant, id),
         do: actor |> Overlay.release_node(node, tenant.id, reason) |> released()
  end

  @doc """
  Whether `credential` is the one the node holds, for a client a node has
  presented it to. Answers who the node is, or `{:error, :invalid_credential}`:
  for a wrong or missing credential and for a revoked node alike.

  A node whose networks are all closed is still who it says. `control_closed`
  is for the client to act on.
  """
  @spec verify_credential(Tenant.t(), term(), term()) :: {:ok, map()} | error()
  def verify_credential(%Tenant{} = tenant, id, credential) do
    with {:ok, node} <- Lookup.past_node(tenant, id) do
      case admitted(node, credential) do
        :ok ->
          identity = tenant |> identity(node) |> Map.delete(:status)
          {:ok, Map.merge(identity, %{ok: true, node_id: node.id})}

        {:error, _why} ->
          {:error, :invalid_credential}
      end
    end
  end

  defp admitted(node, credential) when is_binary(credential),
    do: Overlay.admit_node_credential(node, credential)

  defp admitted(_node, _missing), do: {:error, :bad_credential}

  @doc """
  The node an overlay address is, in which of the tenant's networks. Only an
  address in use: one that a node has given up is nobody's.
  """
  @spec resolve(Tenant.t(), term()) :: {:ok, map()} | error()
  def resolve(%Tenant{id: tenant_id} = tenant, address) do
    with {:ok, address} <- Params.ipv6(address),
         {:ok, %{node: %Node{id: node_id}, grant: grant, organization: network}} <-
           Overlay.resolve_address(address),
         %Network{tenant_id: ^tenant_id} <- network,
         {:ok, node} <- Lookup.node(tenant, node_id) do
      {:ok, %{node_id: node.id, network_id: network.id, grant_id: grant.id, status: node.status}}
    else
      {:error, :invalid} -> {:error, :invalid}
      _unknown_or_not_its_own -> {:error, :not_found}
    end
  end

  @doc """
  How far an enrolment has got, and the node that joined with it. Nothing it
  was issued: the join material is answered once, when it is minted.
  """
  @spec enrollment(Tenant.t(), term()) :: {:ok, map()} | error()
  def enrollment(%Tenant{} = tenant, id) do
    with {:ok, enrollment} <- Lookup.enrollment(tenant, id) do
      {:ok,
       %{
         id: enrollment.id,
         status: enrollment.state,
         network_id: enrollment.organization_id,
         node_id: enrollment.node_id,
         machine_id: enrollment.machine_id,
         person_id: enrollment.user_id
       }}
    end
  end

  @doc """
  Takes an enrolment back, whether or not a device has used it: an open one is
  refused, and the node of one that was used is let go of as `release/4` does.
  Asking again answers the same. See `Sixnet.Overlay.cancel_enrollment/4`.

  `status` is `:revoked` wherever there is a node, and then says nothing of
  whether another tenant has it.
  """
  @spec cancel_enrollment(Tenant.t(), Actor.t(), term(), map()) :: {:ok, map()} | error()
  def cancel_enrollment(%Tenant{} = tenant, %Actor{} = actor, id, attrs) do
    reason = Params.reason(attrs, "revoked through the control API")

    with {:ok, enrollment} <- Lookup.enrollment(tenant, id),
         do: actor |> Overlay.cancel_enrollment(enrollment, tenant.id, reason) |> released()
  end

  defp released({:error, :node_not_claimed}), do: {:error, :not_found}

  defp released({:error, {:revocation_orgs_changed, _id}}),
    do: {:error, :machine_access_changed}

  defp released(result), do: result
end
