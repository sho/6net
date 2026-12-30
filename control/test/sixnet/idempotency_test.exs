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

  describe "a call that records its answer" do
    test "has it with its change, whatever becomes of it after", %{tenant: tenant} do
      assert_raise RuntimeError, fn ->
        Idempotency.run(tenant, "k", "f", :recorded, fn record ->
          {:ok, :ok} = writes("change", record, {200, "written"})
          raise "died"
        end)
      end

      assert written?("change")

      # At once, and not when its claim is stale.
      assert {:replayed, {200, "written"}} =
               Idempotency.run(tenant, "k", "f", :recorded, fn _record -> flunk("ran twice") end)

      age("k", 301)

      assert {:replayed, {200, "written"}} =
               Idempotency.run(tenant, "k", "f", :recorded, fn _record -> flunk("ran twice") end)
    end

    test "writes nothing once another call has its key", %{tenant: tenant} do
      assert {:ok, {409, "lost"}} =
               Idempotency.run(tenant, "k", "f", :recorded, fn record ->
                 age("k", 301)

                 {:ok, {200, "second"}} =
                   Idempotency.run(tenant, "k", "f", :recorded, fn record ->
                     {:ok, :ok} = writes("second's", record, {200, "second"})
                     {:ok, {200, "second"}}
                   end)

                 assert {:error, :claim_lost} = writes("first's", record, {200, "first"})
                 {:error, {409, "lost"}}
               end)

      assert written?("second's")
      refute written?("first's")

      assert {:replayed, {200, "second"}} =
               Idempotency.run(tenant, "k", "f", :recorded, fn _record -> flunk("ran") end)
    end

    test "records it in a transaction or not at all", %{tenant: tenant} do
      assert_raise ArgumentError, ~r/in the transaction of its change/, fn ->
        Idempotency.run(tenant, "k", "f", :recorded, fn record -> record.({200, "no"}) end)
      end

      refute Repo.get_by(Key, key: "k")
    end

    # However it ends, and for whatever call is sent next.
    test "frees its key at once where it ends before it has", %{tenant: tenant} do
      ends = [
        fn _record -> raise "ended" end,
        fn _record -> exit(:ended) end,
        fn _record -> throw(:ended) end,
        fn record ->
          Repo.transact(fn ->
            :ok = record.({200, "taken back"})
            raise "ended"
          end)
        end
      ]

      for {ended, n} <- Enum.with_index(ends) do
        said =
          try do
            Idempotency.run(tenant, "k", "f#{n}", :recorded, ended)
          catch
            kind, reason -> {kind, reason}
          end

        assert said in [
                 {:error, %RuntimeError{message: "ended"}},
                 {:exit, :ended},
                 {:throw, :ended}
               ]

        refute Repo.get_by(Key, key: "k")
      end

      ran = fn _record -> {:ok, {200, "ran"}} end
      never = fn _record -> flunk("ran twice") end
      assert {:ok, {200, "ran"}} = Idempotency.run(tenant, "k", "f", :recorded, ran)
      assert {:replayed, {200, "ran"}} = Idempotency.run(tenant, "k", "f", :recorded, never)
    end

    # The delete finds no repository to ask, as it finds no database that is down.
    test "says what ended it where its key could not be freed", %{tenant: tenant} do
      repo = Repo.get_dynamic_repo()

      assert_raise RuntimeError, "ended", fn ->
        try do
          Idempotency.run(tenant, "k", "f", :recorded, fn _record ->
            Repo.put_dynamic_repo(:not_there)
            raise "ended"
          end)
        after
          Repo.put_dynamic_repo(repo)
        end
      end

      # In use until its claim is stale, and then run.
      never = fn _record -> flunk("ran") end
      assert {:error, :in_progress} = Idempotency.run(tenant, "k", "f", :recorded, never)

      age("k", 301)
      ran = fn _record -> {:ok, {200, "ran"}} end
      assert {:ok, {200, "ran"}} = Idempotency.run(tenant, "k", "f", :recorded, ran)
    end

    test "leaves its key to another call that has it by then", %{tenant: tenant} do
      assert_raise RuntimeError, "first", fn ->
        Idempotency.run(tenant, "k", "f", :recorded, fn _record ->
          age("k", 301)

          assert_raise RuntimeError, "second", fn ->
            Idempotency.run(tenant, "k", "f", :claimed, fn -> raise "second" end)
          end

          raise "first"
        end)
      end

      assert %Key{response_status: nil} = Repo.get_by!(Key, key: "k")
    end

    test "frees its key where it was refused", %{tenant: tenant} do
      no = fn _record -> {:error, {409, "no"}} end
      assert {:ok, {409, "no"}} = Idempotency.run(tenant, "k", "f", :recorded, no)
      refute Repo.get_by(Key, key: "k")
    end

    # What it wrote is kept, so a call sent again must not write it again.
    test "keeps the answer it has recorded where it is refused after", %{tenant: tenant} do
      assert {:ok, {422, "no"}} =
               Idempotency.run(tenant, "k", "f", :recorded, fn record ->
                 {:ok, :ok} = writes("kept", record, {200, "written"})
                 {:error, {422, "no"}}
               end)

      assert written?("kept")

      again = fn record ->
        {:ok, :ok} = writes("written again", record, {200, "again"})
        {:ok, {200, "again"}}
      end

      assert {:replayed, {200, "written"}} = Idempotency.run(tenant, "k", "f", :recorded, again)
      refute written?("written again")
    end
  end

  # A change that is there or not, and its answer in the same transaction.
  defp writes(name, record, reply) do
    Repo.transact(fn ->
      {:ok, _tenant, _credential} = Tenants.create(name)
      with :ok <- record.(reply), do: {:ok, :ok}
    end)
  end

  defp written?(name), do: Repo.exists?(from(t in Tenants.Tenant, where: t.name == ^name))

  test "keys are pruned after a week", %{tenant: tenant} do
    for key <- ["old", "new"],
        do: Idempotency.run(tenant, key, "f", :atomic, fn -> {:ok, {200, "{}"}} end)

    age("old", 7 * 86_400 + 1)
    assert :ok = PruneWorker.perform(%Oban.Job{})
    assert [%Key{key: "new"}] = Repo.all(Key)
  end
end
