defmodule Sixnet.Events.FeedTest do
  @moduledoc """
  The order the feed is read in, with real commits: a sandboxed test is one
  transaction, and what is tested here is two that overlap.
  """

  use ExUnit.Case, async: false

  import Ecto.Query
  import Sixnet.Unboxed

  alias Ecto.Adapters.SQL.Sandbox
  alias Sixnet.AfterCommit
  alias Sixnet.Api
  alias Sixnet.Events.Event
  alias Sixnet.Events.Feed
  alias Sixnet.Overlay.Network
  alias Sixnet.Repo
  alias Sixnet.Tenants
  alias Sixnet.Tenants.Tenant

  setup do
    discard_commits_on_exit()

    {tenant, network} =
      unboxed(fn ->
        {:ok, tenant, _credential} =
          Tenants.create("tenant-#{System.unique_integer([:positive])}")

        id = UUIDv7.generate()
        attrs = %{"name" => "N", "slug" => "net-#{System.unique_integer([:positive])}"}
        {:ok, :created, network} = Api.put_network(tenant, id, attrs)
        {tenant, network.id}
      end)

    on_exit(fn ->
      unboxed(fn ->
        Repo.delete_all(from(e in Event, where: e.tenant_id == ^tenant.id))
        Repo.delete_all(from(n in Network, where: n.id == ^network))
        Repo.delete_all(from(t in Tenant, where: t.id == ^tenant.id))
      end)
    end)

    %{tenant: tenant, network: network}
  end

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)

  defp record(network, resource) do
    unboxed(fn ->
      {:ok, :ok} = AfterCommit.transact(fn -> {:ok, Feed.record(network, resource, nil)} end)
    end)
  end

  # Writes an event and holds its transaction open until told to commit.
  defp hold(network, resource) do
    test = self()

    task =
      Task.async(fn ->
        unboxed(fn ->
          AfterCommit.transact(fn ->
            :ok = Feed.record(network, resource, nil)
            send(test, :written)
            receive do: (answer -> answer)
          end)
        end)
      end)

    assert_receive :written, 5_000
    task
  end

  defp read(tenant, cursor) do
    {:ok, events} = unboxed(fn -> Feed.read(tenant, cursor, 100) end)
    Enum.map(events, &{&1.position, &1.resource})
  end

  test "an event that commits after a later one was read is still read", ctx do
    slow = hold(ctx.network, "slow")
    record(ctx.network, "quick")

    assert [{1, "quick"}] = read(ctx.tenant, 0)

    send(slow.pid, {:ok, :commit})
    assert {:ok, :commit} = Task.await(slow)

    assert [{2, "slow"}] = read(ctx.tenant, 1)
  end

  test "an event whose change was rolled back is never read", ctx do
    doomed = hold(ctx.network, "doomed")
    send(doomed.pid, {:error, :rolled_back})
    assert {:error, :rolled_back} = Task.await(doomed)

    record(ctx.network, "kept")
    assert [{1, "kept"}] = read(ctx.tenant, 0)
  end

  test "readers at the same time agree, with no gap and no repeat", ctx do
    for n <- 1..20, do: record(ctx.network, "r#{n}")

    reads =
      1..8
      |> Enum.map(fn _reader -> Task.async(fn -> read(ctx.tenant, 0) end) end)
      |> Task.await_many(10_000)

    assert [all] = Enum.uniq(reads)
    assert all == for(n <- 1..20, do: {n, "r#{n}"})
  end

  test "a waiting reader is woken by a commit", ctx do
    waiting =
      Task.async(fn ->
        unboxed(fn ->
          started = System.monotonic_time(:millisecond)
          {:ok, events} = Feed.await(ctx.tenant, 0, 100, 10_000)
          {events, System.monotonic_time(:millisecond) - started}
        end)
      end)

    Process.sleep(100)
    refute Task.yield(waiting, 0)
    record(ctx.network, "woke")

    assert {[%Event{resource: "woke"}], waited} = Task.await(waiting, 12_000)
    assert waited < 5_000
  end
end
