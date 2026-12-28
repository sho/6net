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
    * **The shape of the World** is the first version's or the second's, and
      it is the second's while any network the node is in has a policy: the
      other tenant's among them. The tenant is shown every World in the
      second's shape (`Sixnet.Overlay.Render.ranged/1`), which says the same.
    * **A document the tenant has no place in** is written for the other
      tenant alone, and whether one is written says whether the other's claim
      is live. So a revision counts for a tenant only if the tenant has a
      place in it. See "A revision the tenant has no place in".
    * **Each place's `origin`** is written once a second tenant has the node
      and no longer when it is the enrolling tenant's alone again. The
      enrolling tenant is shown each of its places with the document's own
      `origin`, in every revision. That is the address a stored place of its
      names, the tenant's own, so no key a stored document had is taken away
      and none comes or goes with the other tenant.

  The stored revisions of the device are read to count them, which is why
  this is not how a device one tenant has is read.

  ## A revision the tenant has no place in

  A config in which the tenant has no `grants` is not counted. One is written
  when the tenant's claim lapses or its networks close while the other
  tenant's claim is live, to tell the device where it lapsed, and none is
  written when the other's is not: the device is then given no config at all
  (`Sixnet.Overlay.RenderWorker`, "A closed organization"). A tenant can lapse
  and renew its own claim when it likes, so counting that config would let it
  ask whether the other tenant's claim is live. It reads the last config it
  had a place in, as it does of a device it has alone, and learns of its own
  lapse where it does for any device: `claim_lapsed` on the node, and the
  path check. Nor are the configs from before the tenant had the device
  counted, which are the other tenant's history and dated by it.

  A World is counted from the first in which the tenant has an address. After
  that one with none of its addresses is counted, because one is written
  whoever else has the device: the World of a device the tenant has alone is
  written empty when its claim lapses.

  ## How much is read

  The newest `history/0` stored revisions of each document, and no more: a
  device's history has no end, and a read of it must have one. A device with
  more stored revisions than that is numbered within them, so its numbers
  start again from the oldest of those and move as older ones leave. That is
  what pruning would do too (`Sixnet.Overlay.Render.Store.prune_revisions/2`).
  """

  import Ecto.Query

  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.NodeClaims
  alias Sixnet.Overlay.NodeConfigRevision
  alias Sixnet.Overlay.Prefix
  alias Sixnet.Overlay.Render
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Overlay.WorldRevision
  alias Sixnet.Repo

  @type revision :: %{required(:rendered) => map(), optional(atom()) => term()} | nil

  @history 200

  @doc "How many of a shared device's stored revisions of each document are read: the newest."
  @spec history() :: pos_integer()
  def history, do: @history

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
    enrolled? = NodeClaims.enrolled_for?(node_id, tenant_id)
    stored = &(&1 |> stored([node_id]) |> Map.get(node_id, []))

    %{
      world: WorldRevision |> stored.() |> worlds(own) |> pick(revision),
      config:
        NodeConfigRevision
        |> stored.()
        |> configs(own, enrolled?)
        |> pick(revision)
        |> at_home(node_id, tenant_id)
    }
  end

  @doc """
  `Sixnet.Overlay.Health`'s `stale_config_revisions` as the tenant reads them.
  An entry for a device another tenant has too is left out where the config
  that is newer than the node's last heartbeat is no different to this tenant,
  and otherwise has the tenant's own number and time for it.

  The devices are read together: however many of them are shared, it is one
  read of which are, one of which the tenant enrolled and one of their
  configs.
  """
  @spec stale([entry], Ecto.UUID.t()) :: [entry]
        when entry: %{node_id: Ecto.UUID.t(), last_seen_at: DateTime.t()}
  def stale([], _tenant_id), do: []

  def stale(entries, tenant_id) do
    shared = entries |> Enum.map(& &1.node_id) |> NodeClaims.others(tenant_id)

    if MapSet.size(shared) == 0 do
      entries
    else
      own = networks(tenant_id)
      enrolled = NodeClaims.enrolled_among(MapSet.to_list(shared), tenant_id)
      stored = stored(NodeConfigRevision, MapSet.to_list(shared))

      Enum.flat_map(entries, fn %{node_id: node_id} = entry ->
        if node_id in shared do
          stored
          |> Map.get(node_id, [])
          |> configs(own, node_id in enrolled)
          |> List.last()
          |> behind(entry)
        else
          [entry]
        end
      end)
    end
  end

  defp behind(%{revision: revision, at: at}, %{last_seen_at: seen} = entry) do
    if DateTime.compare(at, seen) == :gt,
      do: [%{entry | latest: revision, rendered_at: at}],
      else: []
  end

  defp behind(nil, _entry), do: []

  # From the first the tenant has an address in. See "A revision the tenant
  # has no place in".
  defp worlds(revisions, own) do
    revisions
    |> Enum.map(&%{&1 | renderer_version: Render.world_v2_version()})
    |> each(&(&1 |> world(own) |> Render.ranged()))
    |> Enum.drop_while(&(not placed?(&1, "addresses")))
    |> numbered()
  end

  # Those the tenant has a place in, without `gateway` and `egress`: they are
  # the same in every revision the tenant reads (`at_home/3`), so they number
  # nothing.
  defp configs(revisions, own, enrolled?) do
    revisions
    |> each(
      &(&1
        |> config(own, enrolled?)
        |> Map.drop(["gateway", "egress"])
        |> places(enrolled?))
    )
    |> Enum.filter(&placed?(&1, "grants"))
    |> numbered()
  end

  defp at_home(nil, _node_id, _tenant_id), do: nil

  defp at_home(%{rendered: rendered} = revision, node_id, tenant_id),
    do: %{revision | rendered: Map.merge(rendered, RenderWorker.home_alone(node_id, tenant_id))}

  # The newest `@history` revisions of each node, oldest first, by node.
  defp stored(schema, node_ids) do
    newest =
      from(row in schema,
        where: row.node_id in ^node_ids,
        select: %{
          node_id: row.node_id,
          revision: row.revision,
          renderer_version: row.renderer_version,
          rendered: row.rendered,
          at: row.at,
          age: over(row_number(), partition_by: row.node_id, order_by: [desc: row.revision])
        }
      )

    from(row in subquery(newest),
      where: row.age <= @history,
      order_by: [row.node_id, row.revision],
      select: map(row, [:node_id, :revision, :renderer_version, :rendered, :at])
    )
    |> Repo.all()
    |> Enum.group_by(& &1.node_id, &Map.delete(&1, :node_id))
  end

  defp each(revisions, cut),
    do: Enum.map(revisions, &%{&1 | rendered: &1.rendered |> cut.() |> Map.delete("revision")})

  defp placed?(%{rendered: rendered}, key), do: match?(%{^key => [_ | _]}, rendered)

  # The first of each run of revisions that are the same once cut, numbered in
  # order: the tenant's own revisions.
  defp numbered(revisions) do
    revisions
    |> Enum.dedup_by(& &1.rendered)
    |> Enum.with_index(1)
    |> Enum.map(fn {revision, number} ->
      %{revision | revision: number, rendered: Map.put(revision.rendered, "revision", number)}
    end)
  end

  defp pick(revisions, :current), do: List.last(revisions)
  defp pick(revisions, number), do: Enum.at(revisions, number - 1)

  # The enrolling tenant's places each name the sign-in address the document
  # names, which is that tenant's own and what a stored place of its names:
  # in every revision, whether or not one was written into it.
  defp places(%{"grants" => grants, "origin" => origin} = document, true) when is_list(grants),
    do: %{document | "grants" => Enum.map(grants, &Map.put(&1, "origin", origin))}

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
