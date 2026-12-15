defmodule Sixnet.IdempotencyConcurrencyTest do
  @moduledoc "One key, sent twice at once, on two real connections."

  use ExUnit.Case, async: false

  import Ecto.Query

  alias Ecto.Adapters.SQL.Sandbox
  alias Sixnet.Idempotency
  alias Sixnet.Repo
  alias Sixnet.Tenants
  alias Sixnet.Tenants.Tenant

  setup do
    {:ok, tenant, _credential} =
      unboxed(fn -> Tenants.create("tenant-#{System.unique_integer([:positive])}") end)

    # Its keys go with it.
    on_exit(fn ->
      unboxed(fn -> Repo.delete_all(from(t in Tenant, where: t.id == ^tenant.id)) end)
    end)

    %{tenant: tenant}
  end

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)

  for mode <- [:atomic, :claimed] do
    test "the second is told the first is still running, then given its answer: #{mode}", ctx do
      %{tenant: tenant} = ctx
      mode = unquote(mode)
      test = self()

      first =
        Task.async(fn ->
          unboxed(fn ->
            Idempotency.run(tenant, "k", "f", mode, fn ->
              send(test, :running)
              receive do: (:finish -> {:ok, {200, "first"}})
            end)
          end)
        end)

      assert_receive :running, 5_000

      second = fn ->
        unboxed(fn -> Idempotency.run(tenant, "k", "f", mode, fn -> flunk("ran twice") end) end)
      end

      assert {:error, :in_progress} = second.()
      send(first.pid, :finish)
      assert {:ok, {200, "first"}} = Task.await(first)
      assert {:replayed, {200, "first"}} = second.()
    end
  end
end
