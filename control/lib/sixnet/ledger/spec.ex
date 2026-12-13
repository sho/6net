defmodule Sixnet.Ledger.Spec do
  @moduledoc """
  One aggregate's declaration of its append-only stream.

  A spec is data: it names the table (through its Ecto schema), the columns
  that identify a subject, the columns the actor snapshot is written to, and
  optionally a projection and a reducer. `Sixnet.Ledger` reads it; nothing
  else needs to know how a ledger is shaped.

  ## Subjects

  `subject` is a tuple of column names. A one-column subject is passed **bare**
  (`"task-id"`), a multi-column subject as a tuple in the same order
  (`{"article", id}`).

  ## Lock keys

  The defaults are `"<table>:<v1>:<v2>"` for a subject and `"<table>:org:<id>"`
  for the org. Both are overridable, because a ledger migrated onto this module
  must keep the exact key strings it locked on before — changing a key changes
  which writers serialize against each other.

  ## Actor columns

  `actor` maps the four roles onto this table's columns. A role with `nil` for
  its column is simply not written.

  ## Causality columns

  `causality` maps `correlation_id` and `causation_id` onto this table's
  columns, the same way `actor` does — a `nil` column is not written. Both are
  owned keys: like the actor snapshot they describe the call that appended,
  not the event, so `Sixnet.Ledger.append/5` derives them from the actor
  or the options it was handed and refuses them in an event's attrs.

  ## Severity at birth

  `severity` names the columns an event stream stamps its own severity and
  alert routes into, and the per-event-type table it reads them from:

      severity: %{
        column: :severity,
        routes: :routes,
        type_column: :event_type,
        defs: %{"serving_load_failed" => %{severity: "customer_actionable",
                                           routes: ["ui", "sentry"]}}
      }

  The severity column is **owned** — an event's attrs may not set it, the same
  way they may not set the actor snapshot — because "severity is decided once,
  by the stream, from the event's type" is the whole point of writing it at
  birth. Three streams wrote it three times before this field existed and the
  drift was a matter of when, not whether.

  `routes` is different: the defs supply the stream's defaults and an event's
  own `routes` are **unioned** on top, so a caller may add a destination for
  one event and can never silence the ones its type always alerts on.

  `alert` is the callback that turns those routes into an actual alert. It
  runs INSIDE the append's transaction, after the projection, so an alert for
  a rolled-back event is never sent — a transactional outbox, which is what an
  `Oban.insert` in this position already is.

  ## Rebuilding

  `projection` runs inside every append and receives only the rows that append
  inserted. `rebuild` is the offline twin, and the ONLY thing
  `Sixnet.Ledger.rebuild/3` will run: it always receives the WHOLE stream,
  which is a different contract, so a projection is never silently promoted
  into one. A projection that already re-derives from source is named twice —
  `projection: &project/3, rebuild: &project/3`. A ledger whose live writers
  lock the aggregate's row before they append cannot be given a live `projection` without
  migrating every one of those call sites onto the ledger's lock order, but it
  can be given a `rebuild` today.

  `subjects` lists an org's subjects for `Sixnet.Ledger.rebuild_org/3`. The
  default reads `SELECT DISTINCT` over the subject columns of the ledger's own
  table, which needs an `org_column`; a spec without one
  supplies a function that reads its parent table instead.
  """

  @enforce_keys [:schema, :subject]
  defstruct [
    :schema,
    :subject,
    :reducer,
    :projection,
    :rebuild,
    :subjects,
    :lock_key,
    :org_lock_key,
    :changeset,
    :source,
    :broadcast_table,
    org_column: :organization_id,
    org_seq: false,
    org_lock: false,
    seq_column: :seq,
    actor: %{kind: nil, subject_id: nil, display: nil, blob: nil},
    causality: %{correlation_id: nil, causation_id: nil},
    severity: nil,
    alert: nil,
    broadcast: true
  ]

  @actor_defaults %{kind: nil, subject_id: nil, display: nil, blob: nil}
  @causality_defaults %{correlation_id: nil, causation_id: nil}
  @severity_defaults %{column: :severity, routes: :routes, type_column: :event_type, defs: %{}}

  @type actor_map :: %{
          kind: atom() | nil,
          subject_id: atom() | nil,
          display: atom() | nil,
          blob: atom() | nil
        }

  @type causality_map :: %{
          correlation_id: atom() | nil,
          causation_id: atom() | nil
        }

  @typedoc """
  One event type's severity and the routes it always alerts on.
  """
  @type severity_def :: %{severity: String.t() | nil, routes: [String.t()]}

  @type severity_map :: %{
          column: atom(),
          routes: atom() | nil,
          type_column: atom(),
          defs: %{optional(String.t()) => severity_def()}
        }

  @type t :: %__MODULE__{
          schema: module(),
          subject: tuple(),
          reducer: module() | nil,
          projection:
            (Ecto.Repo.t(), term(), [struct()] -> {:ok, term()} | {:error, term()}) | nil,
          rebuild: (Ecto.Repo.t(), term(), [struct()] -> {:ok, term()} | {:error, term()}) | nil,
          subjects: (Ecto.Repo.t(), String.t() -> [term()]) | nil,
          lock_key: (term() -> String.t()),
          org_lock_key: (String.t() -> String.t()),
          changeset: (struct(), map() -> Ecto.Changeset.t()),
          source: String.t() | nil,
          broadcast_table: String.t() | (term() -> String.t()) | nil,
          org_column: atom() | nil,
          org_seq: boolean(),
          org_lock: boolean() | ([map()] -> boolean()),
          seq_column: atom(),
          actor: actor_map(),
          causality: causality_map(),
          severity: severity_map() | nil,
          alert: (Ecto.Repo.t(), [struct()] -> :ok | {:error, term()}) | nil,
          broadcast: boolean()
        }

  @doc """
  Builds a spec, filling in the derived defaults (`lock_key`, `org_lock_key`,
  `changeset`) that depend on the schema.
  """
  @spec new(keyword()) :: t()
  def new(opts) when is_list(opts) do
    spec = struct!(__MODULE__, opts)
    table = table(spec)
    schema = spec.schema

    %{
      spec
      | lock_key:
          spec.lock_key ||
            fn subject -> Enum.join([table | Enum.map(values(subject), &to_string/1)], ":") end,
        org_lock_key: spec.org_lock_key || fn org_id -> "#{table}:org:#{org_id}" end,
        changeset: spec.changeset || fn struct, attrs -> schema.changeset(struct, attrs) end,
        actor: Map.merge(@actor_defaults, spec.actor),
        causality: Map.merge(@causality_defaults, spec.causality),
        severity: merge_severity(spec.severity)
    }
  end

  defp merge_severity(nil), do: nil
  defp merge_severity(severity) when is_map(severity), do: Map.merge(@severity_defaults, severity)

  @doc "The ledger's table name, read off its schema."
  @spec table(t()) :: String.t()
  def table(%__MODULE__{schema: schema}), do: schema.__schema__(:source)

  @doc """
  The table name the broadcast hint is stamped with — the ledger's own table
  unless the spec overrides it.

  The hint names the resource a listener reloads, not the table the row landed
  in: a ledger of `node_events` can say `"nodes"`. A ledger whose subjects are
  several kinds of resource overrides it with a 1-arity function of the
  subject instead, because only the subject says which kind a given hint is
  about.
  """
  @spec broadcast_table(t(), term()) :: String.t()
  def broadcast_table(%__MODULE__{broadcast_table: nil} = spec, _subject), do: table(spec)

  def broadcast_table(%__MODULE__{broadcast_table: fun}, subject) when is_function(fun, 1),
    do: fun.(subject)

  def broadcast_table(%__MODULE__{broadcast_table: table}, _subject), do: table

  @doc "The subject's columns, in declaration order."
  @spec subject_fields(t()) :: [atom()]
  def subject_fields(%__MODULE__{subject: subject}), do: Tuple.to_list(subject)

  @doc """
  The columns `Sixnet.Ledger` writes itself, and no caller may supply.

  The subject columns, the org column, the two sequence columns and whichever
  actor and causality columns this table has. Every one of them is derived
  from an argument to `append/5` — the subject that was locked, the
  `:organization_id` that was locked and cursored, the `max(seq)` read under
  those locks, the principal that was snapshotted, the correlation the caller
  arrived with. An event's attrs setting one is not a rename, it is a
  row that disagrees with the lock it was written under:
  `record_activity(case_a, p, %{case_id: case_b.id})` sequences A and inserts
  into B.
  """
  @spec owned_keys(t()) :: MapSet.t(atom())
  def owned_keys(%__MODULE__{} = spec) do
    actor_columns = spec.actor |> Map.values() |> Enum.reject(&is_nil/1)
    causality_columns = spec |> causality_columns() |> Enum.map(fn {_role, column} -> column end)
    org_seq_column = if spec.org_seq, do: [:org_seq], else: []
    # The severity column, and not the routes column beside it: severity is
    # decided by the stream from the event's type, while routes are the
    # stream's defaults with the event's own unioned on top.
    severity_column = if spec.severity, do: [spec.severity.column], else: []

    [spec.seq_column, spec.org_column]
    |> Enum.concat(subject_fields(spec))
    |> Enum.concat(actor_columns)
    |> Enum.concat(causality_columns)
    |> Enum.concat(org_seq_column)
    |> Enum.concat(severity_column)
    |> Enum.reject(&is_nil/1)
    |> MapSet.new()
  end

  @doc "Pairs the subject's columns with one subject value."
  @spec subject_attrs(t(), term()) :: map()
  def subject_attrs(%__MODULE__{} = spec, subject) do
    spec |> subject_fields() |> Enum.zip(values(subject)) |> Map.new()
  end

  @doc """
  The id carried on the broadcast hint — the last (most specific) subject value.

  For every ledger here that is the aggregate's own id, which is what forces `broadcast_table/2` to name the
  **aggregate's** resource and not the events table: a client is handed
  `{table, id}` and looks the pair up as one. `{"node_events", node_id}`
  is a row that does not exist. `{"nodes", node_id}` is the thing the
  listener holds.
  """
  @spec broadcast_id(t(), term()) :: String.t()
  def broadcast_id(%__MODULE__{}, subject), do: subject |> values() |> List.last() |> to_string()

  @doc """
  The subject columns the hint carries beyond its id — every subject column
  but the last, which is already the id.

  A two-column subject like `{subject_kind, subject_id}` gives the id its
  meaning: the id names the row, `subject_kind` says which kind of row, and a
  client holding only the id and a table name would have to guess. A
  single-column subject has nothing to add and returns `%{}`.
  """
  @spec subject_metadata(t(), term()) :: map()
  def subject_metadata(%__MODULE__{} = spec, subject) do
    spec |> subject_attrs(subject) |> Map.delete(spec |> subject_fields() |> List.last())
  end

  @doc "The causality columns this table has, in `{role, column}` pairs."
  @spec causality_columns(t()) :: [{:correlation_id | :causation_id, atom()}]
  def causality_columns(%__MODULE__{causality: causality}) do
    Enum.reject(
      [
        {:correlation_id, causality[:correlation_id]},
        {:causation_id, causality[:causation_id]}
      ],
      fn {_role, column} -> is_nil(column) end
    )
  end

  @doc """
  One event type's severity and routes, from the spec's table.

  An unknown event type gets `%{severity: nil, routes: []}` rather than a
  raise: the changeset is what says a stream's severity is required, and it
  says it with a validation error the caller can read instead of a crash deep
  inside an append.
  """
  @spec severity_def(t(), String.t() | atom() | nil) :: severity_def()
  def severity_def(%__MODULE__{severity: nil}, _event_type),
    do: %{severity: nil, routes: []}

  def severity_def(%__MODULE__{severity: severity}, event_type) do
    defaults = %{severity: nil, routes: []}

    case Map.get(severity.defs, to_string(event_type)) do
      nil -> defaults
      found -> Map.merge(defaults, found)
    end
  end

  defp values(subject) when is_tuple(subject), do: Tuple.to_list(subject)
  defp values(subject), do: [subject]
end
