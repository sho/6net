defmodule Sixnet.IdempotencyConcurrencyTest do
  @moduledoc "One key, sent twice, on two real connections."

  use ExUnit.Case, async: false

  import Ecto.Query

  alias Ecto.Adapters.SQL.Sandbox
  alias Sixnet.Idempotency
  alias Sixnet.Idempotency.Key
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

  for mode <- [:atomic, :claimed, :recorded] do
    test "the second is told the first is still running, then given its answer: #{mode}", ctx do
      %{tenant: tenant} = ctx
      mode = unquote(mode)
      test = self()

      first =
        Task.async(fn ->
          unboxed(fn ->
            answers(tenant, mode, fn ->
              send(test, :running)
              receive do: (:finish -> {:ok, {200, "first"}})
            end)
          end)
        end)

      assert_receive :running, 5_000

      second = fn ->
        unboxed(fn -> answers(tenant, mode, fn -> flunk("ran twice") end) end)
      end

      assert {:error, :in_progress} = second.()
      send(first.pid, :finish)
      assert {:ok, {200, "first"}} = Task.await(first)
      assert {:replayed, {200, "first"}} = second.()
    end
  end

  defp answers(tenant, :recorded, fun),
    do: Idempotency.run(tenant, "k", "f", :recorded, fn _record -> fun.() end)

  defp answers(tenant, mode, fun), do: Idempotency.run(tenant, "k", "f", mode, fun)

  # The second has read a claim that is stale, and has not taken it over yet.
  describe "a first call that finishes as its stale claim is being taken over" do
    test "is not run again where it took effect", %{tenant: tenant} do
      second = taking_over_a_stale_claim(tenant, fn -> flunk("ran twice") end)

      unboxed(fn ->
        {1, _rows} =
          Repo.update_all(claim(tenant), set: [response_status: 200, response_body: "first"])
      end)

      assert {:replayed, {200, "first"}} = go_on(second)
    end

    test "is run where it was refused", %{tenant: tenant} do
      second = taking_over_a_stale_claim(tenant, fn -> {:ok, {200, "second"}} end)
      unboxed(fn -> {1, _rows} = Repo.delete_all(claim(tenant)) end)
      assert {:ok, {200, "second"}} = go_on(second)
    end
  end

  defp claim(tenant), do: from(k in Key, where: k.tenant_id == ^tenant.id)

  defp taking_over_a_stale_claim(tenant, fun) do
    test = self()
    handler = {__MODULE__, make_ref()}

    unboxed(fn ->
      Repo.insert!(%Key{
        tenant_id: tenant.id,
        key: "k",
        fingerprint: "f",
        claimed_at: DateTime.add(DateTime.utc_now(), -301)
      })
    end)

    :ok =
      :telemetry.attach(
        handler,
        [:sixnet, :repo, :query],
        fn _event, _measured, %{source: source}, _config ->
          if source == "idempotency_keys" and Process.get(handler) == :armed do
            Process.put(handler, :spent)
            send(test, {:read, self()})
            receive do: (:go_on -> :ok)
          end
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    second =
      Task.async(fn ->
        Process.put(handler, :armed)
        unboxed(fn -> Idempotency.run(tenant, "k", "f", :claimed, fun) end)
      end)

    pid = second.pid
    assert_receive {:read, ^pid}, 5_000
    second
  end

  defp go_on(second) do
    send(second.pid, :go_on)
    Task.await(second)
  end
end
