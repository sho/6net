defmodule Sixnet.Import.Gentility.Tables do
  @moduledoc """
  The thirty tables that are copied row for row, in the order their foreign
  keys allow.

  The two sides have the same tables with the same columns, so a table here
  needs no list of its columns: they are read from both databases and must
  agree (`columns/2`). What this module adds is what a schema does not say:

    * `key` orders the rows and names one when the two sides are compared.
    * `refs` is what happens to a row whose parent is left behind: `:drop` or
      `:nilify`, as the foreign key's own `ON DELETE` has it.
    * `enums` are the columns that hold one of a fixed set of words.
    * `secrets` are encrypted under the source's key.
    * `free_text` is written by people and by programs' error messages, so an
      address in it is blanked. An address in any other column is refused.
    * `ledger` marks an event ledger, whose actor is rewritten.
  """

  alias Sixnet.Import.Gentility.Error
  alias Sixnet.Import.Gentility.Source
  alias Sixnet.Overlay
  alias Sixnet.Repo

  @type ref :: {column :: String.t(), parent :: String.t(), :drop | :nilify}

  @type t :: %{
          name: String.t(),
          key: [String.t()],
          refs: [ref()],
          enums: %{String.t() => [String.t()]},
          secrets: [String.t()],
          free_text: [String.t()],
          added_columns: [String.t()],
          ledger: boolean()
        }

  @doc "Every copied table, parents first."
  @spec all() :: [t()]
  def all do
    [
      table("overlay_prefixes", key: ["index"], refs: [organization(:nilify)]),
      table("nodes",
        refs: [
          {"machine_id", "subjects", :drop},
          {"user_id", "subjects", :drop},
          {"case_runtime_id", "subjects", :drop}
        ],
        enums: enums(Overlay.Node, [:status]),
        free_text: ["last_update_failure"]
      ),
      table("enrollments",
        refs: [
          organization(),
          {"machine_id", "subjects", :drop},
          {"user_id", "subjects", :drop},
          {"case_runtime_id", "subjects", :drop},
          {"node_id", "nodes", :nilify}
        ],
        enums: enums(Overlay.Enrollment, [:state]),
        free_text: ["reason", "machine_label"],
        # This service's own: Gentility's claims have no expiry.
        added_columns: ["claim_expires_in"]
      ),
      table("enrollment_material",
        refs: [{"enrollment_id", "enrollments", :drop}],
        secrets: ["ciphertext"]
      ),
      ledger("enrollment_events", Overlay.EnrollmentEvent, [
        organization(),
        {"enrollment_id", "enrollments", :drop}
      ]),
      # The claim kinds are this service's own: Gentility has no claims, so
      # one there is as unknown as any other word.
      table("node_events",
        refs: [of_node()],
        enums: %{
          "kind" =>
            Overlay.NodeEvent.kinds() -- ~w(claimed claim_ended claim_expiry_set claim_lapsed)
        },
        free_text: ["payload", "actor_subject_id"],
        ledger: true
      ),
      table("node_keys", refs: [of_node()]),
      table("node_presence",
        refs: [of_node()],
        free_text: ["version", "endpoint", "services", "peer_paths", "local_addresses"]
      ),
      table("node_grant_slots",
        key: ["organization_id", "host_index"],
        refs: [organization(), of_node("node_id", :nilify)]
      ),
      table("node_grants",
        refs: [organization(), of_node()],
        enums: enums(Overlay.NodeGrant, [:status]),
        added_columns: ["tags", "link_id"]
      ),
      # `tags_set` and `relabeled` are this service's own: Gentility has no
      # org-scoped node tags, and gives no place a second name.
      table("node_grant_events",
        refs: [organization(), {"node_grant_id", "node_grants", :drop}],
        enums: %{"kind" => Overlay.NodeGrantEvent.kinds() -- ~w(tags_set relabeled)},
        free_text: ["payload", "actor_subject_id"],
        ledger: true
      ),
      table("node_services",
        refs: [organization(), of_node()],
        enums:
          Map.put(
            enums(Overlay.NodeService, [:status]),
            "kind",
            Enum.map(Overlay.NodeService.kinds(), &Atom.to_string/1)
          ),
        # Null for every kind the source can hold, which are the nine.
        added_columns: ["reach", "carry"]
      ),
      ledger("node_service_events", Overlay.NodeServiceEvent, [
        organization(),
        {"node_service_id", "node_services", :drop}
      ]),
      table("reach_grants",
        refs: [
          organization(),
          of_node("grantee_node_id"),
          {"service_id", "node_services", :drop}
        ],
        enums: enums(Overlay.ReachGrant, [:status, :basis])
      ),
      ledger("reach_grant_events", Overlay.ReachGrantEvent, [
        organization(),
        {"reach_grant_id", "reach_grants", :drop}
      ]),
      table("org_egress",
        refs: [organization(), {"selected_service_id", "node_services", :nilify}]
      ),
      ledger("org_egress_events", Overlay.OrgEgressEvent, [organization()]),
      table("runtime_tokens",
        refs: [
          of_node(),
          {"enrollment_id", "enrollments", :nilify},
          {"case_runtime_id", "subjects", :nilify}
        ]
      ),
      # A close names the admission it closes, so `admit` goes first.
      table("egress_facts",
        key: ["kind", "id"],
        refs: [
          organization(),
          of_node("relay_node_id", :nilify),
          of_node("source_node_id", :nilify),
          {"case_runtime_id", "subjects", :nilify},
          {"service_id", "node_services", :nilify}
        ],
        enums: enums(Overlay.EgressFact, [:kind, :decision]),
        free_text: ["host", "reason", "close_reason"]
      ),
      table("world_revisions", refs: [of_node()]),
      table("node_config_revisions", refs: [of_node()]),
      table("overlay_changes",
        key: ["seq"],
        refs: [of_node()],
        enums: %{"kind" => ~w(world removed)}
      ),
      table("overlay_render_marks",
        key: ["node_id"],
        refs: [of_node()],
        enums: enums(Overlay.RenderMark, [:outcome])
      ),
      table("overlay_head_cursors"),
      # The three are this service's own: Gentility has one root and no states.
      # Its root arrives `issuing`, which is the column's default.
      table("overlay_ca_keys",
        secrets: ["encrypted_private_key"],
        added_columns: ["state", "activated_at", "last_issued_at"]
      ),
      table("derp_revocations",
        key: ["seq"],
        enums: %{"reason" => Overlay.DerpRevocation.reasons()}
      ),
      table("overlay_traffic",
        refs: [
          organization(),
          of_node("reporter_node_id"),
          of_node("peer_node_id", :nilify)
        ]
      ),
      table("overlay_traffic_coverage", refs: [of_node("reporter_node_id")]),
      table("reach_refusals",
        refs: [
          organization(),
          of_node("reporter_node_id", :nilify),
          of_node("source_node_id", :nilify),
          of_node("destination_node_id", :nilify)
        ],
        enums: enums(Overlay.ReachRefusal, [:side, :protocol, :reason])
      ),
      table("reach_refusal_mutes",
        refs: [
          organization(),
          {"user_id", "subjects", :drop},
          of_node("source_node_id"),
          of_node("destination_node_id")
        ],
        enums: enums(Overlay.ReachRefusalMute, [:protocol])
      )
    ]
  end

  @doc "The names of the copied tables."
  @spec names() :: [String.t()]
  def names, do: Enum.map(all(), & &1.name)

  @doc """
  Each table's shared columns as `{name, type}`, having checked that both sides
  agree on every copied column (ignoring columns explicitly declared in
  `added_columns` that belong only to this service and carry database defaults).
  """
  @spec columns(Source.t()) :: {:ok, %{String.t() => [{String.t(), String.t()}]}} | {:error, list}
  def columns(%Source{} = source) do
    sql = """
    SELECT class.relname, attribute.attname, format_type(attribute.atttypid, attribute.atttypmod)
    FROM pg_attribute attribute
    JOIN pg_class class ON class.oid = attribute.attrelid
    JOIN pg_namespace namespace ON namespace.oid = class.relnamespace
    WHERE namespace.nspname = 'public' AND class.relkind = 'r'
      AND class.relname = ANY($1) AND attribute.attnum > 0 AND NOT attribute.attisdropped
    ORDER BY class.relname, attribute.attnum
    """

    tables = all()
    ours = by_table(Repo.query!(sql, [names()], log: false).rows)
    theirs = by_table(Source.rows(source, sql, [names()]))

    case Enum.flat_map(tables, &drift(&1.name, ours[&1.name], theirs[&1.name], &1.added_columns)) do
      [] ->
        shared =
          Map.new(tables, fn table ->
            {table.name,
             Enum.reject(ours[table.name], fn {col, _type} -> col in table.added_columns end)}
          end)

        {:ok, shared}

      problems ->
        {:error, problems}
    end
  end

  defp by_table(rows),
    do: Enum.group_by(rows, &hd/1, fn [_table, column, type] -> {column, type} end)

  defp drift(table, nil, _theirs, _added), do: ["#{table} is missing here: run the migrations"]
  defp drift(table, _ours, nil, _added), do: ["#{table} is missing in the source"]

  defp drift(table, ours, theirs, added) do
    our_names = MapSet.new(ours, &elem(&1, 0))
    missing_added = Enum.reject(added, &MapSet.member?(our_names, &1))

    if missing_added != [] do
      ["#{table} is missing columns here (#{Enum.join(missing_added, ", ")}): run the migrations"]
    else
      shared_ours = Enum.reject(ours, fn {col, _type} -> col in added end)

      case {shared_ours -- theirs, theirs -- shared_ours} do
        {[], []} ->
          []

        {here, there} ->
          [
            "#{table} has different columns: only here #{spell(here)}; only in the source " <>
              spell(there)
          ]
      end
    end
  end

  defp spell([]), do: "none"
  defp spell(columns), do: Enum.map_join(columns, ", ", fn {name, type} -> "#{name} #{type}" end)

  @doc "A table by name. Raises for one that is not copied."
  @spec fetch!(String.t()) :: t()
  def fetch!(name), do: Enum.find(all(), &(&1.name == name)) || raise(Error, "no table #{name}")

  defp table(name, opts \\ []) do
    Map.merge(
      %{
        name: name,
        key: ["id"],
        refs: [],
        enums: %{},
        secrets: [],
        free_text: [],
        added_columns: [],
        ledger: false
      },
      Map.new(opts)
    )
  end

  defp ledger(name, schema, refs) do
    table(name,
      refs: refs,
      enums: %{"kind" => schema.kinds()},
      free_text: ["payload", "actor_subject_id"],
      ledger: true
    )
  end

  defp organization(action \\ :drop), do: {"organization_id", "networks", action}
  defp of_node(column \\ "node_id", action \\ :drop), do: {column, "nodes", action}

  defp enums(schema, fields) do
    Map.new(fields, fn field ->
      {Atom.to_string(schema.__schema__(:field_source, field)),
       Ecto.Enum.dump_values(schema, field)}
    end)
  end
end
