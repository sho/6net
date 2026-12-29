defmodule Sixnet.Import.Gentility.Verify do
  @moduledoc """
  Whether what was imported is what the source has, and says the same to every
  node.

  Two questions, and neither trusts the import's own account of itself.

  **The rows.** Every table is read again from both sides, the source's through
  the same rules the import wrote by, and compared row by row. Encrypted
  columns are opened with each side's key and compared open.

  **The documents.** For every active node this renders the World and the
  config it would be given now (`Sixnet.Overlay.RenderWorker.preview/1`) and
  compares them with the newest that Gentility stored, part by part: addresses,
  names, DNS, filters, services, gateway and exit.

  Run it after the import and before the service starts: once nodes are
  talking to it the two sides are meant to differ. Nothing is written, and the
  transaction it reads in refuses writes.

  ## What is told but is not a difference

    * `revision`, which each side counts for itself.
    * `update`, the connector build to run. It is this image's and not data, so
      a difference is in `notes`.
    * `gateway_address` on a place in a config, where the source's document
      carries it on none of its places. The source's renderer did not write
      it; it is in `notes`, and the places are compared without it.
    * The `gateway` and `egress` of the platform's own nodes. A node in several
      networks is told one gateway and one exit, its home network's. Gentility
      takes the lowest prefix and this service the platform's own network first.
      Where both are the gateway's own address it is the same gateway.
    * A node with no document on either side, for the reason both give, and
      every node after an import without the platform's gateway: there is none
      to render until the new gateway is placed.
    * The runners' hosts, when `infra_network_id` moved them, and their
      addresses in other nodes' documents. Each must still have a document.
    * The gateway's place in that network, where the import put it there: the
      network's prefix and its slot if it had none, and the place in the
      gateway's own documents. The nodes already in that network were waiting
      for a gateway and have a document now; they are in `served`.
  """

  alias Sixnet.Import.Gentility
  alias Sixnet.Import.Gentility.Error
  alias Sixnet.Import.Gentility.Rows
  alias Sixnet.Import.Gentility.Runners
  alias Sixnet.Import.Gentility.Source
  alias Sixnet.Import.Gentility.Tables
  alias Sixnet.Import.Gentility.Target
  alias Sixnet.Overlay.Prefix
  alias Sixnet.Overlay.RenderWorker

  @defaults [include_platform_gateway: true, infra_network_id: nil]
  @mark "gentility_import"

  @type difference :: %{path: String.t(), source: term(), target: term()}

  @type report :: %{
          ok?: boolean(),
          tables: [
            %{
              table: String.t(),
              source: non_neg_integer(),
              target: non_neg_integer(),
              missing: non_neg_integer(),
              extra: non_neg_integer(),
              changed: non_neg_integer(),
              moved: non_neg_integer()
            }
          ],
          claims: [String.t()],
          nodes: %{
            same: non_neg_integer(),
            different: %{Ecto.UUID.t() => [difference()]},
            without_documents: %{Ecto.UUID.t() => String.t()},
            moved: [Ecto.UUID.t()],
            served: [Ecto.UUID.t()]
          },
          notes: [String.t()]
        }

  @doc """
  Compares a tenant with the source it was imported from. The options must be
  the ones it was imported with.
  """
  @spec run(String.t(), keyword()) :: {:ok, report()} | {:error, [String.t()]}
  def run(tenant_id, opts \\ []) do
    with {:ok, options} <- Gentility.options(tenant_id, opts, @defaults) do
      Error.redacting("the check stopped", fn ->
        Source.snapshot(fn source -> Target.read(fn -> check(source, options) end) end)
      end)
    end
  end

  defp check(source, options) do
    with {:ok, _tenant} <- Target.tenant(options.tenant),
         {:ok, rows} <- Rows.open(source, options),
         :ok <- root() do
      {plan, _problems} = Runners.plan(rows, options.infra_network_id)
      infra = if plan.places_gateway?, do: Ecto.UUID.dump!(options.infra_network_id)
      {rows, slots} = addressed(rows, infra)
      moved = plan.hosts |> moved() |> Map.put("overlay_prefixes", slots)
      {tables, rows} = tables(rows, moved)
      claims = claims(rows, options)
      {nodes, notes} = nodes(source, plan.hosts, infra, options.include_platform_gateway)

      exact? = Enum.all?(tables, &(&1.missing == 0 and &1.extra == 0 and &1.changed == 0))

      {:ok,
       %{
         ok?: exact? and claims == [] and nodes.different == %{},
         tables: tables,
         claims: claims,
         nodes: nodes,
         notes: Enum.sort(MapSet.to_list(rows.problems)) ++ notes
       }}
    end
  end

  # A render mints the root where there is none, which this may not.
  defp root do
    case Target.query!(
           "SELECT EXISTS (SELECT FROM public.overlay_ca_keys WHERE retired_at IS NULL)"
         ).rows do
      [[true]] -> :ok
      [[false]] -> {:error, ["there is no certificate authority here: nothing was imported"]}
    end
  end

  # ── Rows ──────────────────────────────────────────────────────────────────

  defp tables(rows, moved) do
    accounts =
      for {name, records} <- [
            {"networks", rows.accounts.networks},
            {"subjects", rows.accounts.subjects},
            {"memberships", rows.accounts.memberships}
          ] do
        records = Enum.map(records, &Map.new(&1, fn {k, v} -> {Atom.to_string(k), v} end))
        columns = record_columns(name)
        theirs = Map.new(records, &{[&1["id"]], digest(&1, columns)})
        ours = name |> read(columns, ["id"], "") |> digests(columns, ["id"], [])
        ours = if name == "networks", do: without_seed(ours, theirs), else: ours
        compare(name, theirs, ours, Map.get(moved, name, MapSet.new()))
      end

    {copied, rows} =
      Enum.map_reduce(Tables.all(), rows, fn table, rows ->
        columns = Enum.map(rows.columns[table.name], &elem(&1, 0))

        {theirs, rows} =
          Rows.reduce(rows, table, %{}, fn batch, seen ->
            Enum.into(batch, seen, &{key(&1, table.key), digest(&1, columns)})
          end)

        ours =
          table.name
          |> read(columns, table.key, own_events(table))
          |> digests(columns, table.key, table.secrets)

        {compare(table.name, theirs, ours, Map.get(moved, table.name, MapSet.new())), rows}
      end)

    {accounts ++ copied, rows}
  end

  # Every column the import writes, which is every one there is.
  defp record_columns(name) do
    %{rows: rows} =
      Target.query!(
        """
        SELECT column_name::text FROM information_schema.columns
        WHERE table_schema = 'public' AND table_name = $1
        """,
        [name]
      )

    Enum.map(rows, &hd/1)
  end

  # Left as the migration made it when the platform's was not brought.
  defp without_seed(ours, theirs) do
    platform = [Ecto.UUID.dump!(Sixnet.Overlay.Network.platform_id())]
    if Map.has_key?(theirs, platform), do: ours, else: Map.delete(ours, platform)
  end

  # The import's own events have nothing to be compared with: the claims it
  # wrote are checked by `claims/2`, and a moved host's by `moved/1`.
  defp own_events(%{ledger: true}),
    do: "WHERE actor_principal->'detail'->>'source' IS DISTINCT FROM '#{@mark}'"

  defp own_events(_table), do: ""

  defp read(table, columns, _key, where) do
    names = Enum.map_join(columns, ", ", &~s("#{&1}"))
    {~s[SELECT #{names} FROM public."#{table}" #{where}], columns}
  end

  defp digests({sql, names}, columns, key, secrets) do
    sql
    |> stream()
    |> Enum.reduce(%{}, fn values, seen ->
      row = names |> Enum.zip(values) |> Map.new()
      row = Enum.reduce(secrets, row, &Map.update!(&2, &1, fn sealed -> open(sealed) end))
      Map.put(seen, key(row, key), digest(row, columns))
    end)
  end

  defp stream(sql) do
    Sixnet.Repo
    |> Ecto.Adapters.SQL.stream(sql, [], max_rows: 500, timeout: :infinity, log: false)
    |> Stream.flat_map(& &1.rows)
  end

  defp open(sealed) do
    case Sixnet.Vault.decrypt(sealed) do
      {:ok, plaintext} when is_binary(plaintext) -> {:secret, plaintext}
      _not_opened -> :sealed
    end
  end

  defp key(row, columns), do: Enum.map(columns, &row[&1])

  defp digest(row, columns) do
    values = Enum.map(columns, &Map.fetch!(row, &1))
    :crypto.hash(:sha256, :erlang.term_to_binary(values, [:deterministic]))
  end

  defp compare(table, theirs, ours, moved) do
    {kept, set_aside} = Map.split_with(ours, fn {key, _digest} -> key not in moved end)
    theirs_kept = Map.reject(theirs, fn {key, _digest} -> key in moved end)

    %{
      table: table,
      source: map_size(theirs),
      target: map_size(ours),
      missing: Enum.count(theirs_kept, fn {key, _digest} -> not is_map_key(kept, key) end),
      extra: Enum.count(kept, fn {key, _digest} -> not is_map_key(theirs_kept, key) end),
      changed:
        Enum.count(theirs_kept, fn {key, digest} -> Map.get(kept, key, digest) != digest end),
      moved: map_size(set_aside)
    }
  end

  # A network with no prefix is given one with its first place, which is the
  # gateway's. The source's row is then expected with the prefix it has here,
  # and only if that has its slot; the rest of the row is compared as ever.
  defp addressed(rows, nil), do: {rows, MapSet.new()}

  defp addressed(rows, infra) do
    with %{overlay_prefix: nil} <- Enum.find(rows.accounts.networks, &(&1.id == infra)),
         %{rows: [[%Postgrex.INET{} = prefix, updated_at, index]]} <-
           Target.query!(
             """
             SELECT networks.overlay_prefix, networks.updated_at, overlay_prefixes.index
             FROM public.networks
             JOIN public.overlay_prefixes ON overlay_prefixes.organization_id = networks.id
             WHERE networks.id = $1
             """,
             [infra]
           ),
         {:ok, ^index} <- Prefix.index_of(prefix) do
      given = %{overlay_prefix: prefix, updated_at: updated_at}

      networks =
        Enum.map(rows.accounts.networks, &if(&1.id == infra, do: Map.merge(&1, given), else: &1))

      {put_in(rows.accounts.networks, networks), MapSet.new([[index]])}
    else
      _not_given -> {rows, MapSet.new()}
    end
  end

  # What the move of the runners' hosts wrote or ended: every record one of its
  # events is about, the slots of the places it made, and the hosts' machines.
  defp moved([]), do: %{}

  defp moved(hosts) do
    hosts = Enum.map(hosts, &Ecto.UUID.dump!/1)

    touched =
      for {events, column, table} <- [
            {"node_grant_events", "node_grant_id", "node_grants"},
            {"node_service_events", "node_service_id", "node_services"},
            {"reach_grant_events", "reach_grant_id", "reach_grants"}
          ],
          into: %{} do
        {table,
         keys("""
         SELECT DISTINCT #{column} FROM public.#{events}
         WHERE actor_principal->'detail'->>'source' = '#{@mark}'
         """)}
      end

    Map.merge(touched, %{
      "org_egress" =>
        keys("""
        SELECT id FROM public.org_egress WHERE organization_id IN (
          SELECT organization_id FROM public.org_egress_events
          WHERE actor_principal->'detail'->>'source' = '#{@mark}')
        """),
      "node_grant_slots" =>
        keys("""
        SELECT organization_id, host_index FROM public.node_grants
        WHERE id IN (SELECT node_grant_id FROM public.node_grant_events
                     WHERE kind = 'granted' AND actor_principal->'detail'->>'source' = '#{@mark}')
        """),
      "subjects" => keys("SELECT machine_id FROM public.nodes WHERE id = ANY($1)", [hosts])
    })
  end

  defp keys(sql, params \\ []), do: MapSet.new(Target.query!(sql, params).rows)

  # ── Claims ────────────────────────────────────────────────────────────────

  # Each said of the nodes as they are here: one claim each, by the tenant its
  # owner is in, with the node's own name, open while the node is.
  defp claims(rows, options) do
    %{rows: [[nodes, unclaimed, misnamed, misowned, misenrolled, misended]]} =
      Target.query!("""
      SELECT count(*),
             count(*) FILTER (WHERE claims.held IS DISTINCT FROM 1),
             count(*) FILTER (WHERE claim.name IS DISTINCT FROM nodes.name
               OR claim.machine_id IS DISTINCT FROM nodes.machine_id
               OR claim.user_id IS DISTINCT FROM nodes.user_id
               OR claim.case_runtime_id IS DISTINCT FROM nodes.case_runtime_id),
             count(*) FILTER (WHERE claim.tenant_id IS DISTINCT FROM subjects.tenant_id),
             count(*) FILTER (WHERE claim.enrollment_id IS DISTINCT FROM enrollment.id),
             count(*) FILTER (WHERE (claim.ended_at IS NULL) IS DISTINCT FROM
                                    (nodes.status = 'active'))
      FROM public.nodes
      LEFT JOIN public.subjects ON subjects.id =
        COALESCE(nodes.machine_id, nodes.user_id, nodes.case_runtime_id)
      LEFT JOIN LATERAL (
        SELECT count(*) AS held FROM public.node_claims WHERE node_id = nodes.id
      ) AS claims ON true
      LEFT JOIN LATERAL (
        SELECT * FROM public.node_claims WHERE node_id = nodes.id LIMIT 1
      ) AS claim ON true
      LEFT JOIN LATERAL (
        SELECT id FROM public.enrollments WHERE node_id = nodes.id LIMIT 1
      ) AS enrollment ON true
      """)

    %{rows: [[strangers]]} =
      Target.query!(
        """
        SELECT (SELECT count(*) FROM public.node_claims
                WHERE tenant_id IS NOT NULL AND tenant_id <> $1)
             + (SELECT count(*) FROM public.networks
                WHERE tenant_id IS NOT NULL AND tenant_id <> $1)
        """,
        [options.tenant_id]
      )

    for {count, said} <- [
          {abs(nodes - rows.counts["nodes"].kept), "nodes are missing or extra"},
          {unclaimed, "nodes do not have exactly one claim"},
          {misnamed, "claims differ from their node in name or owner"},
          {misowned, "claims are another tenant's than their node's owner"},
          {misenrolled, "claims name another enrollment than their node's"},
          {misended, "claims are open on a revoked node, or ended on an active one"},
          {strangers, "networks or claims belong to another tenant"}
        ],
        count > 0,
        do: "#{count} #{said}"
  end

  # ── Documents ─────────────────────────────────────────────────────────────

  defp nodes(source, hosts, infra, gateway?) do
    moved = %{addresses: addresses(hosts, infra), org: infra && slug(infra)}
    served = served(hosts, infra)
    platforms = platforms()

    %{rows: active} =
      Target.query!("SELECT id FROM public.nodes WHERE status = 'active' ORDER BY id")

    empty = %{same: 0, different: %{}, without_documents: %{}, moved: hosts, served: []}

    active
    |> Enum.map(fn [id] -> Ecto.UUID.load!(id) end)
    |> Enum.reduce({empty, []}, fn id, {nodes, notes} ->
      about = %{
        platform?: id in platforms,
        gateway?: gateway?,
        host?: id in hosts,
        served?: id in served
      }

      case document(source, id, moved, about) do
        :moved ->
          {nodes, notes}

        :served ->
          {%{nodes | served: nodes.served ++ [id]}, notes}

        {:same, said} ->
          {%{nodes | same: nodes.same + 1}, said ++ notes}

        {:different, differences, said} ->
          {put_in(nodes.different[id], differences), said ++ notes}

        {:none, reason} ->
          {put_in(nodes.without_documents[id], reason), notes}
      end
    end)
    |> then(fn {nodes, notes} -> {nodes, notes |> Enum.uniq() |> Enum.sort()} end)
  end

  # A moved host has nothing to be compared with, but it must have a document.
  defp document(_source, id, _moved, %{host?: true}) do
    case RenderWorker.preview(id) do
      {:ok, _documents} -> :moved
      {none, _why} = found when none in [:skip, :closed] -> {:different, [unserved(found)], []}
    end
  end

  defp document(source, id, moved, about) do
    %{platform?: platform?, gateway?: gateway?, served?: served?} = about
    stored = stored(source, id)

    case {RenderWorker.preview(id), stored} do
      {{:ok, _documents}, %{outcome: outcome}}
      when served? and outcome in [nil, "awaiting_gateway"] ->
        :served

      {{:ok, _documents}, %{world: nil}} ->
        {:different, [difference("world", nil, "a document")], []}

      {{:ok, documents}, stored} ->
        {config, told} = as_the_source_writes(plain(documents.config), stored.config)

        both = [
          differences("world", stored.world, plain(documents.world), moved),
          differences("config", stored.config, config, moved)
        ]

        both |> Enum.concat() |> judge(stored, config, platform?) |> telling(told)

      # The closed network's own document is an empty one, and its config is
      # left as it was. One closed before it was ever rendered has none.
      {{:closed, _world}, %{world: nil}} ->
        {:none, "closed"}

      {{:closed, world}, stored} ->
        "world" |> differences(stored.world, plain(world), moved) |> judge(stored, nil, false)

      # Left without the platform's network, nodes wait for a gateway, and one
      # that was only ever in that network has no place.
      {{:skip, reason}, _stored} when not gateway? and reason in [:awaiting_gateway, :ungranted] ->
        {:none, Atom.to_string(reason)}

      # Nothing is rendered for it here. The source must say so for the same
      # reason, or its network lost something on the way.
      {{:skip, reason}, stored} ->
        if stored.outcome in [nil, Atom.to_string(reason)] and
             (stored.outcome != nil or stored.world == nil),
           do: {:none, Atom.to_string(reason)},
           else: {:different, [difference("world", stored.outcome, Atom.to_string(reason))], []}
    end
  end

  defp unserved({:skip, reason}), do: difference("world", "a document", Atom.to_string(reason))
  defp unserved({:closed, _world}), do: difference("world", "a document", "closed")

  defp judge(differences, stored, config, platform?) do
    {builds, rest} = Enum.split_with(differences, &String.starts_with?(&1.path, "config.update"))

    {homes, rest} =
      Enum.split_with(rest, &(platform? and home?(&1.path) and own?(stored.config, config)))

    builds =
      for build <- builds do
        "nodes are told another connector build: #{build.path} is #{inspect(build.source)} " <>
          "in the source and #{inspect(build.target)} from this image"
      end

    homes =
      if homes == [],
        do: [],
        else: ["the platform's node is told its gateway and exit from another of its networks"]

    notes = builds ++ homes

    if rest == [], do: {:same, notes}, else: {:different, rest, notes}
  end

  defp home?(path), do: path =~ ~r/\Aconfig\.(gateway\.address|egress)(\.|\z|\[)/

  # A place's `gateway_address` is this image's to write
  # (`Sixnet.Overlay.Render.config_for/6`), from the gateways the World's
  # records are already compared by. A source whose documents carry it on no
  # place wrote them before there was one: the places are then compared
  # without it, and it is told. A source that writes it is compared whole.
  @gateway_of_each "nodes are told each organization's gateway on their place there, " <>
                     "which the source's documents do not carry: config.grants[].gateway_address"

  defp as_the_source_writes(%{"grants" => places} = config, %{"grants" => stored})
       when is_list(places) and is_list(stored) do
    if carried?(places) and not carried?(stored),
      do: {%{config | "grants" => Enum.map(places, &Map.delete(&1, "gateway_address"))}, true},
      else: {config, false}
  end

  defp as_the_source_writes(config, _stored), do: {config, false}

  defp carried?(places),
    do: Enum.any?(places, &(is_map(&1) and is_map_key(&1, "gateway_address")))

  defp telling(judged, false), do: judged
  defp telling({:same, notes}, true), do: {:same, [@gateway_of_each | notes]}

  defp telling({:different, differences, notes}, true),
    do: {:different, differences, [@gateway_of_each | notes]}

  defp own?(%{"grants" => places} = stored, %{} = config) do
    own = Enum.map(places, & &1["address"])
    stored["gateway"]["address"] in own and config["gateway"]["address"] in own
  end

  defp own?(_stored, _config), do: false

  defp stored(source, id) do
    id = Ecto.UUID.dump!(id)

    newest = fn table ->
      case Source.rows(
             source,
             "SELECT rendered FROM public.#{table} WHERE node_id = $1 ORDER BY revision DESC LIMIT 1",
             [id]
           ) do
        [[rendered]] -> rendered
        [] -> nil
      end
    end

    outcome =
      Source.rows(source, "SELECT outcome FROM public.overlay_render_marks WHERE node_id = $1", [
        id
      ])

    %{
      world: newest.("world_revisions"),
      config: newest.("node_config_revisions"),
      outcome: outcome |> List.flatten() |> List.first()
    }
  end

  defp plain(document), do: document |> Jason.encode!() |> Jason.decode!()

  defp platforms do
    %{rows: rows} =
      Target.query!("SELECT node_id FROM public.node_claims WHERE tenant_id IS NULL")

    MapSet.new(rows, fn [id] -> Ecto.UUID.load!(id) end)
  end

  # The nodes that had a place in the infra network before the gateway did.
  defp served(_hosts, nil), do: MapSet.new()

  defp served(hosts, infra) do
    %{rows: rows} =
      Target.query!(
        """
        SELECT node_id FROM public.node_grants
        WHERE organization_id = $1 AND status = 'active' AND node_id <> ALL($2)
          AND id NOT IN (SELECT node_grant_id FROM public.node_grant_events
                         WHERE kind = 'granted'
                           AND actor_principal->'detail'->>'source' = '#{@mark}')
        """,
        [infra, Enum.map(hosts, &Ecto.UUID.dump!/1)]
      )

    MapSet.new(rows, fn [id] -> Ecto.UUID.load!(id) end)
  end

  defp slug(network) do
    %{rows: [[slug]]} =
      Target.query!("SELECT slug FROM public.networks WHERE id = $1", [network])

    slug
  end

  # Every address a moved host has or had, and where the gateway was placed for
  # them, every address in that network.
  defp addresses([], nil), do: MapSet.new()

  defp addresses(hosts, infra) do
    %{rows: rows} =
      Target.query!(
        """
        SELECT networks.overlay_prefix, node_grants.host_index
        FROM public.node_grants JOIN public.networks ON networks.id = organization_id
        WHERE node_id = ANY($1) OR organization_id = $2
        """,
        [Enum.map(hosts, &Ecto.UUID.dump!/1), infra]
      )

    MapSet.new(rows, fn [prefix, index] ->
      prefix
      |> Prefix.address(index)
      |> Map.fetch!(:address)
      |> :inet.ntoa()
      |> to_string()
    end)
  end

  defp differences(path, stored, rendered, moved) do
    path |> diff(without(stored, moved), without(rendered, moved)) |> Enum.take(50)
  end

  defp without(nil, _moved), do: nil

  defp without(document, moved) do
    document = Map.delete(document, "revision")

    if MapSet.size(moved.addresses) == 0,
      do: document,
      else: Map.new(document, fn {part, held} -> {part, unmoved(held, moved)} end)
  end

  defp unmoved(held, moved) when is_list(held), do: Enum.reject(held, &names?(&1, moved))
  defp unmoved(held, _moved), do: held

  # A place is listed by name too, without its address. No node but the gateway
  # and those in `served` is told of the network the gateway was placed in.
  defp names?(%{"org" => org}, %{org: org}) when is_binary(org), do: true
  defp names?(%{} = entry, moved), do: entry |> Map.values() |> Enum.any?(&names?(&1, moved))
  defp names?(entry, moved) when is_list(entry), do: Enum.any?(entry, &names?(&1, moved))

  defp names?(entry, moved) when is_binary(entry),
    do: hd(String.split(entry, "/")) in moved.addresses

  defp names?(_entry, _moved), do: false

  defp diff(_path, same, same), do: []

  defp diff(path, %{} = stored, %{} = rendered) do
    (Map.keys(stored) ++ Map.keys(rendered))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.flat_map(fn key ->
      case {Map.fetch(stored, key), Map.fetch(rendered, key)} do
        {{:ok, left}, {:ok, right}} -> diff("#{path}.#{key}", left, right)
        {{:ok, left}, :error} -> [difference("#{path}.#{key}", left, :absent)]
        {:error, {:ok, right}} -> [difference("#{path}.#{key}", :absent, right)]
      end
    end)
  end

  # Lists of entries: what one has that the other lacks says more than which
  # places no longer line up.
  defp diff(path, stored, rendered) when is_list(stored) and is_list(rendered) do
    case {stored -- rendered, rendered -- stored} do
      {[], []} -> [difference("#{path} (order)", stored, rendered)]
      {gone, new} -> [difference(path, gone, new)]
    end
  end

  defp diff(path, stored, rendered), do: [difference(path, stored, rendered)]

  defp difference(path, source, target), do: %{path: path, source: source, target: target}
end
