defmodule Sixnet.GentilitySource do
  @moduledoc """
  A database shaped as Gentility's is, for the import to read.

  `template!/1` runs a test's own setup in the sandbox, with the fixtures and
  the API every other test uses, then writes what that left as Gentility would
  hold it and lets the sandbox roll back. So the thirty tables are filled with
  what the real writers write, and the documents in them by the real renderer.

  What Gentility has that this service does not is put in on the way: addresses
  in `users`, whole principals beside events, an address somebody typed, and
  secrets under another key (`key/0`).

  The thirty tables are made from `priv/repo/network_tables.sql`, which was
  taken from Gentility, with its foreign keys pointed back. Of the six tables
  that own nodes only the columns the import reads are here, and the address.
  """

  alias Cloak.Ciphers.AES.GCM
  alias Ecto.Adapters.SQL.Sandbox
  alias Sixnet.Import.Gentility.Tables
  alias Sixnet.Repo

  @key :binary.copy(<<0x47>>, 32)
  @cipher [tag: "AES.GCM.V1", key: @key]
  @address "ada@example.com"

  @accounts [
    """
    CREATE TABLE organizations (
      id uuid PRIMARY KEY, name varchar(255) NOT NULL, slug varchar(255) NOT NULL,
      overlay_prefix inet, closed_at timestamp, inserted_at timestamp NOT NULL,
      updated_at timestamp NOT NULL)
    """,
    """
    CREATE TABLE users (
      id uuid PRIMARY KEY, email text NOT NULL, first_name varchar(255), last_name varchar(255),
      inserted_at timestamp(0) NOT NULL, updated_at timestamp(0) NOT NULL)
    """,
    """
    CREATE TABLE organization_memberships (
      id uuid PRIMARY KEY, user_id uuid, organization_id uuid, deleted_at timestamp,
      inserted_at timestamp NOT NULL, updated_at timestamp NOT NULL)
    """,
    """
    CREATE TABLE machines (
      id uuid PRIMARY KEY, organization_id uuid NOT NULL, slug varchar(255) NOT NULL,
      deleted_at timestamp, computer_id uuid, inserted_at timestamp NOT NULL,
      updated_at timestamp NOT NULL)
    """,
    """
    CREATE TABLE computers (
      id uuid PRIMARY KEY, owner_user_id uuid, owner_organization_id uuid, owner_looper_id uuid,
      org_machine_id uuid, provider_instance text, purpose varchar(255), status text NOT NULL,
      inserted_at timestamp NOT NULL, updated_at timestamp NOT NULL)
    """,
    """
    CREATE TABLE agent_runs (
      id uuid PRIMARY KEY, organization_id uuid NOT NULL, sprite_name varchar(255),
      inserted_at timestamp NOT NULL, updated_at timestamp NOT NULL)
    """
  ]

  @doc "The address every place that can hold one holds."
  def address, do: @address

  @doc "`SOURCE_CLOAK_KEY`."
  def key, do: Base.encode64(@key)

  @doc "The database the import reads, and the template it is copied from."
  def name, do: Repo.config()[:database] <> "_source"
  def template, do: name() <> "_template"

  @doc "`SOURCE_DATABASE_URL`."
  def url, do: url(Repo.config()[:username], Repo.config()[:password])

  @doc "`SOURCE_DATABASE_URL`, as another role."
  def url(username, password) do
    config = Repo.config()
    "ecto://#{username}:#{password}@#{config[:hostname]}:#{config[:port] || 5432}/#{name()}"
  end

  @doc "A role that may do what `grants` say on the source, with the password `reader`."
  def create_role!(role, grants) do
    drop_role!(role)
    admin!(~s(CREATE ROLE "#{role}" LOGIN PASSWORD 'reader'))
    Enum.each(grants, &query!/1)
  end

  @doc "Drops a role `create_role!/2` made, with the source it has grants on."
  def drop_role!(role) do
    %{rows: held} = admin!("SELECT FROM pg_roles WHERE rolname = '#{role}'")

    if held != [] do
      query!(~s(DROP OWNED BY "#{role}"))
      admin!(~s(DROP ROLE "#{role}"))
    end
  end

  @doc """
  Makes the template from what `build` leaves in the sandbox, and answers what
  `build` answered. Call it in `setup_all`; `drop!/0` undoes it.
  """
  def template!(build) do
    drop!()
    admin!(~s(CREATE DATABASE "#{template()}"))

    with_connection(template(), fn conn ->
      tables!(conn)
      :ok = Sandbox.checkout(Repo, ownership_timeout: :infinity)

      try do
        built = build.()
        accounts!(conn)
        Enum.each(Tables.all(), &copy!(conn, &1))
        built
      after
        Sandbox.checkin(Repo)
      end
    end)
  end

  @doc "A fresh copy of the template, for one test to read and spoil."
  def reset! do
    admin!(~s[DROP DATABASE IF EXISTS "#{name()}" WITH (FORCE)])
    admin!(~s(CREATE DATABASE "#{name()}" TEMPLATE "#{template()}"))
  end

  @doc "Drops both databases."
  def drop! do
    for name <- [name(), template()],
        do: admin!(~s[DROP DATABASE IF EXISTS "#{name}" WITH (FORCE)])

    :ok
  end

  @doc "Statements run on the source, as Gentility could have run them."
  def query!(sql, params \\ []),
    do: with_connection(name(), &Postgrex.query!(&1, sql, params))

  defp admin!(sql), do: with_connection("postgres", &Postgrex.query!(&1, sql, []))

  defp with_connection(database, fun) do
    {:ok, conn} =
      Repo.config()
      |> Keyword.take([:username, :password, :hostname, :port])
      |> Keyword.merge(database: database, pool_size: 1)
      |> Postgrex.start_link()

    try do
      fun.(conn)
    after
      GenServer.stop(conn)
    end
  end

  # ── The schema ────────────────────────────────────────────────────────────

  defp tables!(conn) do
    Enum.each(["CREATE EXTENSION btree_gist" | @accounts], &Postgrex.query!(conn, &1, []))

    :sixnet
    |> :code.priv_dir()
    |> Path.join("repo/network_tables.sql")
    |> File.read!()
    |> String.replace("sixnet_append_only", "gentility_append_only")
    |> String.replace("REFERENCES public.networks(", "REFERENCES public.organizations(")
    |> String.replace(
      "(machine_id) REFERENCES public.subjects(",
      "(machine_id) REFERENCES public.machines("
    )
    |> String.replace(
      "(user_id) REFERENCES public.subjects(",
      "(user_id) REFERENCES public.users("
    )
    |> String.replace(
      "(case_runtime_id) REFERENCES public.subjects(",
      "(case_runtime_id) REFERENCES public.agent_runs("
    )
    |> String.split(~r/;\n\n/, trim: true)
    |> Enum.each(&Postgrex.query!(conn, &1, []))
  end

  # ── The records ───────────────────────────────────────────────────────────

  defp accounts!(conn) do
    for row <- rows("SELECT * FROM networks") do
      insert!(
        conn,
        "organizations",
        Map.take(row, ~w(id name slug overlay_prefix closed_at inserted_at updated_at))
      )
    end

    for row <- rows("SELECT * FROM subjects ORDER BY kind, id") do
      times = Map.take(row, ~w(id inserted_at updated_at))
      subject!(conn, row, times)
    end

    for row <- rows("SELECT * FROM memberships") do
      {ended_at, row} = Map.pop!(row, "ended_at")
      insert!(conn, "organization_memberships", Map.put(row, "deleted_at", ended_at))
    end
  end

  defp subject!(conn, %{"kind" => "user"} = row, times) do
    names = %{"email" => @address, "first_name" => row["label"], "last_name" => "Lovelace"}
    insert!(conn, "users", Map.merge(times, names))
  end

  defp subject!(conn, %{"kind" => "machine"} = row, times) do
    insert!(
      conn,
      "machines",
      Map.merge(times, %{
        "slug" => row["label"],
        "organization_id" => row["organization_id"],
        "deleted_at" => row["removed_at"],
        "computer_id" => row["computer_id"]
      })
    )
  end

  defp subject!(conn, %{"kind" => "computer"} = row, times) do
    [%{"id" => machine} | _rest] =
      rows("SELECT id FROM subjects WHERE computer_id = $1", [row["id"]])

    insert!(
      conn,
      "computers",
      Map.merge(times, %{
        "owner_organization_id" => row["organization_id"],
        "org_machine_id" => machine,
        "provider_instance" => row["runner"],
        "purpose" => row["purpose"],
        "status" => if(row["removed_at"], do: "retired", else: "running")
      })
    )
  end

  defp subject!(conn, %{"kind" => "runtime"} = row, times) do
    insert!(
      conn,
      "agent_runs",
      Map.merge(times, %{
        "organization_id" => row["organization_id"],
        "sprite_name" => row["label"]
      })
    )
  end

  # Gentility has no claims, and so no gaps in a stream where they were.
  defp copy!(conn, %{name: "node_events"} = table) do
    ~s[SELECT * FROM node_events WHERE kind NOT IN ('claimed', 'claim_ended') ORDER BY node_id, seq]
    |> rows()
    |> Enum.chunk_by(& &1["node_id"])
    |> Enum.each(fn stream ->
      for {row, seq} <- Enum.with_index(stream, 1),
          do: insert!(conn, "node_events", spoil(%{row | "seq" => seq}, table))
    end)
  end

  # Gentility has no org-scoped node tags, so skip `tags_set` grant events.
  defp copy!(conn, %{name: "node_grant_events"} = table) do
    ~s[SELECT * FROM node_grant_events WHERE kind <> 'tags_set' ORDER BY node_grant_id, seq]
    |> rows()
    |> Enum.chunk_by(& &1["node_grant_id"])
    |> Enum.each(fn stream ->
      for {row, seq} <- Enum.with_index(stream, 1),
          do: insert!(conn, "node_grant_events", spoil(%{row | "seq" => seq}, table))
    end)
  end

  defp copy!(conn, table) do
    for row <- rows("SELECT * FROM #{table.name} ORDER BY #{Enum.join(table.key, ", ")}"),
        do: insert!(conn, table.name, row |> Map.drop(table.added_columns) |> spoil(table))
  end

  defp spoil(row, table) do
    row = Enum.reduce(table.secrets, row, &Map.update!(&2, &1, fn sealed -> reseal(sealed) end))

    cond do
      table.ledger -> principal(row)
      table.name == "enrollments" -> %{row | "machine_label" => "#{@address}'s laptop"}
      true -> row
    end
  end

  defp reseal(sealed) do
    {:ok, sealed} = sealed |> Sixnet.Vault.decrypt!() |> GCM.encrypt(@cipher)
    sealed
  end

  defp principal(row) do
    payload =
      case row["payload"] do
        %{"reason" => reason} = payload when is_binary(reason) ->
          %{payload | "reason" => "#{reason}, for #{@address}"}

        payload ->
          payload
      end

    stored = %{
      "correlation_id" => "corr-1",
      "principal" => %{
        "kind" => row["actor_kind"],
        "user_id" => if(row["actor_kind"] == "user", do: row["actor_subject_id"]),
        "impersonation_chain" => [%{"kind" => "admin", "subject_id" => @address}],
        "external" => %{"provider" => "github", "login" => @address}
      }
    }

    %{row | "payload" => payload, "actor_principal" => stored}
  end

  defp rows(sql, params \\ []) do
    %{columns: columns, rows: rows} = Repo.query!(sql, params)
    Enum.map(rows, &(columns |> Enum.zip(&1) |> Map.new()))
  end

  defp insert!(conn, table, row) do
    {columns, values} = Enum.unzip(row)
    places = Enum.map_join(1..length(columns), ", ", &"$#{&1}")
    names = Enum.map_join(columns, ", ", &~s("#{&1}"))
    Postgrex.query!(conn, "INSERT INTO #{table} (#{names}) VALUES (#{places})", values)
  end
end
