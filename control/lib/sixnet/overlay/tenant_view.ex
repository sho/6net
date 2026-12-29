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
  has had (`shared?/2`). Five things in its documents follow the other
  tenant, and each would tell this one when the other's claim on the device
  lapsed, was renewed, closed or was let go of. So `own/3` reads such a device
  differently:

    * **`gateway` and `egress`** are those of the node's home, and which tenant
      is home moves with the other's claim. The tenant is shown the ones its
      own networks alone would give the node, as they are now
      (`Sixnet.Overlay.RenderWorker.home_alone/2`), in every revision. They are
      not the stored ones even where the stored ones are its own: showing those
      would say in which revisions it was home. Both are nil where those
      networks give the node no config now, which is so once the tenant's own
      claim has lapsed or its networks have closed. A node the tenant has
      alone keeps the stored ones then. So a tenant can tell a node that is,
      or has been, another's as well from one that is its alone by letting
      its own claim lapse. That is one more way to read what `shared?/2`
      says, which is not hidden (see the README), and it says nothing of
      whether the other tenant's claim is live.
    * **`revision` and `at`** count and date every tenant's changes. The tenant
      is shown its own count: the documents it would have been shown, in
      order, one for each time its cut of them changed, dated when that
      change was stored. A numbered revision is asked for by that number. A
      change to `gateway` or `egress` alone is not counted, its own included,
      since those are not read from the stored document. The count goes on
      from the numbers the tenant read while the device was its alone: see
      "What was stored before another claimed the device".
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

  The tenant's numbers are kept as they are made
  (`Sixnet.Overlay.TenantRevisions`), which a device one tenant has does not
  need: it is read by its stored numbers.

  ## What was stored before another claimed the device

  A tenant that has a device alone reads it by its stored numbers, every
  stored revision one of its own. When a second tenant claims the device the
  first must go on reading the same numbers: a newest `revision` that went
  down, a time that went back or a number that had answered and now does not
  would each be the other tenant's doing, and would break a reader that kept
  the last number it saw.

  So for the tenant that enrolled the device, what was stored when another
  first claimed it counts by its stored number, whatever it changed
  (`cutter/2`, `alone?`). What is stored after counts where the tenant's cut
  changed, as above, under the next number after the last. Two neighbouring
  numbers from the first part may read the same: a change of the World's
  shape alone, or of `gateway` or `egress` alone, was given a number then and
  still has it.

  A tenant that did not enroll the device has no such part. Another had the
  device first, so every stored revision is counted by the cut. It counts
  from 1 and reads nothing of what was stored before it came, whatever is
  left of that.

  The line is the claim, and not the first document that names the other
  tenant. A second tenant that claims the device and is never written into
  its documents still ends the first's stored numbering: from the claim on, a
  change of shape alone takes no number. Were the line at the first document
  that names the second, the first tenant could tell when the second's place
  was first written, by whether such a change took a number. The claim it can
  tell anyway: `shared?/2` is so from that instant.

  Where the line falls is a stored fact and not a comparison of times. A
  claim on a device that is already on the network records the numbers of the
  device's newest stored World and config, read under the render lock in the
  claim's own transaction (`Sixnet.Overlay.Nodes.claim/3`). Every revision is
  stored under that lock, so each is either among those the claim counted or
  is stored after the claim is there. A revision the first tenant has read by
  its stored number is therefore never judged again as one from after the
  claim, and none stored after it is taken for one from before. A claim is
  never deleted, and each revision is judged by its own number alone, so
  every way of numbering gives the same numbers whenever it is done, and none
  reads a device's history to number one revision.

  Where more tenants than one have claimed the device since, the line is
  what every one of their claims counted: the least of the numbers they
  recorded, of Worlds and of configs each. The numbers only grow, so the
  least is the first claim's, and no date is asked which claim that was. Nor
  which claim enrolled the device: it is the one that recorded nothing, made
  with the device when nothing was stored
  (`Sixnet.Overlay.NodeClaims.order/1`).

  A claim made before those numbers were recorded has none. For such a claim
  a revision is from before it if it is dated before the claim was made: the
  revision's `at` against the claim's `claimed_at`. Those are two clocks, and
  a revision stored within their difference of the claim can fall on the
  wrong side. It is the best that is known of such a claim. It is asked of
  every revision stored for a device with such a claim, as the revision is
  stored (`Sixnet.Overlay.TenantRevisions`), and again when the device's
  numbers are counted from its stored history.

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

  One row for each document, which says which stored revision the tenant's
  number is and when it was stored, and then that stored revision. However
  many revisions the device has, and whoever wrote them: a number and its
  time are written once, when the tenant's cut changes
  (`Sixnet.Overlay.TenantRevisions`), and are the same on every read after.

  A device whose rows do not reach its newest stored revision is counted from
  its whole stored history instead, by the same rule, and is given the same
  answer. That is a device a second tenant has claimed and nothing has been
  stored for since, or one last stored by a release from before the rows.
  Reading it writes nothing: the next write to the device does.
  """

  import Ecto.Query

  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.NodeClaims
  alias Sixnet.Overlay.Prefix
  alias Sixnet.Overlay.Render
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Overlay.TenantRevision
  alias Sixnet.Overlay.TenantRevisions
  alias Sixnet.Repo

  @type revision :: %{required(:rendered) => map(), optional(atom()) => term()} | nil

  @doc "Whether the device is, or has been, another tenant's as well as this one's."
  @spec shared?(Ecto.UUID.t(), Ecto.UUID.t()) :: boolean()
  def shared?(node_id, tenant_id), do: NodeClaims.another?(node_id, tenant_id)

  @doc """
  Both documents of a device another tenant has too, as this tenant reads
  them: the newest, or the ones it numbers `revision`. A document it has no
  such revision of is nil. See the moduledoc.

  It is several reads. Call it in a `Sixnet.Snapshot`, as
  `Sixnet.Api.Inspection.world/4` does: a revision is cut by the networks the
  tenant has, and the two are to be of one moment.
  """
  @spec own(Ecto.UUID.t(), Ecto.UUID.t(), :current | pos_integer()) ::
          %{world: revision(), config: revision()}
  def own(node_id, tenant_id, revision) do
    view = cutter(tenant_id, [node_id] |> NodeClaims.order() |> Map.get(node_id, []))
    known = TenantRevisions.read(node_id, tenant_id, revision)
    read = &read(&1, Map.fetch!(known, &1), node_id, revision, view)

    %{world: read.(:world), config: :config |> read.() |> at_home(node_id, tenant_id)}
  end

  # The stored revision the tenant's row names, cut, with the row's number
  # and time.
  defp read(_document, {:ok, nil}, _node_id, _revision, _view), do: nil

  defp read(document, {:ok, %TenantRevision{} = row}, node_id, _revision, view) do
    case TenantRevisions.stored(document, node_id, [row.stored_revision]) do
      %{} = none when map_size(none) == 0 ->
        nil

      stored ->
        stored
        |> Map.fetch!(row.stored_revision)
        |> as_read(document, view.cut, row.number, row.at)
    end
  end

  # No rows to go by: counted from all the device's stored revisions.
  defp read(document, :behind, node_id, revision, view) do
    document
    |> TenantRevisions.history([node_id])
    |> Map.get(node_id, [])
    |> numbered(document, view)
    |> pick(revision)
  end

  defp numbered(history, document, view) do
    history
    |> TenantRevisions.counted(document, view)
    |> Enum.map(fn {stored, number} -> as_read(stored, document, view.cut, number, stored.at) end)
  end

  defp pick(revisions, :current), do: List.last(revisions)
  defp pick(revisions, number), do: Enum.find(revisions, &(&1.revision == number))

  defp as_read(stored, document, cut, number, at) do
    rendered = document |> cut.(stored.rendered) |> Map.put("revision", number)
    %{revision: number, renderer_version: version(document, stored), rendered: rendered, at: at}
  end

  # Every World is read in the second version's shape, whichever it was
  # stored in. See "The shape of the World" in the moduledoc.
  defp version(:world, _stored), do: Render.world_v2_version()
  defp version(:config, stored), do: stored.renderer_version

  @doc """
  `Sixnet.Overlay.Health`'s `stale_config_revisions` as the tenant reads them.
  An entry for a device another tenant has too is left out where the config
  that is newer than the node's last heartbeat is no different to this tenant,
  and otherwise has the tenant's own number and time for it.

  The devices are read together: however many of them are shared, it is one
  read of which are and one of the tenant's newest config of each. Those whose
  rows are not complete (`Sixnet.Overlay.TenantRevisions`) are counted from
  their stored configs, in one read more of those and two of the tenant.
  """
  @spec stale([entry], Ecto.UUID.t()) :: [entry]
        when entry: %{node_id: Ecto.UUID.t(), last_seen_at: DateTime.t()}
  def stale([], _tenant_id), do: []

  def stale(entries, tenant_id) do
    shared = entries |> Enum.map(& &1.node_id) |> NodeClaims.others(tenant_id)

    if MapSet.size(shared) == 0 do
      entries
    else
      known = TenantRevisions.newest(MapSet.to_list(shared), tenant_id, :config)
      newest = Map.merge(known, counted_configs(shared, known, tenant_id))

      Enum.flat_map(entries, fn %{node_id: node_id} = entry ->
        if node_id in shared, do: behind(newest[node_id], entry), else: [entry]
      end)
    end
  end

  # The tenant's newest config of each shared device that has no complete
  # rows, counted from all its stored configs.
  defp counted_configs(shared, known, tenant_id) do
    case Enum.reject(shared, &Map.has_key?(known, &1)) do
      [] ->
        %{}

      behind ->
        own = networks(tenant_id)
        claims = NodeClaims.order(behind)
        history = TenantRevisions.history(:config, behind)

        Map.new(behind, fn node_id ->
          view = view(own, Map.get(claims, node_id, []), tenant_id)

          {node_id,
           {:ok, history |> Map.get(node_id, []) |> numbered(:config, view) |> pick(:current)}}
        end)
    end
  end

  defp behind({:ok, %TenantRevision{number: number, at: at}}, entry),
    do: behind(number, at, entry)

  defp behind({:ok, %{revision: number, at: at}}, entry), do: behind(number, at, entry)
  defp behind({:ok, nil}, _entry), do: []

  defp behind(number, at, %{last_seen_at: seen} = entry) do
    if DateTime.compare(at, seen) == :gt,
      do: [%{entry | latest: number, rendered_at: at}],
      else: []
  end

  @doc """
  How a tenant's revisions of a device's documents are counted, as two
  questions of a stored document.

  `cut` is the tenant's cut of it: what is in its own networks, without the
  document's own number and, of a config, without `gateway` and `egress`.
  Those two are the same in every revision the tenant reads (`at_home/3`), so
  they number nothing.

  `alone?` is whether a stored revision of a document is from before another
  claimed the device: the tenant enrolled it, and the revision is one that
  every claim on it that is not the tenant's counted. Such a revision is
  numbered as it was read then. See "What was stored before another claimed
  the device".

  `claims` are `Sixnet.Overlay.NodeClaims.order/1`'s for the node. Their
  order says which is the enrolling claim, the first, and nothing else.
  """
  @spec cutter(Ecto.UUID.t(), [{Ecto.UUID.t() | nil, NodeClaims.made()}]) ::
          TenantRevisions.view()
  def cutter(tenant_id, claims), do: view(networks(tenant_id), claims, tenant_id)

  defp view(own, claims, tenant_id) do
    enrolled? = match?([{^tenant_id, _made} | _later], claims)
    %{cut: &counted(&1, &2, own, enrolled?), alone?: alone(claims, tenant_id)}
  end

  # The enrolling claim is the tenant's: alone in what every claim that is
  # not its own counted. That is the smallest of the numbers they recorded,
  # World and config each its own, whichever claim is dated first: the numbers
  # only grow, so the smallest is the first claim's, and no date says so.
  defp alone([{tenant_id, _made} | later], tenant_id) do
    others = for {other, made} <- later, other != tenant_id, do: made
    fn document, revision -> Enum.all?(others, &before?(document, revision, &1)) end
  end

  # Another had the device first, or nobody has.
  defp alone(_claims, _tenant_id), do: fn _document, _revision -> false end

  # Whether the claim counted the revision among what was stored. By its date
  # for a claim that kept no count: see the moduledoc.
  defp before?(document, revision, made) do
    case Map.fetch!(made, document) do
      nil -> DateTime.compare(revision.at, made.at) == :lt
      stored -> revision.revision <= stored
    end
  end

  defp counted(:world, document, own, _enrolled?),
    do: document |> world(own) |> Render.ranged() |> Map.delete("revision")

  defp counted(:config, document, own, enrolled?) do
    document
    |> config(own, enrolled?)
    |> Map.drop(["gateway", "egress", "revision"])
    |> places(enrolled?)
  end

  @doc """
  Whether a stored revision is one of the tenant's own: `cut` is its cut of
  it, and `last` its cut of the last that was, or nil where none has been.

  A World counts from the first the tenant has an address in, and after that
  wherever its cut differs from the last. A config counts where the tenant
  has a place in it and its cut differs from the last that counted. See "A
  revision the tenant has no place in".
  """
  @spec counts?(TenantRevisions.document(), map() | nil, map()) :: boolean()
  def counts?(:world, nil, cut), do: placed?(cut, "addresses")
  def counts?(:world, last, cut), do: cut != last
  def counts?(:config, last, cut), do: placed?(cut, "grants") and cut != last

  defp at_home(nil, _node_id, _tenant_id), do: nil

  defp at_home(%{rendered: rendered} = revision, node_id, tenant_id),
    do: %{revision | rendered: Map.merge(rendered, RenderWorker.home_alone(node_id, tenant_id))}

  defp placed?(rendered, key), do: match?(%{^key => [_ | _]}, rendered)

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
