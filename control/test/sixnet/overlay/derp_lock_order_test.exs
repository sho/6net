defmodule Sixnet.Overlay.DerpLockOrderTest do
  @moduledoc """
  `overlay:derp_revocations` is last in `Sixnet.Overlay`'s lock order, so
  no node's lock may be taken after it in one transaction (the AM's R1 on
  #1324).

  Not async, unlike `Sixnet.Overlay.LockOrderTest`: closing a key takes
  that lock, which is one lock for the whole installation, and a sandboxed
  test holds it to its end. Run beside other tests that close keys and touch
  the platform organization's rows, it deadlocks with them for a reason that
  is the test harness's, not the code's.
  """

  use Sixnet.DataCase, async: false

  import Sixnet.OverlayFixtures

  alias Sixnet.Overlay

  setup do
    stub_head!()
    :ok
  end

  test "a person losing their last membership locks every node before overlay:derp_revocations" do
    # Two nodes, so without the up-front locks the second revoke's node lock
    # would come after the first revoke's projection took
    # `overlay:derp_revocations`, and a rotation of that node from head, which
    # takes the two the other way round, would deadlock with it.
    scope = overlay_scope_fixture()
    first = keyed_user_node(scope)
    second = keyed_user_node(scope)
    platform_scope(scope)

    keys =
      capture_lock_keys(fn ->
        {:ok, _membership} =
          Sixnet.Overlay.end_membership(person_of(scope), network_of(scope))
      end)

    revocations = Enum.find_index(keys, &(&1 == "overlay:derp_revocations"))
    assert revocations, "no key was closed, so the order was never tested"

    for node <- [first, second] do
      node_lock = Enum.find_index(keys, &(&1 == "node_events:" <> node.id))
      assert node_lock && node_lock < revocations, inspect(keys)
    end
  end

  # A person's node that holds a key, so its revocation closes an interval.
  defp keyed_user_node(scope) do
    {:ok, node} =
      Overlay.enroll_node(scope, %{
        name: "node-#{System.unique_integer([:positive])}",
        user_id: scope.id,
        head_node_id: "hn-#{System.unique_integer([:positive])}",
        node_key: "nodekey:" <> Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)
      })

    {:ok, _grant} = Overlay.grant_address(scope, node, network_of(scope))
    node
  end

  # Every advisory lock key this process takes, in the order first taken.
  defp capture_lock_keys(fun) do
    test_pid = self()
    handler_id = {__MODULE__, System.unique_integer([:positive])}

    :telemetry.attach(
      handler_id,
      [:sixnet, :repo, :query],
      fn _event, _measurements, metadata, _config ->
        if self() == test_pid and String.contains?(metadata.query, "pg_advisory_xact_lock"),
          do: send(test_pid, {:lock, metadata.params})
      end,
      nil
    )

    fun.()
    :telemetry.detach(handler_id)
    drain([])
  end

  defp drain(acc) do
    receive do
      {:lock, [key]} -> drain([key | acc])
      {:lock, _params} -> drain(acc)
    after
      0 -> acc |> Enum.reverse() |> Enum.uniq()
    end
  end
end
