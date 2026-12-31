defmodule Sixnet.Overlay.GrantsEnsureTest do
  @moduledoc """
  `Grants.ensure/3` — the concurrency-safe, idempotent grant the (future)
  `GrantWorker` runs.

  Where `grant/3` is a human decision that fails loudly on a duplicate,
  `ensure/3` is an async writer that must be safe to retry and safe to race a
  revoke: a node already granted is a no-op `{:ok, grant}`, a node revoked out
  from under it is `{:error, :obsolete}`, and a node whose grant was
  deactivated while it stayed active has that same grant reactivated. The lock
  discipline — the two org ledgers before the node's own subject lock — is what
  makes the recheck under `node_events` atomic against a concurrent revoke, and
  it is pinned by the lock-order test below.
  """

  use Sixnet.DataCase, async: true

  import Sixnet.OverlayFixtures

  alias Sixnet.Ledger
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Grants.Slot
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeEvent
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeGrantEvent
  alias Sixnet.Overlay.Nodes
  alias Sixnet.Overlay.ReachGrant

  setup do
    stub_head!()

    %{scope: overlay_scope_fixture()}
  end

  # A node enrolled but never granted — the pending shape the GrantWorker meets.
  defp ungranted_node(%{scope: scope}) do
    {:ok, node} =
      Overlay.enroll_node(scope, %{
        name: "node-#{System.unique_integer([:positive])}",
        user_id: scope.id,
        head_node_id: "hn-#{System.unique_integer([:positive])}"
      })

    node
  end

  defp granted_events(grant_id, org) do
    Ledger.stream(NodeGrantEvent.ledger_spec(), grant_id, Repo, organization_id: org.id)
  end

  defp gateway_edges(node, gw) do
    Repo.all(
      from(reach in ReachGrant,
        where: reach.grantee_node_id == ^node.id,
        where: reach.service_id == ^gw.service.id,
        where: reach.status == :active
      )
    )
  end

  defp slots(org) do
    Repo.all(from(slot in Slot, where: slot.organization_id == ^org.id))
  end

  test "grants an ungranted active node, and derives its platform defaults", ctx do
    gw = gateway_fixture(ctx.scope)
    node = ungranted_node(ctx)

    assert {:ok, %NodeGrant{} = grant} = Grants.ensure(ctx.scope, node, network_of(ctx.scope))

    assert grant.node_id == node.id
    assert grant.organization_id == ctx.scope.network_id
    assert grant.status == :active

    # The row, the slot and the platform edge to the gateway all landed.
    assert Repo.get_by(NodeGrant, node_id: node.id, organization_id: ctx.scope.network_id)

    assert Repo.get_by(Slot,
             organization_id: ctx.scope.network_id,
             host_index: grant.host_index
           )

    assert [_path] =
             Repo.all(
               from(reach in ReachGrant,
                 where: reach.grantee_node_id == ^node.id,
                 where: reach.service_id == ^gw.service.id,
                 where: reach.status == :active
               )
             )
  end

  test "the organizations a node is granted in are named by id, whatever came first", ctx do
    node = ungranted_node(ctx)
    ids = for _ <- 1..4, do: Sixnet.AccountsFixtures.organization_fixture().id

    for id <- Enum.sort(ids, :desc) do
      scope = Sixnet.Actor.system(:test, network_id: id)
      {:ok, _grant} = Grants.grant(scope, node, Repo.get!(Network, id))
    end

    assert Grants.active_organization_ids(node.id) == Enum.sort(ids)
  end

  test "an already-active grant is a no-op — no second append, no second slot", ctx do
    _gw = gateway_fixture(ctx.scope)
    node = ungranted_node(ctx)

    {:ok, first} = Grants.ensure(ctx.scope, node, network_of(ctx.scope))

    events_before = granted_events(first.id, network_of(ctx.scope))
    slots_before = slots(network_of(ctx.scope))

    assert {:ok, second} = Grants.ensure(ctx.scope, node, network_of(ctx.scope))

    # Same grant, and the stream and the slot table are untouched.
    assert second.id == first.id
    assert granted_events(first.id, network_of(ctx.scope)) == events_before
    assert slots(network_of(ctx.scope)) == slots_before
  end

  test "a node revoked before ensure runs is :obsolete, and rolls back with no slot spent", ctx do
    _gw = gateway_fixture(ctx.scope)
    node = ungranted_node(ctx)

    # Revoked through the node's own door — a pending node has no grant, so this
    # is the compromise/loss that beats the worker to the node.
    {:ok, _revoked} = Nodes.revoke(ctx.scope, node, "seized")

    slots_before = slots(network_of(ctx.scope))

    assert {:error, :obsolete} = Grants.ensure(ctx.scope, node, network_of(ctx.scope))

    # No grant, and not one slot spent: the status check precedes the slot
    # allocation, so the rollback leaves nothing behind.
    refute Repo.get_by(NodeGrant, node_id: node.id, organization_id: ctx.scope.network_id)
    assert slots(network_of(ctx.scope)) == slots_before
  end

  test ":obsolete beats reactivation — a provisioned-then-revoked node is obsolete", ctx do
    _gw = gateway_fixture(ctx.scope)
    node = ungranted_node(ctx)

    {:ok, _grant} = Grants.ensure(ctx.scope, node, network_of(ctx.scope))

    # A real revoke deactivates the grant AND revokes the node. The retried job
    # meets a revoked node, and the status check fires first: `:obsolete`, never
    # a reactivation (round-4 fix).
    {:ok, _revoked} =
      Overlay.revoke_node(ctx.scope, Repo.get!(Node, node.id), network_of(ctx.scope), "lost")

    assert {:error, :obsolete} = Grants.ensure(ctx.scope, node, network_of(ctx.scope))
  end

  test "an inactive grant is reactivated with its own address and label, and its platform edges",
       %{
         scope: scope
       } do
    gw = gateway_fixture(scope)
    {node, grant} = user_node_fixture(scope)
    {:ok, inactive} = Grants.deactivate(scope, grant, "membership ended")
    assert inactive.status == :inactive
    assert gateway_edges(node, gw) == []

    assert {:ok, again} = Grants.ensure(scope, node, network_of(scope))
    assert again.id == grant.id
    assert again.status == :active
    assert again.host_index == grant.host_index
    assert again.dns_label == grant.dns_label

    assert Repo.aggregate(from(g in NodeGrant, where: g.node_id == ^node.id), :count) == 1

    assert ["granted", "deactivated", "reactivated"] ==
             Enum.map(granted_events(grant.id, network_of(scope)), & &1.kind)

    # The node -> gateway edge `deactivate/3` withdrew is derived afresh.
    assert [_path] = gateway_edges(node, gw)
  end

  # `deactivate/3` is `ensure/4`'s mirror: two writers that both read a grant as
  # active (a membership reconcile and a node revocation) end it once.
  test "a grant ended twice is one deactivated fact", %{scope: scope} do
    {_node, grant} = user_node_fixture(scope)

    assert {:ok, %NodeGrant{status: :inactive}} =
             Grants.deactivate(scope, grant, "membership ended")

    assert {:ok, %NodeGrant{id: id, status: :inactive}} =
             Grants.deactivate(scope, grant, "membership ended")

    assert id == grant.id

    assert ["granted", "deactivated"] ==
             Enum.map(granted_events(grant.id, network_of(scope)), & &1.kind)
  end

  test "a passed :causation_id lands on the granted event", ctx do
    _gw = gateway_fixture(ctx.scope)
    node = ungranted_node(ctx)

    # The enrollment's `registered` event is what the worker carries; here the
    # node's own `enrolled` event stands in as a real event id on its stream.
    [enrolled | _] = Ledger.stream(NodeEvent.ledger_spec(), node.id)

    assert {:ok, grant} =
             Grants.ensure(ctx.scope, node, network_of(ctx.scope), causation_id: enrolled.id)

    [granted] = granted_events(grant.id, network_of(ctx.scope))
    assert granted.kind == "granted"
    assert granted.causation_id == enrolled.id
  end

  test "ensure/3 locks reach_grant_events before node_events (canonical order)", ctx do
    # A gateway so the `absent` branch actually derives platform defaults —
    # which is what appends to `reach_grant_events`. Without it the reach lock is
    # still pre-acquired, but this proves the order on the branch that uses it.
    _gw = gateway_fixture(ctx.scope)
    node = ungranted_node(ctx)

    tables =
      capture_lock_tables(fn ->
        {:ok, _grant} = Grants.ensure(ctx.scope, node, network_of(ctx.scope))
      end)

    # ensure takes every organization ledger's lock and then the node's, in the
    # moduledoc's order. These are the ones the derivation needs.
    assert "node_grant_events" in tables
    assert "reach_grant_events" in tables
    assert "node_events" in tables

    grant_lock = Enum.find_index(tables, &(&1 == "node_grant_events"))
    reach_lock = Enum.find_index(tables, &(&1 == "reach_grant_events"))
    node_lock = Enum.find_index(tables, &(&1 == "node_events"))

    assert grant_lock < reach_lock,
           "node_grant_events must be locked before reach_grant_events: #{inspect(tables)}"

    assert reach_lock < node_lock,
           "reach_grant_events must be locked before the node's own lock — deriving the " <>
             "platform defaults under node_events would invert the order: #{inspect(tables)}"
  end

  test "ensure_in_transaction/4 is refused outside a transaction, by its own name", ctx do
    node = ungranted_node(ctx)
    {:ok, _prefix} = Overlay.prefix(network_of(ctx.scope))
    organization = Repo.get!(Network, ctx.scope.network_id)

    assert_raise ArgumentError, ~r/ensure_in_transaction\/4 must run inside a transaction/, fn ->
      Grants.ensure_in_transaction(ctx.scope, node, organization)
    end

    refute Repo.get_by(NodeGrant, node_id: node.id)
  end

  test "a dotted name mints a dotted label, slugged per segment", %{scope: scope} do
    {:ok, node} =
      Overlay.enroll_node(scope, %{
        name: "Harbor.Ada",
        user_id: scope.id,
        head_node_id: "hn-#{System.unique_integer([:positive])}"
      })

    assert {:ok, grant} = Grants.ensure(scope, node, network_of(scope))
    assert grant.dns_label == "harbor.ada"
  end

  test "a second machine with the same name is told apart on the machine segment", %{scope: scope} do
    for head <- ["hn-a", "hn-b"] do
      {:ok, node} =
        Overlay.enroll_node(scope, %{
          name: "harbor.ada",
          user_id: scope.id,
          head_node_id: head
        })

      {:ok, _grant} = Grants.ensure(scope, node, network_of(scope))
    end

    labels =
      Repo.all(
        from(g in NodeGrant,
          where: g.organization_id == ^scope.network_id,
          select: g.dns_label
        )
      )

    assert Enum.sort(labels) == ["harbor-2.ada", "harbor.ada"]
  end

  test "a label with a character the resolver cannot carry is refused by the changeset" do
    changeset =
      NodeGrant.changeset(%NodeGrant{}, %{
        node_id: Ecto.UUID.generate(),
        organization_id: Ecto.UUID.generate(),
        host_index: 1,
        dns_label: "harbor_ada",
        status: :active
      })

    assert %{dns_label: ["has invalid format"]} = errors_on(changeset)
  end

  # The ledgers whose advisory locks a call takes, in the order first taken.
  # The key is the query's only parameter and `<table>:...` names the ledger,
  # so the head of each key is the table — the same read `LockOrderTest` uses.
  defp capture_lock_tables(fun) do
    test_pid = self()
    handler_id = {__MODULE__, System.unique_integer([:positive])}

    :telemetry.attach(
      handler_id,
      [:sixnet, :repo, :query],
      fn _event, _measurements, metadata, _config ->
        if self() == test_pid and String.contains?(metadata.query, "pg_advisory_xact_lock"),
          do: send(test_pid, {:lock_key, List.first(metadata.params)})
      end,
      nil
    )

    fun.()
    :telemetry.detach(handler_id)

    []
    |> drain_lock_keys()
    |> Enum.map(&(&1 |> String.split(":") |> hd()))
    |> Enum.uniq()
  end

  defp drain_lock_keys(acc) do
    receive do
      {:lock_key, key} -> drain_lock_keys([key | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
