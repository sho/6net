defmodule Sixnet.CommittedRows do
  @moduledoc """
  Fails a test run that leaves committed rows behind.

  A row a test commits outside the sandbox stays in the test database after
  the run. CI starts each run on a fresh database and never notices; a local
  database keeps every leftover, and they break later runs in tests that
  never wrote them. Leftover `overlay_prefixes` slots past 255 break
  `Sixnet.MCP.Tools.NetCheckTest`, and a leftover system organization
  breaks the tests that expect none.

  `guard_suite/0` counts the rows in every table before the first test, once
  `test/test_helper.exs` has committed its seeds, and again after the last.
  If any count changed, it names the tables and makes `mix test` exit 1.
  `Sixnet.Unboxed` is how an unboxed test cleans up after itself.

  The counts are of the whole database, so a second `mix test` writing to the
  same database at the same time trips the guard as well.
  """

  alias Ecto.Adapters.SQL.Sandbox
  alias Sixnet.Repo

  @spec guard_suite() :: :ok
  def guard_suite do
    before = counts()

    ExUnit.after_suite(fn _results ->
      case changed(before, counts()) do
        [] ->
          :ok

        changed ->
          IO.puts(:stderr, report(changed))
          System.at_exit(fn _status -> exit({:shutdown, 1}) end)
      end
    end)
  end

  defp counts do
    Sandbox.unboxed_run(Repo, fn ->
      %{rows: selects} =
        Repo.query!("""
        SELECT format('SELECT %L, count(*) FROM %I.%I', schemaname || '.' || tablename, schemaname, tablename)
        FROM pg_tables
        WHERE schemaname NOT IN ('pg_catalog', 'information_schema')
        """)

      Map.new(Repo.query!(Enum.map_join(selects, " UNION ALL ", &hd/1)).rows, &List.to_tuple/1)
    end)
  end

  defp changed(before, now) do
    for {table, count} <- now, count != Map.get(before, table, 0) do
      {table, Map.get(before, table, 0), count}
    end
    |> Enum.sort()
  end

  defp report(changed) do
    lines = Enum.map_join(changed, "\n", fn {table, was, is} -> "  #{table}: #{was} -> #{is}" end)

    """

    The suite left committed rows in the test database:
    #{lines}
    A test wrote them outside the sandbox and did not delete them. An unboxed
    test calls `Sixnet.Unboxed.discard_commits_on_exit/0` first in its setup.
    """
  end
end
