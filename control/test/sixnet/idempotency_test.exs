defmodule Sixnet.IdempotencyTest do
  use Sixnet.DataCase, async: true

  alias Sixnet.Idempotency
  alias Sixnet.Idempotency.Key
  alias Sixnet.Idempotency.PruneWorker
  alias Sixnet.Repo
  alias Sixnet.Tenants

  setup do
    {:ok, tenant, _credential} = Tenants.create("tenant-#{System.unique_integer([:positive])}")
    %{tenant: tenant}
  end

  defp age(key, seconds) do
    at = DateTime.add(DateTime.utc_now(), -seconds)
    Repo.update_all(from(k in Key, where: k.key == ^key), set: [claimed_at: at, inserted_at: at])
  end

  test "an atomic call that dies leaves nothing, so its retry runs", %{tenant: tenant} do
    assert_raise RuntimeError, fn ->
      Idempotency.run(tenant, "k", "f", :atomic, fn -> raise "died" end)
    end

    assert {:ok, {200, "ran"}} =
             Idempotency.run(tenant, "k", "f", :atomic, fn -> {:ok, {200, "ran"}} end)

    assert {:replayed, {200, "ran"}} =
             Idempotency.run(tenant, "k", "f", :atomic, fn -> flunk("ran twice") end)
  end

  test "a refused atomic call takes back what it wrote", %{tenant: tenant} do
    assert {:ok, {409, "no"}} =
             Idempotency.run(tenant, "k", "f", :atomic, fn ->
               {:ok, _tenant, _credential} = Tenants.create("written-by-a-refused-call")
               {:error, {409, "no"}}
             end)

    refute Repo.get_by(Tenants.Tenant, name: "written-by-a-refused-call")
    refute Repo.get_by(Key, key: "k")
  end

  test "a claimed call runs outside a transaction of ours and can be retried once stale", ctx do
    %{tenant: tenant} = ctx

    assert_raise RuntimeError, fn ->
      Idempotency.run(tenant, "k", "f", :claimed, fn -> raise "died" end)
    end

    # It may have taken effect, so it is not run again at once.
    never = fn -> flunk("ran") end
    assert {:error, :in_progress} = Idempotency.run(tenant, "k", "f", :claimed, never)
    assert {:error, :key_reused} = Idempotency.run(tenant, "k", "g", :claimed, never)

    age("k", 301)

    assert {:ok, {201, "ran"}} =
             Idempotency.run(tenant, "k", "f", :claimed, fn -> {:ok, {201, "ran"}} end)

    assert {:replayed, {201, "ran"}} = Idempotency.run(tenant, "k", "f", :claimed, never)
  end

  test "a call that outlived its claim does not write over the one after it", ctx do
    %{tenant: tenant} = ctx

    Idempotency.run(tenant, "k", "f", :claimed, fn ->
      age("k", 301)

      {:ok, {201, "second"}} =
        Idempotency.run(tenant, "k", "f", :claimed, fn -> {:ok, {201, "second"}} end)

      {:ok, {201, "first"}}
    end)

    assert {:replayed, {201, "second"}} =
             Idempotency.run(tenant, "k", "f", :claimed, fn -> flunk("ran") end)
  end

  test "keys are pruned after a week", %{tenant: tenant} do
    for key <- ["old", "new"],
        do: Idempotency.run(tenant, key, "f", :atomic, fn -> {:ok, {200, "{}"}} end)

    age("old", 7 * 86_400 + 1)
    assert :ok = PruneWorker.perform(%Oban.Job{})
    assert [%Key{key: "new"}] = Repo.all(Key)
  end
end
