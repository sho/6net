defmodule Sixnet.Import.Gentility.Target do
  @moduledoc """
  This service's side of the import: the transaction, what must be true before
  it, and the writes that are not the ordinary writers'.

  ## What it may be run on

  An installation nothing has been made in: the thirty tables, the subjects,
  the memberships, the claims, the event feed and the idempotency keys are
  empty, and the only network is the platform's, as the migration left it. One
  tenant being empty is not enough. The prefixes, the change stream, the head's
  place in it and the certificate authority belong to the whole installation,
  and two histories of them cannot be one.
  """

  import Ecto.Query

  alias Sixnet.AfterCommit
  alias Sixnet.Import.Gentility.Source
  alias Sixnet.Import.Gentility.Tables
  alias Sixnet.Overlay.Network
  alias Sixnet.Repo
  alias Sixnet.Tenants.Tenant

  @forever [timeout: :infinity, log: false]
  @records ~w(networks subjects memberships node_claims)
  # Not written to, but a row in any means a client has used this service.
  @used ~w(events idempotency_keys network_policies network_policy_events org_links)

  @doc """
  Runs `fun` in one transaction nobody else can write the network beside. An
  `{:error, _}` or a raise leaves nothing.
  """
  @spec write((-> {:ok, result} | {:error, reason})) :: {:ok, result} | {:error, reason}
        when result: var, reason: var
  def write(fun) do
    AfterCommit.transact(
      fn ->
        query!("SET LOCAL lock_timeout = '10s'")
        query!("LOCK TABLE #{Enum.join(@records ++ Tables.names(), ", ")} IN EXCLUSIVE MODE")
        fun.()
      end,
      @forever
    )
  end

  @doc """
  Runs `fun` in a transaction Postgres refuses every write in. It is rolled
  back whatever happens.
  """
  @spec read((-> result)) :: result when result: var
  def read(fun) do
    {:error, {:read, result}} =
      Repo.transact(
        fn ->
          query!("SET TRANSACTION READ ONLY")
          {:error, {:read, fun.()}}
        end,
        @forever
      )

    result
  end

  @doc "The tenant, or why it cannot be imported into."
  @spec tenant(Ecto.UUID.t()) :: {:ok, Tenant.t()} | {:error, [String.t()]}
  def tenant(tenant_id) do
    case Repo.get(Tenant, tenant_id) do
      nil -> {:error, ["there is no tenant #{tenant_id}"]}
      %Tenant{disabled_at: nil} = tenant -> {:ok, tenant}
      %Tenant{} -> {:error, ["tenant #{tenant_id} is disabled"]}
    end
  end

  @doc "Whether nothing has been made here yet. See the moduledoc."
  @spec fresh() :: :ok | {:error, [String.t()]}
  def fresh do
    platform = Network.platform_id()

    networks = Repo.aggregate(from(n in Network, where: n.id != ^platform), :count)

    used =
      Repo.exists?(
        from(n in Network,
          where: n.id == ^platform,
          where: not (is_nil(n.tenant_id) and is_nil(n.overlay_prefix) and is_nil(n.closed_at))
        )
      )

    held =
      for table <- (@records -- ["networks"]) ++ @used ++ Tables.names(),
          %{rows: [[true]]} <- [query!("SELECT EXISTS (SELECT FROM public.#{table})")],
          do: table

    [
      {networks > 0, "it has #{networks} networks"},
      {used, "its platform network is in use"},
      {held != [], "there are rows in #{Enum.join(held, ", ")}"}
    ]
    |> Enum.filter(&elem(&1, 0))
    |> case do
      [] -> :ok
      found -> {:error, Enum.map(found, &"this installation is not empty: #{elem(&1, 1)}")}
    end
  end

  @doc "Writes rows, each a map by column, in as many statements as they need."
  @spec insert(String.t(), [String.t()], [map()]) :: :ok
  def insert(_table, _columns, []), do: :ok

  def insert(table, columns, rows) do
    rows
    |> Enum.chunk_every(500)
    |> Enum.each(fn rows ->
      width = length(columns)

      places =
        Enum.map_join(0..(length(rows) - 1), ", ", fn row ->
          "(" <> Enum.map_join(1..width, ", ", &"$#{row * width + &1}") <> ")"
        end)

      names = Enum.map_join(columns, ", ", &~s("#{&1}"))
      values = for row <- rows, column <- columns, do: stored(Map.fetch!(row, column))
      query!(~s[INSERT INTO public."#{table}" (#{names}) VALUES #{places}], values)
    end)
  end

  # Encrypted again, under this service's own key.
  defp stored({:secret, plaintext}), do: Sixnet.Vault.encrypt!(plaintext)
  defp stored(value), do: value

  @doc "Writes records whose keys are atoms, all with the same ones."
  @spec insert_records(String.t(), [map()]) :: :ok
  def insert_records(_table, []), do: :ok

  def insert_records(table, [first | _rest] = records) do
    columns = Map.keys(first)

    insert(
      table,
      Enum.map(columns, &Atom.to_string/1),
      Enum.map(records, &Map.new(&1, fn {key, value} -> {Atom.to_string(key), value} end))
    )
  end

  @doc "Makes the platform's row, which the migrations seeded, the source's."
  @spec replace_platform(map()) :: :ok
  def replace_platform(network) do
    query!(
      """
      INSERT INTO public.networks
        (id, name, slug, overlay_prefix, closed_at, device_approval, inserted_at, updated_at)
      VALUES ($1, $2, $3, $4, $5, $6, $7, $8)
      ON CONFLICT (id) DO UPDATE SET
        name = EXCLUDED.name, slug = EXCLUDED.slug, overlay_prefix = EXCLUDED.overlay_prefix,
        closed_at = EXCLUDED.closed_at, device_approval = EXCLUDED.device_approval,
        inserted_at = EXCLUDED.inserted_at, updated_at = EXCLUDED.updated_at
      """,
      [
        network.id,
        network.name,
        network.slug,
        network.overlay_prefix,
        network.closed_at,
        network.device_approval,
        network.inserted_at,
        network.updated_at
      ]
    )

    :ok
  end

  @doc """
  Gives every node the claim its owner's tenant has on it, as an event and as
  the row it projects to.

  Gentility has no claims, so this says of each node what the migration that
  made the table said of the nodes already here
  (`Sixnet.Repo.Migrations.CreateNodeClaims`): claimed when it enrolled, and
  ended when it was revoked. The platform's nodes are claimed too, by nobody's
  tenant; the gateway is only recognised by its claim.
  """
  @spec claim_nodes() :: non_neg_integer()
  def claim_nodes do
    %{num_rows: claimed} =
      query!("""
      WITH claims AS MATERIALIZED (
        SELECT uuidv7() AS id,
               nodes.id AS node_id,
               subjects.tenant_id,
               nodes.name,
               nodes.machine_id,
               nodes.user_id,
               nodes.case_runtime_id,
               enrollments.id AS enrollment_id,
               COALESCE(stream.enrolled_at, nodes.inserted_at) AS claimed_at,
               CASE WHEN nodes.status = 'revoked'
                    THEN COALESCE(stream.revoked_at, nodes.updated_at) END AS ended_at,
               COALESCE(stream.seq, 0) + 1 AS seq
        FROM nodes
        JOIN subjects
          ON subjects.id = COALESCE(nodes.machine_id, nodes.user_id, nodes.case_runtime_id)
        LEFT JOIN enrollments ON enrollments.node_id = nodes.id
        LEFT JOIN LATERAL (
          SELECT max(seq) AS seq,
                 min(occurred_at) FILTER (WHERE kind = 'enrolled') AS enrolled_at,
                 min(occurred_at) FILTER (WHERE kind = 'revoked') AS revoked_at
          FROM node_events WHERE node_events.node_id = nodes.id
        ) AS stream ON true
      ), events AS (
        INSERT INTO node_events
          (id, node_id, seq, kind, payload, actor_principal, actor_kind, occurred_at, inserted_at)
        SELECT uuidv7(), node_id, seq, 'claimed',
               jsonb_build_object(
                 'claim_id', id, 'tenant_id', tenant_id, 'name', name,
                 'machine_id', machine_id, 'user_id', user_id,
                 'case_runtime_id', case_runtime_id, 'enrollment_id', enrollment_id),
               '{"kind": "system", "display": "gentility_import",
                 "detail": {"source": "gentility_import"}}'::jsonb,
               'system', claimed_at, now() AT TIME ZONE 'UTC'
        FROM claims
      )
      INSERT INTO node_claims
        (id, node_id, tenant_id, name, machine_id, user_id, case_runtime_id, enrollment_id,
         claimed_at, ended_at, inserted_at, updated_at)
      SELECT id, node_id, tenant_id, name, machine_id, user_id, case_runtime_id, enrollment_id,
             claimed_at, ended_at, now() AT TIME ZONE 'UTC', now() AT TIME ZONE 'UTC'
      FROM claims
      """)

    claimed
  end

  @doc """
  Moves every sequence behind a copied column past the highest number used on
  either side, and answers where each now stands. The source's counts numbers
  it gave to rows since deleted.

  A sequence does not roll back, so this is the last write.
  """
  @spec advance_sequences(Source.t()) :: %{String.t() => pos_integer()}
  def advance_sequences(%Source{} = source) do
    owned = """
    SELECT sequence.relname, owner.relname, attribute.attname
    FROM pg_depend depend
    JOIN pg_class sequence ON sequence.oid = depend.objid AND sequence.relkind = 'S'
    JOIN pg_class owner ON owner.oid = depend.refobjid
    JOIN pg_namespace namespace ON namespace.oid = owner.relnamespace
    JOIN pg_attribute attribute
      ON attribute.attrelid = owner.oid AND attribute.attnum = depend.refobjsubid
    WHERE depend.deptype IN ('a', 'i') AND namespace.nspname = 'public'
      AND owner.relname = ANY($1)
    """

    theirs = source |> Source.rows(owned, [Tables.names()]) |> Map.new(&sequence/1)

    for [_name, table, column] = row <- query!(owned, [Tables.names()]).rows,
        {key, name} = sequence(row),
        used = highest(source, theirs[key], name, table, column),
        into: %{} do
      query!("SELECT setval($1::text::regclass, $2)", [~s(public."#{name}"), used])
      {name, used}
    end
  end

  defp sequence([name, table, column]), do: {{table, column}, name}

  defp highest(source, theirs, ours, table, column) do
    %{rows: [[copied]]} = query!(~s[SELECT max("#{column}") FROM public."#{table}"])
    last = ~s[SELECT CASE WHEN is_called THEN last_value END FROM public.]

    given =
      if theirs, do: source |> Source.rows([last, ?", theirs, ?"]) |> hd() |> hd()

    %{rows: [[here]]} = query!(last <> ~s["#{ours}"])
    Enum.max(Enum.reject([copied, given, here], &is_nil/1), fn -> nil end)
  end

  @doc "Checks the foreign keys that wait for the commit, while an error can still be told."
  @spec check_constraints() :: :ok
  def check_constraints do
    query!("SET CONSTRAINTS ALL IMMEDIATE")
    query!("SET CONSTRAINTS ALL DEFERRED")
    :ok
  end

  @doc "One statement, unlogged: its parameters are people's data."
  @spec query!(iodata(), list()) :: Postgrex.Result.t()
  def query!(sql, params \\ []), do: Repo.query!(sql, params, @forever)
end
