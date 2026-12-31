defmodule Sixnet.Overlay.Render.StoreTest do
  @moduledoc """
  The one writer of the three render tables, and the two rules a reader of them
  depends on: a change stream that is commit-ordered and gap-free, and a
  horizon below which a cursor is refused rather than silently short-changed.

  The gap-free claim under real concurrency is
  `Sixnet.Overlay.Render.SeqConcurrencyTest`'s — a sandboxed test shares one
  connection, so every writer here serialises for free and a missing lock would
  still pass. What is asserted here is the numbering, the pairing and the
  horizon.
  """

  use Sixnet.DataCase, async: true

  import Sixnet.OverlayFixtures

  alias Sixnet.Overlay.Change
  alias Sixnet.Overlay.NodeConfigRevision
  alias Sixnet.Overlay.Render.Store
  alias Sixnet.Overlay.WorldRevision

  setup do
    scope = overlay_scope_fixture()
    {laptop, _grant} = user_node_fixture(scope)
    {server, _grant} = machine_node_fixture(scope)
    %{scope: scope, laptop: laptop, server: server}
  end

  describe "writing a World" do
    test "the first render is revision 1, and one change announces it", ctx do
      assert {:ok, {world, change}} = Store.put_world(Repo, ctx.laptop.id, 1, %{"a" => 1})

      assert %WorldRevision{revision: 1, renderer_version: 1, rendered: %{"a" => 1}} = world
      assert world.node_id == ctx.laptop.id

      assert %Change{seq: 1, world_revision: 1} = change
      assert change.node_id == ctx.laptop.id
    end

    test "revisions climb per node while the change seq climbs installation-wide", ctx do
      {:ok, {_world, first}} = Store.put_world(Repo, ctx.laptop.id, 1, %{"n" => 1})
      {:ok, {other, second}} = Store.put_world(Repo, ctx.server.id, 1, %{"n" => 1})
      {:ok, {again, third}} = Store.put_world(Repo, ctx.laptop.id, 1, %{"n" => 2})

      # Each node numbers its own document…
      assert other.revision == 1
      assert again.revision == 2

      # …and every World that moved took the next number in one shared stream.
      assert [first.seq, second.seq, third.seq] == [1, 2, 3]
      assert third.world_revision == 2
    end
  end

  describe "writing a config" do
    test "a config render allocates no change seq", ctx do
      assert {:ok, %NodeConfigRevision{revision: 1}} =
               Store.put_config(Repo, ctx.laptop.id, 1, %{"grants" => []})

      # Reading 3: the change stream is a World cursor. A node long-polls its
      # own config and the head has no interest in it.
      assert Repo.aggregate(Change, :count) == 0
    end

    test "the two counters are independent", ctx do
      {:ok, {world, _change}} = Store.put_world(Repo, ctx.laptop.id, 1, %{})
      {:ok, _config} = Store.put_config(Repo, ctx.laptop.id, 1, %{"v" => 1})
      {:ok, config} = Store.put_config(Repo, ctx.laptop.id, 1, %{"v" => 2})

      assert world.revision == 1
      assert config.revision == 2
    end
  end

  describe "reading the latest" do
    test "latest_world/1 and latest_config/1 answer per node", ctx do
      {:ok, _} = Store.put_world(Repo, ctx.laptop.id, 1, %{"v" => 1})
      {:ok, _} = Store.put_world(Repo, ctx.laptop.id, 1, %{"v" => 2})
      {:ok, _} = Store.put_world(Repo, ctx.server.id, 1, %{"v" => "server"})
      {:ok, _} = Store.put_config(Repo, ctx.laptop.id, 1, %{"c" => 1})

      assert %WorldRevision{revision: 2, rendered: %{"v" => 2}} =
               Store.latest_world(ctx.laptop.id)

      assert %WorldRevision{revision: 1, rendered: %{"v" => "server"}} =
               Store.latest_world(ctx.server.id)

      assert %NodeConfigRevision{revision: 1} = Store.latest_config(ctx.laptop.id)
      assert Store.latest_config(ctx.server.id) == nil
    end

    test "a node nothing has rendered has no latest anything", ctx do
      assert Store.latest_world(ctx.laptop.id) == nil
      assert Store.latest_config(ctx.laptop.id) == nil
    end
  end

  describe "next_seq/1" do
    test "refuses to hand out a number it cannot protect" do
      # `pg_advisory_xact_lock` outside a transaction is released at the end of
      # the statement, so the number would be allocated with nothing serialising
      # the next allocation behind it.
      assert_raise ArgumentError, ~r/inside a transaction/, fn -> Store.next_seq(Repo) end
    end

    test "is one past the highest seq written", ctx do
      {:ok, _} = Store.put_world(Repo, ctx.laptop.id, 1, %{})
      {:ok, _} = Store.put_world(Repo, ctx.server.id, 1, %{})

      assert {:ok, 3} = Repo.transact(fn -> {:ok, Store.next_seq(Repo)} end)
    end
  end

  describe "walking the change stream" do
    test "changes_since/2 returns what is after the cursor, in seq order", ctx do
      for value <- 1..3, do: {:ok, _} = Store.put_world(Repo, ctx.laptop.id, 1, %{"v" => value})

      assert {:ok, changes} = Store.changes_since(0)
      assert Enum.map(changes, & &1.seq) == [1, 2, 3]

      assert {:ok, tail} = Store.changes_since(2)
      assert Enum.map(tail, & &1.seq) == [3]

      assert {:ok, []} = Store.changes_since(3)
    end

    test "changes_since/2 pages", ctx do
      for value <- 1..3, do: {:ok, _} = Store.put_world(Repo, ctx.laptop.id, 1, %{"v" => value})

      assert {:ok, [%Change{seq: 1}, %Change{seq: 2}]} = Store.changes_since(0, limit: 2)
    end

    test "an empty stream is followed from 0 and from nowhere else" do
      assert Store.horizon() == nil
      assert Store.tail() == 0
      assert {:ok, []} = Store.changes_since(0)
      assert Store.changes_since(1) == {:error, {:behind_horizon, nil}}
    end

    test "a cursor past the newest change is refused, with the horizon", ctx do
      for value <- 1..3, do: {:ok, _} = Store.put_world(Repo, ctx.laptop.id, 1, %{"v" => value})

      assert {:ok, []} = Store.changes_since(3)
      assert Store.changes_since(4) == {:error, {:behind_horizon, 1}}
    end

    test "the end of the stream is on it, whatever has been compacted", ctx do
      for node <- [ctx.laptop, ctx.server, ctx.laptop] do
        {:ok, _} = Store.put_world(Repo, node.id, 1, %{"v" => Store.tail()})

        age(Change, 40)
        {:ok, _deleted} = Store.compact_changes(Repo, days_ago(30))

        assert {:ok, []} = Store.changes_since(Store.tail())
      end

      assert Store.tail() == 3

      # With no row left at all, the end is 0 and is on the stream too.
      Repo.delete_all(Change)
      assert {:ok, []} = Store.changes_since(Store.tail())
    end

    test "a cursor below the compaction horizon is refused", ctx do
      for value <- 1..5, do: {:ok, _} = Store.put_world(Repo, ctx.laptop.id, 1, %{"v" => value})

      age(Change, 40)
      # The latest per node survives compaction, so seq 5 stays and 1..4 go.
      # A head at 3 is missing 4; a head at 4 wants 5, which is still here.
      {:ok, 4} = Store.compact_changes(Repo, days_ago(30))

      # The refusal carries the horizon it was measured against, so the caller
      # that has to report it does not go and read it a second time — by which
      # point a compaction could have moved it.
      assert Store.horizon() == 5
      assert Store.changes_since(3) == {:error, {:behind_horizon, 5}}
      assert {:ok, [%Change{seq: 5}]} = Store.changes_since(4)
    end
  end

  describe "retention" do
    test "compaction keeps the latest change per node and raises the horizon", ctx do
      for node <- [ctx.laptop, ctx.server],
          value <- 1..3,
          do: {:ok, _} = Store.put_world(Repo, node.id, 1, %{"v" => value})

      age(Change, 40)

      assert {:ok, 4} = Store.compact_changes(Repo, days_ago(30))

      assert Repo.all(from(change in Change, order_by: change.seq, select: change.seq)) == [3, 6]
    end

    test "compaction leaves a change younger than the cutoff alone", ctx do
      for value <- 1..3, do: {:ok, _} = Store.put_world(Repo, ctx.laptop.id, 1, %{"v" => value})

      assert {:ok, 0} = Store.compact_changes(Repo, days_ago(30))
      assert Repo.aggregate(Change, :count) == 3
    end

    test "pruning keeps the latest revision of each document per node", ctx do
      for value <- 1..3 do
        {:ok, _} = Store.put_world(Repo, ctx.laptop.id, 1, %{"v" => value})
        {:ok, _} = Store.put_config(Repo, ctx.laptop.id, 1, %{"v" => value})
      end

      {:ok, _} = Store.put_world(Repo, ctx.server.id, 1, %{"v" => 1})

      age(WorldRevision, 40)
      age(NodeConfigRevision, 40)

      assert {:ok, %{world_revisions: 2, node_config_revisions: 2}} =
               Store.prune_revisions(Repo, days_ago(30))

      assert %WorldRevision{revision: 3} = Store.latest_world(ctx.laptop.id)
      assert %WorldRevision{revision: 1} = Store.latest_world(ctx.server.id)
      assert %NodeConfigRevision{revision: 3} = Store.latest_config(ctx.laptop.id)
    end

    test "pruning leaves a revision younger than the cutoff alone", ctx do
      for value <- 1..3, do: {:ok, _} = Store.put_world(Repo, ctx.laptop.id, 1, %{"v" => value})

      assert {:ok, %{world_revisions: 0, node_config_revisions: 0}} =
               Store.prune_revisions(Repo, days_ago(30))

      assert Repo.aggregate(WorldRevision, :count) == 3
    end
  end

  # `at` is `now()`, the transaction's clock, so every row a sandboxed test
  # writes carries the same instant. Retention is about age, so the rows are
  # aged rather than the clock moved — which these tables allow, being derived
  # state with no append-only trigger.
  defp age(schema, days) do
    Repo.update_all(schema, set: [at: days_ago(days)])
  end

  defp days_ago(days), do: DateTime.add(DateTime.utc_now(), -days, :day)
end
