defmodule Sixnet.Overlay.EgressPicture do
  @moduledoc """
  One organization's egress as a picture: its nodes, the platform gateway, every
  egress relay drawn as an exit, and the hosts beyond the lit one.

  The whole of what the Egress page draws, in one read
  (`docs/plans/2026-09-08-egress-picture-design.md`, decision 5). It computes
  nothing the rest of this context does not already answer —
  `Sixnet.Overlay.Inspection.machines/1` for the nodes and their presence,
  `Sixnet.Overlay.Services.list/1` for the listeners,
  `Sixnet.Overlay.EgressSelection.get/1` for the selection and allowlist, and
  `Sixnet.Overlay.Platform.gateway_node/0` for the hub — so the diagram and
  the console's other surfaces cannot disagree about the same network.

  Presence is read once, off the machines list, and reused for the exits and for
  the gateway: a relay's `online` is its NODE's, and asking twice would be a
  second model of the same fact. The one node that may be missing from that
  list is the gateway itself — placed for the platform and not yet for this
  organization — and its presence is then read on its own, because whether the
  hub is up is not a property of any grant.

  The gateway is drawn as the hub and never again as a node, so it is taken out
  of `nodes`: the picture has four bands and the gateway is its own.

  `refusals` is what the relay turned away in the last day
  (`Sixnet.Overlay.EgressRefusals`), so the Outside band can offer to allow
  a host a case actually reached for.

  Authorization is `Sixnet.Overlay.egress_picture/2`'s, like every other read
  in this context. Nothing here is a decision.
  """

  import Ecto.Query, only: [from: 2]

  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.EgressRefusals
  alias Sixnet.Overlay.EgressSelection
  alias Sixnet.Overlay.Inspection
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodePresence
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.Platform
  alias Sixnet.Overlay.Services
  alias Sixnet.Repo

  @typedoc "One node of the organization's own network."
  @type node_row :: %{
          id: Ecto.UUID.t(),
          name: String.t(),
          owner: :machine | :runtime | :user,
          online: boolean()
        }

  @typedoc "One egress relay, drawn as a way out."
  @type exit_row :: %{
          service_id: Ecto.UUID.t(),
          node_name: String.t() | nil,
          machine_id: Ecto.UUID.t() | nil,
          port: pos_integer(),
          state: :declared | :approved,
          online: boolean(),
          selected: boolean()
        }

  @type t :: %{
          nodes: [node_row()],
          gateway: %{name: String.t(), online: boolean()} | nil,
          exits: [exit_row()],
          allowlist: [String.t()],
          refusals: EgressRefusals.t()
        }

  @doc """
  The picture for one organization.

  Nodes and exits are ordered present first, then by name — what is live is what
  a person is looking for. Only `:active` nodes appear, and only `:declared` and
  `:approved` egress services: a removed relay is gone from the picture, not
  greyed out in it.

  A relay on a node that is in the organization by a link is not an exit and is
  not listed as one: such a node takes no service there (docs/policy.md, "Links
  between organisations"), `Sixnet.Overlay.EgressSelection.select_service/3`
  refuses it and the render draws no way out through it. That holds for one
  selected before the rule was enforced too. The selection is the
  organization's decision and stays as it was made, so the picture then has a
  `selected_service_id` that none of its exits answers to — which is what is
  true: the organization has no exit until it selects another or clears this
  one.
  """
  @spec build(Network.ref()) :: t()
  def build(%{id: org_id} = organization) do
    machines = Inspection.machines(organization)
    online = Map.new(machines, &{&1.node_id, online?(&1)})
    gateway = Platform.gateway_node()
    egress = EgressSelection.get(org_id)

    %{
      nodes: nodes(machines, gateway),
      gateway: gateway(gateway, online),
      exits: exits(own_services(org_id), egress.selected_service_id, online),
      allowlist: egress.allowed_hosts,
      refusals: EgressRefusals.recent(org_id)
    }
  end

  defp nodes(machines, gateway) do
    machines
    |> Enum.reject(&(&1.status != :active or gateway?(&1, gateway)))
    |> Enum.map(&%{id: &1.node_id, name: &1.name, owner: owner(&1), online: online?(&1)})
    |> order()
  end

  defp gateway?(_machine, nil), do: false
  defp gateway?(machine, %Node{id: node_id}), do: machine.node_id == node_id

  defp gateway(nil, _online), do: nil

  defp gateway(%Node{} = node, online),
    do: %{name: node.name, online: Map.get_lazy(online, node.id, fn -> present?(node) end)}

  defp present?(%Node{id: node_id}), do: Repo.exists?(NodePresence, node_id: node_id)

  # The organization's services, less those on a node that is there by a link.
  defp own_services(org_id) do
    by_a_link =
      Repo.all(
        from(place in NodeGrant,
          where: place.organization_id == ^org_id and not is_nil(place.link_id),
          select: place.node_id
        )
      )
      |> MapSet.new()

    org_id |> Services.list() |> Enum.reject(&MapSet.member?(by_a_link, &1.node_id))
  end

  defp exits(services, selected_service_id, online) do
    services
    |> Enum.filter(&(&1.kind == :egress and &1.status in [:declared, :approved]))
    |> Enum.map(&exit_row(&1, selected_service_id, online))
    |> order()
  end

  defp exit_row(%NodeService{} = service, selected_service_id, online) do
    %{
      service_id: service.id,
      node_name: service.node.name,
      machine_id: service.node.machine_id,
      port: service.port,
      state: service.status,
      online: Map.get(online, service.node_id, false),
      selected: service.id == selected_service_id
    }
  end

  # `false` sorts before `true`, so negating "online" puts the present first.
  defp order(rows), do: Enum.sort_by(rows, &{not &1.online, name_of(&1)})

  defp name_of(%{name: name}), do: name
  defp name_of(%{node_name: node_name}), do: node_name

  # `Sixnet.Overlay.Inspection` calls a runtime's ownership `:case_runtime`;
  # the page says `runtime`, which is the word the customer copy uses.
  defp owner(%{owner: %{kind: :case_runtime}}), do: :runtime
  defp owner(%{owner: %{kind: kind}}) when kind in [:machine, :user], do: kind

  defp online?(%{presence: %{path: path}}), do: path != :offline
end
