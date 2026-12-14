defmodule Sixnet.Overlay.DerpRevocationsTest do
  # Not async. A sandboxed test is one transaction, so it holds every
  # advisory lock it takes until it ends. A test here closes a key by rotation,
  # taking `overlay:derp_revocations`, and then revokes, taking `overlay:render`.
  # Production never takes them in that order. An async test that revokes a
  # keyed node takes them the other way round, and the two can deadlock.
  use Sixnet.DataCase, async: false

  import Sixnet.AccountsFixtures
  import Sixnet.OverlayFixtures

  alias Sixnet.Ledger
  alias Sixnet.Overlay
  alias Sixnet.Overlay.DerpRevocation
  alias Sixnet.Overlay.DerpRevocations
  alias Sixnet.Overlay.NodeEvent
  alias Sixnet.Overlay.NodeKey
  alias Sixnet.Overlay.Nodes

  setup do
    stub_head!()
    %{scope: workos_user_org_scope_fixture()}
  end

  defp node_key, do: "nodekey:" <> Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)

  defp enrolled(scope) do
    key = node_key()

    {:ok, node} =
      Overlay.enroll_node(scope, %{
        name: "n-#{System.unique_integer([:positive])}",
        user_id: scope.id,
        head_node_id: "hn-#{System.unique_integer([:positive])}",
        node_key: key
      })

    {node, key}
  end

  defp microseconds(%DateTime{} = at), do: DateTime.to_unix(at, :microsecond)

  describe "the projection (P4, P5)" do
    test "a rotated-away key gets a revocation that covers every lease for it", %{scope: scope} do
      {node, old} = enrolled(scope)
      new = node_key()

      {:ok, _node} = Nodes.rotate_key(scope, node, old, new)

      interval = Repo.get_by!(NodeKey, node_key: old)
      revocation = Repo.get_by!(DerpRevocation, node_key: old)

      assert revocation.reason == "key_rotated"
      assert revocation.node_id == node.id
      assert revocation.revoked_at == interval.active_until
      assert revocation.policy_revision == microseconds(interval.active_until)
      # Every lease for `old` carries its interval's `active_from`.
      assert revocation.policy_revision >= microseconds(interval.active_from)

      assert Repo.get_by(DerpRevocation, node_key: new) == nil
    end

    test "revoking a node gives every key it held a row, written with the revoke",
         %{scope: scope} do
      {node, first} = enrolled(scope)
      second = node_key()
      {:ok, node} = Nodes.rotate_key(scope, node, first, second)

      {:ok, _node} = Nodes.revoke(scope, node, "test")

      assert [
               %{node_key: ^first, reason: "key_rotated"},
               %{node_key: ^second, reason: "node_revoked"}
             ] =
               Repo.all(from(r in DerpRevocation, where: r.node_id == ^node.id, order_by: r.seq))
    end

    test "an append that closes nothing leaves the rows and their seq alone", %{scope: scope} do
      {node, old} = enrolled(scope)
      {:ok, node} = Nodes.rotate_key(scope, node, old, node_key())
      before = Repo.get_by!(DerpRevocation, node_key: old)

      {:ok, _node} = Nodes.rename(scope, node, "renamed")

      assert Repo.get_by!(DerpRevocation, node_key: old) == before
    end
  end

  describe "next/2 and the window (P10, R2)" do
    test "serves a live row, steps over old ones, and refuses a cursor it does not hold",
         %{scope: scope} do
      {node, old} = enrolled(scope)
      {:ok, _node} = Nodes.rotate_key(scope, node, old, node_key())
      live = Repo.get_by!(DerpRevocation, node_key: old)
      now = DateTime.utc_now()

      assert {:ok, %DerpRevocation{node_key: ^old}} = DerpRevocations.next(live.seq - 1, now)

      later = DateTime.add(live.revoked_at, DerpRevocations.window_ms() + 1, :millisecond)
      assert {:step, stepped} = DerpRevocations.next(live.seq - 1, later)
      assert stepped == live.seq

      assert {:error, :cursor_not_held} = DerpRevocations.next(live.seq + 1, now)
    end

    test "await/3 wakes on a commit and answers it", %{scope: scope} do
      {node, old} = enrolled(scope)
      cursor = Repo.one(from(r in DerpRevocation, select: coalesce(max(r.seq), 0)))

      # Subscribed before its first read, so the commit wakes it whichever
      # comes first.
      waiter = Task.async(fn -> DerpRevocations.await(cursor, 10_000) end)
      {:ok, _node} = Nodes.rotate_key(scope, node, old, node_key())

      assert {:ok, %DerpRevocation{node_key: ^old}} = Task.await(waiter, 5_000)
    end

    test "await/3 times out with its cursor" do
      cursor = Repo.one(from(r in DerpRevocation, select: coalesce(max(r.seq), 0)))
      assert {:timeout, ^cursor} = DerpRevocations.await(cursor, 50)
    end
  end

  describe "the reconcile page (P9)" do
    test "pages are bounded and serve only live rows; an empty page ends the pass" do
      cursor = Repo.one(from(r in DerpRevocation, select: coalesce(max(r.seq), 0)))
      now = DateTime.utc_now()
      old = DateTime.add(now, -DerpRevocations.window_ms() - 1_000, :millisecond)

      # Two live rows in three, so the live ones fill more than one page.
      rows =
        for n <- 1..(DerpRevocations.reconcile_page() * 2) do
          at = if rem(n, 3) == 0, do: old, else: now

          Repo.insert!(%DerpRevocation{
            node_key: node_key(),
            node_id: Ecto.UUID.generate(),
            policy_revision: microseconds(at),
            revoked_at: at,
            reason: "key_rotated"
          })
        end

      live = rows |> Enum.filter(&(&1.revoked_at == now)) |> Enum.map(& &1.seq)
      assert length(live) > DerpRevocations.reconcile_page()

      pages = walk(cursor, now)

      assert length(pages) == 2
      assert Enum.all?(pages, &(length(&1) <= DerpRevocations.reconcile_page()))
      assert pages |> List.flatten() |> Enum.map(& &1.seq) == live
    end

    test "a pass with nothing live is one empty page" do
      cursor = Repo.one(from(r in DerpRevocation, select: coalesce(max(r.seq), 0)))
      assert DerpRevocations.page(cursor, DateTime.utc_now()) == {:ok, [], nil}
    end
  end

  # Follows the pass as DERPEX does: a page with records carries the cursor
  # after them, and the pass ends at the first empty page.
  defp walk(cursor, now) do
    case DerpRevocations.page(cursor, now) do
      {:ok, [], nil} ->
        []

      {:ok, rows, next} ->
        assert next == List.last(rows).seq
        [rows | walk(next, now)]
    end
  end

  describe "a rebuild (P12, R2)" do
    test "refills the same rows with higher seq", %{scope: scope} do
      {node, old} = enrolled(scope)
      {:ok, _node} = Nodes.rotate_key(scope, node, old, node_key())
      before = Repo.get_by!(DerpRevocation, node_key: old)

      Repo.delete_all(from(r in DerpRevocation, where: r.node_id == ^node.id))
      assert {:ok, _} = Ledger.rebuild(NodeEvent.ledger_spec(), node.id)

      after_rebuild = Repo.get_by!(DerpRevocation, node_key: old)

      assert Map.take(after_rebuild, [:node_key, :node_id, :policy_revision, :revoked_at, :reason]) ==
               Map.take(before, [:node_key, :node_id, :policy_revision, :revoked_at, :reason])

      assert after_rebuild.seq > before.seq
    end

    test "after a thousand old rows, a new revocation reaches a waiting stream within five seconds",
         %{scope: scope} do
      cursor = Repo.one(from(r in DerpRevocation, select: coalesce(max(r.seq), 0)))
      old = DateTime.add(DateTime.utc_now(), -:timer.hours(24), :millisecond)

      Repo.insert_all(
        DerpRevocation,
        for _n <- 1..1_000 do
          %{
            node_key: node_key(),
            node_id: Ecto.UUID.generate(),
            policy_revision: microseconds(old),
            revoked_at: old,
            reason: "node_revoked",
            inserted_at: DateTime.utc_now()
          }
        end
      )

      {node, key} = enrolled(scope)
      started = System.monotonic_time(:millisecond)
      waiter = Task.async(fn -> DerpRevocations.await(cursor, 10_000) end)
      {:ok, _node} = Nodes.rotate_key(scope, node, key, node_key())

      assert {:ok, %DerpRevocation{node_key: ^key}} = Task.await(waiter, 6_000)
      assert System.monotonic_time(:millisecond) - started < 5_000
    end
  end
end
