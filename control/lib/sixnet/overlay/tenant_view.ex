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

  ## A device another tenant has too

  Cutting the entries is not enough for a device that another tenant has, or
  has had (`shared?/2`). Three things in its documents follow the other
  tenant, and each would tell this one when the other's claim on the device
  lapsed, was renewed, closed or was let go of. So `own/3` reads such a device
  differently:

    * **`gateway` and `egress`** are those of the node's home, and which tenant
      is home moves with the other's claim. The tenant is shown the ones its
      own networks alone would give the node, as they are now
      (`Sixnet.Overlay.RenderWorker.home_alone/2`), in every revision. They are
      not the stored ones even where the stored ones are its own: showing those
      would say in which revisions it was home.
    * **`revision` and `at`** count and date every tenant's changes. The tenant
      is shown its own count: the documents it would have been shown, in
      order, one for each time its cut of them changed, numbered from 1 and
      dated when that change was stored. A numbered revision is asked for by
      that number. A change to `gateway` or `egress` alone is not counted, its
      own included, since those are not read from the stored document.
    * **Each place's `origin`** is written once a second tenant has the node
      and no longer when it is the enrolling tenant's alone again. The
      enrolling tenant is shown its places without it: the document's own
      `origin` says the same.

  Every stored revision of the device is read to count them, which is why
  this is not how a device one tenant has is read.
  """

  import Ecto.Query

  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.NodeClaims
  alias Sixnet.Overlay.NodeConfigRevision
  alias Sixnet.Overlay.Prefix
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Overlay.WorldRevision
  alias Sixnet.Repo

  @type revision :: %{required(:rendered) => map(), optional(atom()) => term()} | nil

  @doc "Whether the device is, or has been, another tenant's as well as this one's."
  @spec shared?(Ecto.UUID.t(), Ecto.UUID.t()) :: boolean()
  def shared?(node_id, tenant_id), do: NodeClaims.another?(node_id, tenant_id)

  @doc """
  Both documents of a device another tenant has too, as this tenant reads
  them: the newest, or the ones it numbers `revision`. A document it has no
  such revision of is nil. See the moduledoc.
  """
  @spec own(Ecto.UUID.t(), Ecto.UUID.t(), :current | pos_integer()) ::
          %{world: revision(), config: revision()}
  def own(node_id, tenant_id, revision) do
    own = networks(tenant_id)

    %{
      world: node_id |> worlds(own) |> pick(revision),
      config: node_id |> configs(tenant_id, own) |> pick(revision)
    }
  end

  @doc """
  An entry of `Sixnet.Overlay.Health`'s `stale_config_revisions` as the tenant
  reads it, in a list: none where the config that is newer than the node's
  last heartbeat is no different to this tenant, and otherwise the entry with
  the tenant's own number and time for it.
  """
  @spec stale(%{node_id: Ecto.UUID.t(), last_seen_at: DateTime.t()}, Ecto.UUID.t()) :: [map()]
  def stale(%{node_id: node_id, last_seen_at: seen} = entry, tenant_id) do
    if shared?(node_id, tenant_id) do
      case node_id |> configs(tenant_id, networks(tenant_id)) |> List.last() do
        %{revision: revision, at: at} ->
          if DateTime.compare(at, seen) == :gt,
            do: [%{entry | latest: revision, rendered_at: at}],
            else: []

        nil ->
          []
      end
    else
      [entry]
    end
  end

  defp worlds(node_id, own), do: WorldRevision |> stored(node_id) |> numbered(&world(&1, own))

  defp configs(node_id, tenant_id, own) do
    enrolled? = NodeClaims.enrolled_for?(node_id, tenant_id)
    home = RenderWorker.home_alone(node_id, tenant_id)

    NodeConfigRevision
    |> stored(node_id)
    |> numbered(&(&1 |> config(own, enrolled?) |> Map.merge(home) |> places(enrolled?)))
  end

  defp stored(schema, node_id) do
    Repo.all(
      from(row in schema,
        where: row.node_id == ^node_id,
        order_by: row.revision,
        select: map(row, [:revision, :renderer_version, :rendered, :at])
      )
    )
  end

  # The first of each run of revisions that are the same once cut, numbered in
  # order: the tenant's own revisions.
  defp numbered(revisions, cut) do
    revisions
    |> Enum.map(&%{&1 | rendered: &1.rendered |> cut.() |> Map.delete("revision")})
    |> Enum.dedup_by(& &1.rendered)
    |> Enum.with_index(1)
    |> Enum.map(fn {revision, number} ->
      %{revision | revision: number, rendered: Map.put(revision.rendered, "revision", number)}
    end)
  end

  defp pick(revisions, :current), do: List.last(revisions)
  defp pick(revisions, number), do: Enum.at(revisions, number - 1)

  defp places(%{"grants" => grants} = document, true) when is_list(grants),
    do: %{document | "grants" => Enum.map(grants, &Map.delete(&1, "origin"))}

  defp places(document, _enrolled?), do: document

  @doc """
  Both documents of `Sixnet.Overlay.Inspection.world/3`, as the tenant sees
  them, for a device no other tenant has had.
  """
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
