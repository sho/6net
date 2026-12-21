defmodule Sixnet.Import.Gentility.Rows do
  @moduledoc """
  The source's rows as they are to be here, for writing and for checking.

  The import and the check both read through this module, so what is compared
  is what was meant to be written, and a change to a rule cannot reach one and
  miss the other.

  One thing every node's address rests on is read differently from how it
  is stored there: Gentility gave an organization a whole `/64`, and here it
  holds the first `/80` of that `/64`. Every address is the same either way.

  A `t:t/0` goes through the tables in order (`Sixnet.Import.Gentility.Tables`)
  and gathers as it goes: which rows were left out, so their children are too;
  how many there were; and every reason the import cannot happen.
  """

  alias Sixnet.Import.Gentility.Accounts
  alias Sixnet.Import.Gentility.Scrub
  alias Sixnet.Import.Gentility.Source
  alias Sixnet.Import.Gentility.Tables
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Prefix

  @enforce_keys [:source, :columns, :accounts, :people]
  defstruct [
    :source,
    :columns,
    :accounts,
    :people,
    :renumbered,
    dropped: %{},
    counts: %{},
    problems: MapSet.new()
  ]

  @type row :: %{String.t() => term()}

  @type t :: %__MODULE__{
          source: Source.t(),
          columns: %{String.t() => [{String.t(), String.t()}]},
          accounts: Accounts.t(),
          people: %{String.t() => String.t()},
          renumbered: {pos_integer(), pos_integer()} | nil,
          dropped: %{String.t() => MapSet.t()},
          counts: %{String.t() => %{read: non_neg_integer(), kept: non_neg_integer()}},
          problems: MapSet.t(String.t())
        }

  @doc "Reads the accounts and the tables' columns, and leaves out what `options` says to."
  @spec open(Source.t(), %{tenant_id: binary(), include_platform_gateway: boolean()}) ::
          {:ok, t()} | {:error, [String.t()]}
  def open(%Source{} = source, options) do
    with {:ok, columns} <- Tables.columns(source) do
      all = Accounts.load(source)
      platform = Ecto.UUID.dump!(Network.platform_id())

      out =
        if options.include_platform_gateway, do: MapSet.new(), else: MapSet.new([platform])

      {subjects, gone} = Enum.split_with(all.subjects, &(&1.organization_id not in out))

      kept = %{
        all
        | networks:
            for(n <- all.networks, n.id not in out, do: owned(n, n.id, platform, options)),
          subjects: for(s <- subjects, do: owned(s, s.organization_id, platform, options)),
          memberships: Enum.reject(all.memberships, &(&1.organization_id in out))
      }

      {:ok,
       %__MODULE__{
         source: source,
         columns: columns,
         accounts: kept,
         people: all.people,
         dropped: %{"networks" => out, "subjects" => MapSet.new(gone, & &1.id)},
         problems: MapSet.new(all.problems ++ platform_problems(all.networks, platform, options))
       }}
    end
  end

  # The platform's own network and what is in it belong to no client.
  defp owned(record, platform, platform, _options), do: %{record | tenant_id: nil}
  defp owned(record, _network, _platform, options), do: %{record | tenant_id: options.tenant_id}

  defp platform_problems(networks, platform, %{include_platform_gateway: true}) do
    if Enum.any?(networks, &(&1.id == platform)),
      do: [],
      else: ["the source has no platform organization; import without the platform's gateway"]
  end

  # The seeded row keeps its own name, so nobody else may have it.
  defp platform_problems(networks, platform, _options) do
    if Enum.any?(networks, &(&1.id != platform and &1.slug == "sixnet")),
      do: ["an organization has the slug of this service's platform network, sixnet"],
      else: []
  end

  @doc """
  Folds over a table's rows in batches, as they are to be here. A value that is
  encrypted comes as `{:secret, plaintext}`, which is not to be shown.
  """
  @spec reduce(t(), Tables.t(), acc, ([row()], acc -> acc)) :: {acc, t()} when acc: var
  def reduce(%__MODULE__{} = rows, table, acc, fun) do
    rows = before(rows, table.name)
    columns = Map.fetch!(rows.columns, table.name)
    names = Enum.map(columns, &elem(&1, 0))
    texts = for {name, type} <- columns, text?(type), name not in table.free_text, do: name

    sql = [
      ["SELECT ", Enum.map_intersperse(names, ", ", &quoted/1)],
      [" FROM public.", quoted(table.name)],
      [" ORDER BY ", Enum.map_intersperse(table.key, ", ", &quoted/1)]
    ]

    start = put_in(rows.counts[table.name], %{read: 0, kept: 0})

    Source.reduce(rows.source, sql, {acc, start}, fn batch, {acc, rows} ->
      {kept, rows} =
        Enum.flat_map_reduce(batch, rows, fn values, rows ->
          names |> Enum.zip(values) |> Map.new() |> prepare(table, texts, rows)
        end)

      counts = rows.counts[table.name]
      counts = %{read: counts.read + length(batch), kept: counts.kept + length(kept)}
      {if(kept == [], do: acc, else: fun.(kept, acc)), put_in(rows.counts[table.name], counts)}
    end)
  end

  defp text?(type), do: type =~ ~r/\A(text|character varying|jsonb)/

  @doc false
  def quoted(name), do: [?", name, ?"]

  # The head asks for what came after a number it keeps, so the highest number
  # handed out has to stay the highest. If that one is on a node left behind,
  # the newest change that is kept takes it: the head reads one World again.
  defp before(%__MODULE__{} = rows, "overlay_changes") do
    out = rows.dropped |> Map.get("nodes", MapSet.new()) |> MapSet.to_list()

    [[highest, kept, read]] =
      Source.rows(
        rows.source,
        """
        SELECT (SELECT max(seq) FROM public.overlay_changes),
               (SELECT max(seq) FROM public.overlay_changes WHERE NOT node_id = ANY($1)),
               (SELECT max(acked_seq) FROM public.overlay_head_cursors)
        """,
        [out]
      )

    rows = if kept && kept != highest, do: %{rows | renumbered: {kept, highest}}, else: rows

    if (read || 0) > ((kept && highest) || 0),
      do:
        problem(rows, "overlay_head_cursors is ahead of the newest change the import would keep"),
      else: rows
  end

  defp before(rows, _table), do: rows

  defp prepare(row, table, texts, rows) do
    case refer(row, table.refs, rows.dropped) do
      :drop ->
        {[], update_in(rows.dropped[table.name], &MapSet.put(&1 || MapSet.new(), row["id"]))}

      row ->
        rows = rows |> check_enums(table, row) |> check_texts(table, texts, row)

        {row, rows} =
          row
          |> renumber(table, rows)
          |> rehome(table)
          |> scrub(table, rows)
          |> open_secrets(table, rows)

        {[row], rows}
    end
  end

  defp refer(row, refs, dropped) do
    Enum.reduce_while(refs, row, fn {column, parent, action}, row ->
      out = Map.get(dropped, parent)

      cond do
        is_nil(row[column]) or is_nil(out) or row[column] not in out -> {:cont, row}
        action == :drop -> {:halt, :drop}
        action == :nilify -> {:cont, %{row | column => nil}}
      end
    end)
  end

  defp check_enums(rows, table, row) do
    Enum.reduce(table.enums, rows, fn {column, known}, rows ->
      value = row[column]

      if is_nil(value) or value in known,
        do: rows,
        else:
          problem(
            rows,
            "#{table.name}.#{column} has a value this service does not know: " <>
              inspect(Scrub.redact(value))
          )
    end)
  end

  # The actor is rewritten, so what it held does not matter here.
  defp check_texts(rows, table, texts, row) do
    texts
    |> Enum.reject(&(table.ledger and &1 == "actor_principal"))
    |> Enum.filter(&Scrub.address?(row[&1]))
    |> Enum.reduce(rows, &problem(&2, "#{table.name}.#{&1} holds an email address"))
  end

  defp renumber(row, %{name: "overlay_changes"}, %{renumbered: {kept, highest}}) do
    if row["seq"] == kept, do: %{row | "seq" => highest}, else: row
  end

  defp renumber(row, _table, _rows), do: row

  # Gentility numbers the /64s it gave its organizations; here each is the
  # first /80 of its /64 (`Sixnet.Overlay.Prefix.legacy/1`), and the slot
  # says so. `Sixnet.Import.Gentility.Accounts` reads the prefix the same way.
  defp rehome(%{"index" => index} = row, %{name: "overlay_prefixes"}),
    do: %{row | "index" => Prefix.legacy_index(index)}

  defp rehome(row, _table), do: row

  defp scrub(row, table, rows) do
    row = Enum.reduce(table.free_text, row, &Map.update!(&2, &1, fn v -> Scrub.redact(v) end))

    if table.ledger do
      %{"actor_kind" => kind, "actor_subject_id" => id, "actor_principal" => stored} = row
      %{row | "actor_principal" => Scrub.actor(stored, kind, id, rows.people)}
    else
      row
    end
  end

  defp open_secrets(row, table, rows) do
    Enum.reduce(table.secrets, {row, rows}, fn column, {row, rows} ->
      case Source.decrypt(rows.source, row[column]) do
        {:ok, plaintext} ->
          {%{row | column => {:secret, plaintext}}, rows}

        :error ->
          {row, problem(rows, "SOURCE_CLOAK_KEY does not open #{table.name}.#{column}")}
      end
    end)
  end

  defp problem(rows, said), do: %{rows | problems: MapSet.put(rows.problems, said)}
end
