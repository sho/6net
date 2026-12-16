defmodule Sixnet.TenantConcurrencyTest do
  @moduledoc "Two tenants putting one record at once, on real connections."

  use ExUnit.Case, async: false

  import Ecto.Query

  alias Ecto.Adapters.SQL.Sandbox
  alias Sixnet.Api
  alias Sixnet.Overlay.Network
  alias Sixnet.Repo
  alias Sixnet.Subjects.Subject
  alias Sixnet.Tenants
  alias Sixnet.Tenants.Tenant

  setup do
    Sixnet.Unboxed.discard_commits_on_exit()

    tenants =
      for name <- ~w(a b) do
        {:ok, tenant, _credential} =
          unboxed(fn -> Tenants.create("#{name}-#{System.unique_integer([:positive])}") end)

        network =
          unboxed(fn ->
            Repo.insert!(%Network{
              id: UUIDv7.generate(),
              name: name,
              slug: "net-#{System.unique_integer([:positive])}",
              tenant_id: tenant.id
            })
          end)

        %{tenant: tenant, network: network, label: name}
      end

    ids = Enum.map(tenants, & &1.tenant.id)

    on_exit(fn ->
      unboxed(fn ->
        Repo.delete_all(from(s in Subject, where: s.tenant_id in ^ids))
        Repo.delete_all(from(n in Network, where: n.tenant_id in ^ids))
        Repo.delete_all(from(t in Tenant, where: t.id in ^ids))
      end)
    end)

    %{a: hd(tenants), b: List.last(tenants)}
  end

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)

  defp put(:person, who, id), do: Api.put_person(who.tenant, id, %{"label" => who.label})

  defp put(:machine, who, id) do
    attrs = %{"kind" => "machine", "label" => who.label}
    Api.put_subject(who.tenant, who.network.id, id, attrs)
  end

  defp network_of(:person, _who), do: nil
  defp network_of(:machine, who), do: who.network.id

  defp stored(id), do: unboxed(fn -> Repo.get!(Subject, id) end)

  test "a network another tenant is just creating is not overwritten", %{a: a, b: b} do
    id = UUIDv7.generate()
    test = self()

    put = fn who ->
      attrs = %{"name" => who.label, "slug" => "net-#{System.unique_integer([:positive])}"}
      Api.put_network(who.tenant, id, attrs)
    end

    first =
      Task.async(fn ->
        unboxed(fn ->
          Repo.transact(fn ->
            {:ok, :created, network} = put.(a)
            send(test, :written)
            receive do: (:commit -> {:ok, network})
          end)
        end)
      end)

    assert_receive :written, 5_000
    second = Task.async(fn -> unboxed(fn -> put.(b) end) end)
    refute Task.yield(second, 200), "the second write did not wait for the first"

    send(first.pid, :commit)
    assert {:ok, %Network{}} = Task.await(first)
    assert {:error, %Ecto.Changeset{errors: [id: _taken]}} = Task.await(second)

    assert %Network{name: "a", tenant_id: owner} = unboxed(fn -> Repo.get!(Network, id) end)
    assert owner == a.tenant.id
    assert {:error, :not_found} = unboxed(fn -> put.(b) end)
  end

  # The setup gave each tenant one network. Over HTTP, as a client would.
  describe "a tenant one network short of its limit" do
    setup %{a: a} do
      {:ok, tenant, credential} = unboxed(fn -> Tenants.rotate(a.tenant) end)
      {:ok, tenant} = unboxed(fn -> Tenants.set_max_networks(tenant, 2) end)
      %{tenant: tenant, credential: credential}
    end

    defp put_network(ctx, id) do
      body = %{name: "n", slug: "net-#{System.unique_integer([:positive])}"}
      conn = SixnetWeb.ApiHelpers.call(ctx.credential, :put, "/networks/#{id}", body)
      {conn.status, Jason.decode!(conn.resp_body)}
    end

    defp made(tenant) do
      unboxed(fn ->
        Repo.aggregate(from(n in Network, where: n.tenant_id == ^tenant.id), :count)
      end)
    end

    test "waits for the one being made, and is then refused", ctx do
      test = self()

      first =
        Task.async(fn ->
          unboxed(fn ->
            Repo.transact(fn ->
              answer = put_network(ctx, UUIDv7.generate())
              send(test, :written)
              receive do: (:commit -> {:ok, answer})
            end)
          end)
        end)

      assert_receive :written, 5_000
      second = Task.async(fn -> unboxed(fn -> put_network(ctx, UUIDv7.generate()) end) end)
      refute Task.yield(second, 200), "the second network was not held back by the first"

      send(first.pid, :commit)
      assert {:ok, {201, _network}} = Task.await(first)
      assert {409, %{"error" => "network_limit"}} = Task.await(second)
      assert made(ctx.tenant) == 2
    end

    test "makes one of however many are asked for at once", ctx do
      for round <- 1..10 do
        {:ok, _} = unboxed(fn -> Tenants.set_max_networks(ctx.tenant, round + 1) end)

        answers =
          1..4
          |> Enum.map(fn _ ->
            Task.async(fn ->
              unboxed(fn -> receive do: (:go -> put_network(ctx, UUIDv7.generate())) end)
            end)
          end)
          |> tap(fn tasks -> Enum.each(tasks, &send(&1.pid, :go)) end)
          |> Task.await_many()

        assert Enum.sort(Enum.map(answers, &elem(&1, 0))) == [201, 409, 409, 409]
        assert made(ctx.tenant) == round + 1
      end
    end

    test "sent one network twice at once, makes it and answers both", ctx do
      id = UUIDv7.generate()
      slug = "net-#{System.unique_integer([:positive])}"
      test = self()

      put = fn -> Api.put_network(ctx.tenant, id, %{"name" => "n", "slug" => slug}) end

      first =
        Task.async(fn ->
          unboxed(fn ->
            Repo.transact(fn ->
              {:ok, :created, network} = put.()
              send(test, :written)
              receive do: (:commit -> {:ok, network})
            end)
          end)
        end)

      assert_receive :written, 5_000
      second = Task.async(fn -> unboxed(put) end)
      refute Task.yield(second, 200)

      send(first.pid, :commit)
      assert {:ok, %Network{}} = Task.await(first)
      assert {:ok, :updated, %Network{id: ^id}} = Task.await(second)
      assert made(ctx.tenant) == 2
    end
  end

  for kind <- [:person, :machine] do
    # B looks while A's row is written and not yet committed, so B cannot see
    # that the id is taken until its own write meets it.
    test "a #{kind} another tenant is just creating is not overwritten", ctx do
      %{a: a, b: b} = ctx
      kind = unquote(kind)
      id = UUIDv7.generate()
      test = self()

      first =
        Task.async(fn ->
          unboxed(fn ->
            Repo.transact(fn ->
              result = put(kind, a, id)
              send(test, :written)
              receive do: (:commit -> result)
            end)
          end)
        end)

      assert_receive :written, 5_000
      second = Task.async(fn -> unboxed(fn -> put(kind, b, id) end) end)
      refute Task.yield(second, 200), "the second write did not wait for the first"

      send(first.pid, :commit)
      assert {:ok, %Subject{label: "a"}} = Task.await(first)
      assert {:error, :not_found} = Task.await(second)

      assert %Subject{label: "a", tenant_id: owner, organization_id: network} = stored(id)
      assert owner == a.tenant.id
      assert network == network_of(kind, a)
    end

    # Every order the two can meet in, and each tenant meeting itself.
    test "a #{kind} two tenants create at once belongs to one of them", ctx do
      %{a: a, b: b} = ctx
      kind = unquote(kind)

      for _round <- 1..40 do
        id = UUIDv7.generate()

        results =
          [a, b, a, b]
          |> Enum.map(fn who ->
            Task.async(fn ->
              unboxed(fn ->
                receive do: (:go -> {who.label, put(kind, who, id)})
              end)
            end)
          end)
          |> tap(fn tasks -> Enum.each(tasks, &send(&1.pid, :go)) end)
          |> Task.await_many()

        %Subject{label: label, tenant_id: owner} = stored(id)
        winner = Enum.find([a, b], &(&1.tenant.id == owner))
        assert label == winner.label

        for {who, result} <- results do
          if who == label,
            do: assert({:ok, %Subject{label: ^label}} = result),
            else: assert(result == {:error, :not_found})
        end
      end
    end
  end
end
