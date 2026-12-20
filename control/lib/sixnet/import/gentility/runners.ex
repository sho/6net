defmodule Sixnet.Import.Gentility.Runners do
  @moduledoc """
  Moves the computer runners' hosts out of the platform's network into one of
  the tenant's own.

  A runner's host is a machine of the platform organization, with a `vmrunner`
  door there. A client of this service opens a door only on a server in its own
  network, so an installation whose runners are the client's keeps them in a
  network of its own: `infra_network_id`.

  Two steps, either side of the claims. `rehome/2` gives the machines to the
  network first, so the claim each node is given is the tenant's. `replace/2`
  then gives each node an address there, declares the same services, with the
  same approval, and ends its address in the platform's network. The ordinary
  writers do that, so it is in the ledgers.

  The hosts need the platform's gateway in their new network, as they had it in
  the old one. Where the network has none yet, `replace/2` places it first: that
  gives the gateway an address there, and the network a prefix if it has none.
  `plan/2` says from the source whether it will, so that the import and the
  check agree, and refuses where there is no gateway to place.

  A host's address changes, so its names and the paths to it do too. Paths the
  writers derive are made again. One a person gave by hand is not: it named a
  service in the platform's network, and `replace/2` counts them.
  """

  import Ecto.Query

  alias Sixnet.Actor
  alias Sixnet.Import.Gentility.Rows
  alias Sixnet.Import.Gentility.Source
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.Platform
  alias Sixnet.Overlay.ReachGrant
  alias Sixnet.Overlay.Services
  alias Sixnet.Repo
  alias Sixnet.Subjects.Subject

  @reason "the runner's host moved to the tenant's own network"

  @typedoc """
  What is to move, read from the source: the live nodes that host a runner in
  the platform's network, and whether the gateway must be placed for them.
  """
  @type plan :: %{hosts: [Ecto.UUID.t()], places_gateway?: boolean()}

  @doc """
  What is to move to `network_id`, and the reasons it cannot. With no
  `network_id` nothing is.
  """
  @spec plan(Rows.t(), Ecto.UUID.t() | nil) :: {plan(), [String.t()]}
  def plan(%Rows{}, nil), do: {%{hosts: [], places_gateway?: false}, []}

  def plan(%Rows{} = rows, network_id) do
    platform = Ecto.UUID.dump!(Network.platform_id())
    network = Ecto.UUID.dump!(network_id)

    found =
      Source.rows(
        rows.source,
        """
        SELECT node.id,
               EXISTS (SELECT FROM public.node_services held WHERE held.node_id = node.id
                         AND held.kind = 'gateway' AND held.status <> 'removed'),
               EXISTS (SELECT FROM public.node_grants place WHERE place.node_id = node.id
                         AND place.organization_id = $2)
        FROM public.nodes node
        JOIN public.machines machine ON machine.id = node.machine_id
        WHERE node.status = 'active' AND machine.organization_id = $1
          AND EXISTS (SELECT FROM public.node_services door WHERE door.node_id = node.id
                        AND door.organization_id = $1 AND door.kind = 'vmrunner'
                        AND door.status <> 'removed')
        ORDER BY node.id
        """,
        [platform, network]
      )

    {places?, unplaceable} =
      if found == [], do: {false, []}, else: gateway(rows.source, platform, network)

    {%{
       hosts: Enum.map(found, fn [id | _rest] -> Ecto.UUID.load!(id) end),
       places_gateway?: places?
     },
     case problems(Enum.find(rows.accounts.networks, &(&1.id == network)), found) do
       [] -> unplaceable
       problems -> problems
     end}
  end

  # Whether the network lacks an approved gateway, and what would stop
  # `Sixnet.Overlay.Platform.place_gateway/3` from placing the platform's.
  defp gateway(source, platform, network) do
    [[placed, theirs, left, other]] =
      Source.rows(
        source,
        """
        SELECT EXISTS (SELECT FROM public.node_services held
                 WHERE held.organization_id = $2 AND held.kind = 'gateway'
                   AND held.status = 'approved'),
               own.node_id IS NOT NULL,
               EXISTS (SELECT FROM public.node_grants place
                 WHERE place.organization_id = $2 AND place.node_id = own.node_id
                   AND place.status <> 'active'),
               EXISTS (SELECT FROM public.node_services held
                 WHERE held.organization_id = $2 AND held.kind = 'gateway'
                   AND held.status <> 'removed' AND held.node_id <> own.node_id)
        FROM (SELECT) AS one
        LEFT JOIN LATERAL (
          SELECT gateway.node_id FROM public.node_services gateway
          JOIN public.nodes node ON node.id = gateway.node_id AND node.status = 'active'
          WHERE gateway.organization_id = $1 AND gateway.kind = 'gateway'
            AND gateway.status = 'approved'
          LIMIT 1
        ) AS own ON true
        """,
        [platform, network]
      )

    stopped =
      for {true, said} <- [
            {not theirs, "the infra network has no gateway, and the platform has none to place"},
            {left, "the platform's gateway was taken out of the infra network"},
            {other, "another node is declared the infra network's gateway"}
          ],
          do: said

    if placed, do: {false, []}, else: {true, stopped}
  end

  defp problems(%{tenant_id: tenant_id} = network, found) when not is_nil(tenant_id) do
    for {true, said} <- [
          {not is_nil(network.closed_at), "the organization infra_network_id names is closed"},
          {Enum.any?(found, &match?([_id, true, _placed], &1)),
           "a runner's host is also a gateway"},
          {Enum.any?(found, &match?([_id, _gateway, true], &1)),
           "a runner's host already has an address in the infra network"}
        ],
        do: said
  end

  # The platform's own network, or none that is being imported.
  defp problems(_network, _found),
    do: ["infra_network_id is not one of the organizations to be imported for this tenant"]

  @doc "Gives the hosts' machines to the network. Before the nodes are claimed."
  @spec rehome([Ecto.UUID.t()], Network.t()) :: :ok
  def rehome(hosts, %Network{} = network) do
    machines = from(n in Node, where: n.id in ^hosts, select: n.machine_id)

    Repo.update_all(from(s in Subject, where: s.id in subquery(machines)),
      set: [organization_id: network.id, tenant_id: network.tenant_id]
    )

    :ok
  end

  @doc """
  Moves the hosts' addresses and services, placing the platform's gateway in
  the network first if it has none. After the nodes are claimed.

  Answers how many paths somebody gave by hand ended with the old services.
  """
  @spec replace([Ecto.UUID.t()], Network.t()) :: {:ok, non_neg_integer()} | {:error, term()}
  def replace(hosts, %Network{} = network) do
    actor = Actor.system(:gentility_import, network_id: network.id)
    platform = Actor.system(:gentility_import, network_id: Network.platform_id())

    with :ok <- place_gateway(actor, network), do: move(hosts, network, actor, platform)
  end

  # Before the hosts: a service's approval opens the gateway's path to it only
  # where there is a gateway.
  defp place_gateway(actor, network) do
    if Grants.gateway_service(network.id) do
      :ok
    else
      with %Node{} = gateway <- Platform.gateway_node(),
           {:ok, _placement} <- Platform.place_gateway(actor, gateway, network) do
        :ok
      else
        nil -> {:error, :no_gateway_to_place}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp move(hosts, network, actor, platform) do
    Enum.reduce_while(hosts, {:ok, 0}, fn id, {:ok, ended} ->
      node = Repo.get!(Node, id)
      old = Repo.get_by!(NodeGrant, node_id: node.id, organization_id: Network.platform_id())
      services = services(node)
      by_hand = by_hand(services)

      with {:ok, _grant} <- Grants.grant(actor, node, network),
           :ok <- carry(actor, node, network, services),
           {:ok, _ended} <- Grants.deactivate(platform, old, @reason) do
        {:cont, {:ok, ended + by_hand}}
      else
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp services(node) do
    Repo.all(
      from(s in NodeService,
        where: s.node_id == ^node.id and s.organization_id == ^Network.platform_id(),
        where: s.status != :removed,
        order_by: s.port
      )
    )
  end

  defp by_hand(services) do
    ids = Enum.map(services, & &1.id)

    Repo.aggregate(
      from(g in ReachGrant,
        where: g.service_id in ^ids and g.status == :active,
        where: g.basis not in [:platform_default, :same_owner]
      ),
      :count
    )
  end

  defp carry(actor, node, network, services) do
    Enum.reduce_while(services, :ok, fn service, :ok ->
      attrs = %{
        organization_id: network.id,
        kind: service.kind,
        port: service.port,
        destination: service.destination,
        desk_machine_id: service.desk_machine_id
      }

      with {:ok, declared} <- Services.declare(actor, node, attrs),
           {:ok, _service} <- approve(actor, declared, service.status) do
        {:cont, :ok}
      else
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp approve(actor, declared, :approved), do: Services.approve(actor, declared, @reason)
  defp approve(_actor, declared, :declared), do: {:ok, declared}
end
