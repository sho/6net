defmodule Sixnet.Overlay.TenantView do
  @moduledoc """
  A node's stored documents, cut down to what one tenant may read of them.

  The head and the node are given one World and one config, and both name every
  network the node is in. When two tenants have the node, each network, peer
  and filter of the other's is in there too. So a tenant is shown only what is
  in its own networks.

  The cut is made when the document is read and not when it is written: the
  head needs all of it, and a revision stored before a second tenant arrived
  is cut by the same rule as the newest. Nothing is kept for want of knowing
  whose it is. An entry is the tenant's because its network, or the network its
  address is in, is the tenant's.
  """

  import Ecto.Query

  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.NodeClaims
  alias Sixnet.Overlay.Prefix
  alias Sixnet.Repo

  @type revision :: %{required(:rendered) => map(), optional(atom()) => term()} | nil

  @doc "Both documents of `Sixnet.Overlay.Inspection.world/3`, as the tenant sees them."
  @spec documents(%{world: revision(), config: revision()}, Ecto.UUID.t(), Ecto.UUID.t()) ::
          %{world: revision(), config: revision()}
  def documents(%{world: world, config: config}, node_id, tenant_id) do
    own = networks(tenant_id)

    %{
      world: cut(world, &world(&1, own)),
      config: cut(config, &config(&1, own, NodeClaims.enrolled_for?(node_id, tenant_id)))
    }
  end

  defp cut(nil, _fun), do: nil
  defp cut(%{rendered: rendered} = revision, fun), do: %{revision | rendered: fun.(rendered)}

  defp networks(tenant_id) do
    networks =
      Repo.all(
        from(network in Network,
          where: network.tenant_id == ^tenant_id,
          select: %{id: network.id, slug: network.slug, prefix: network.overlay_prefix}
        )
      )

    %{
      ids: MapSet.new(networks, & &1.id),
      slugs: MapSet.new(networks, & &1.slug),
      prefixes:
        for(%{prefix: prefix} when not is_nil(prefix) <- networks, into: MapSet.new(), do: prefix),
      platform:
        Repo.one(
          from(n in Network, where: n.id == ^Network.platform_id(), select: n.overlay_prefix)
        )
    }
  end

  defp world(document, own) do
    document
    |> keep("addresses", &address?(&1, own))
    |> keep("names", &network?(&1, own))
    |> keep("dns", &record?(&1["addr"], own))
    |> keep("filters", &(address?(&1["src"], own) and address?(&1["dst"], own)))
  end

  defp config(document, own, enrolled?) do
    document
    |> keep("grants", &network?(&1, own))
    |> keep("services", &network?(&1, own))
    |> keep("leasable", &network?(&1, own))
    |> lapsed(own)
    |> only("egress", &network?(&1, own))
    |> only("gateway", &address?(&1["address"], own))
    |> origin(enrolled?)
  end

  defp keep(document, key, mine?) do
    case document do
      %{^key => entries} when is_list(entries) -> %{document | key => Enum.filter(entries, mine?)}
      _absent -> document
    end
  end

  defp only(document, key, mine?) do
    case document do
      %{^key => %{} = entry} -> if mine?.(entry), do: document, else: %{document | key => nil}
      _absent -> document
    end
  end

  # Where a lapse took the node out of is each tenant's own to know: which
  # networks, and when. One with none of its own in the list is shown no list,
  # as a node that has lapsed nowhere has none.
  defp lapsed(%{"lapsed" => entries} = document, own) when is_list(entries) do
    case Enum.filter(entries, &network?(&1, own)) do
      [] -> Map.delete(document, "lapsed")
      mine -> %{document | "lapsed" => mine}
    end
  end

  defp lapsed(document, _own), do: document

  # The document's one origin is the enrolling tenant's sign-in address.
  defp origin(document, true), do: document
  defp origin(document, false), do: Map.delete(document, "origin")

  # By id where the document has one: a slug is only the name it had then.
  defp network?(%{"org_id" => id}, own), do: id in own.ids
  defp network?(%{"org" => slug}, own), do: slug in own.slugs
  defp network?(_unplaced, _own), do: false

  defp address?(address, own) when is_binary(address) do
    case address |> bare() |> Prefix.locate() do
      {:ok, prefix, _host} -> prefix in own.prefixes
      {:error, _not_ours} -> false
    end
  end

  defp address?(_none, _own), do: false

  # The platform's public names are everyone's, whether they answer with an
  # address of its own network or one that is in no network.
  defp record?(address, own) when is_binary(address) do
    case address |> bare() |> Prefix.locate() do
      {:ok, prefix, _host} -> prefix in own.prefixes or prefix == own.platform
      {:error, _in_no_network} -> true
    end
  end

  defp record?(_none, _own), do: false

  defp bare(address), do: address |> String.split("/") |> hd()
end
