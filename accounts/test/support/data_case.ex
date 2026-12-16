defmodule SixnetAccounts.DataCase do
  @moduledoc """
  For tests that use the database. Each runs in a transaction that is undone.

  `@moduletag :unboxed` is for tests of what happens when two things really
  happen at once. They commit, each process on its own connection, and every
  table is emptied afterwards. They cannot be `async`.
  """

  use ExUnit.CaseTemplate

  alias Ecto.Adapters.SQL.Sandbox
  alias SixnetAccounts.Repo

  using do
    quote do
      import Ecto.Query
      import SixnetAccounts.DataCase
      import SixnetAccounts.Fixtures

      alias SixnetAccounts.ControlStub
      alias SixnetAccounts.Repo
    end
  end

  setup tags do
    setup_database(tags)
  end

  def setup_database(%{unboxed: true} = tags) do
    if tags[:async], do: raise("an unboxed test cannot be async")
    Sandbox.mode(Repo, :auto)

    on_exit(fn ->
      empty_tables()
      Sandbox.mode(Repo, :manual)
    end)

    :ok
  end

  def setup_database(tags) do
    pid = Sandbox.start_owner!(Repo, shared: not tags[:async])
    on_exit(fn -> Sandbox.stop_owner(pid) end)
    :ok
  end

  defp empty_tables do
    %{rows: rows} =
      Repo.query!("""
      SELECT format('%I', tablename) FROM pg_tables
      WHERE schemaname = 'public' AND tablename <> 'schema_migrations'
      """)

    Repo.query!("TRUNCATE #{Enum.map_join(rows, ", ", &hd/1)} CASCADE")
  end

  @doc "Runs `fun` in `count` processes that start together, and returns what each answered."
  def at_once(count, fun) do
    parent = self()

    tasks =
      for n <- 1..count do
        Task.async(fn ->
          send(parent, {:ready, self()})
          receive do: (:go -> fun.(n))
        end)
      end

    for %{pid: pid} <- tasks, do: assert_receive({:ready, ^pid})
    for %{pid: pid} <- tasks, do: send(pid, :go)
    Task.await_many(tasks, 30_000)
  end

  @doc "Moves a row's times, as if it had been written `seconds` earlier."
  def age(%schema{} = row, fields, seconds) do
    import Ecto.Query
    [key] = schema.__schema__(:primary_key)
    row = Repo.get!(schema, Map.fetch!(row, key))

    changes =
      for field <- fields, at = Map.fetch!(row, field), do: {field, DateTime.add(at, -seconds)}

    Repo.update_all(from(r in schema, where: field(r, ^key) == ^Map.fetch!(row, key)),
      set: changes
    )

    Repo.get!(schema, Map.fetch!(row, key))
  end
end
