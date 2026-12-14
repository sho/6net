defmodule Sixnet.Overlay.EgressFactTest do
  @moduledoc """
  `egress_facts` is append-only and is NOT a ledger. Both halves are asserted:
  the trigger really refuses, and nothing in the app registers a spec for it.

  The third test is the one the append-only trigger makes worth writing down: the
  actor foreign keys are `on_delete: :nilify_all`, so deleting a node makes
  Postgres UPDATE the fact — and an UPDATE is exactly what the trigger exists to
  refuse. It gets through because the referential action runs at
  `pg_trigger_depth() > 0`, which is what the guard on the trigger is for.
  """

  use Sixnet.DataCase, async: false

  import Sixnet.Ledger.ParityCase, only: [assert_append_only: 2]
  import Sixnet.OverlayFixtures

  alias Sixnet.Ledger.Registry
  alias Sixnet.Ledger.Spec
  alias Sixnet.Overlay.EgressFact
  alias Sixnet.Repo

  test "a fact row refuses UPDATE and DELETE" do
    org = Sixnet.AccountsFixtures.organization_fixture()

    {:ok, fact} =
      %EgressFact{}
      |> EgressFact.changeset(%{
        organization_id: org.id,
        kind: :admit,
        host: "example.com",
        port: 443,
        source_address: "fd06:6e7:0:1::b",
        decision: :admit
      })
      |> Repo.insert()

    assert_append_only(EgressFact, fact.id)
  end

  test "deleting the actor nilifies the reference and keeps the fact" do
    scope = overlay_scope_fixture()
    {node, _grant} = machine_node_fixture(scope)

    {:ok, fact} =
      %EgressFact{}
      |> EgressFact.changeset(%{
        organization_id: scope.network_id,
        source_node_id: node.id,
        kind: :admit,
        host: "example.com",
        port: 443,
        decision: :refuse,
        reason: "host_not_allowed"
      })
      |> Repo.insert()

    assert {1, _} = Repo.delete_all(from n in Sixnet.Overlay.Node, where: n.id == ^node.id)

    kept = Repo.get!(EgressFact, fact.id)
    assert is_nil(kept.source_node_id)
    assert kept.decision == :refuse
    assert kept.reason == "host_not_allowed"
    assert kept.host == "example.com"
  end

  test "no ledger spec claims the egress_facts table" do
    tables = Enum.map(Registry.all(), fn {_key, _owner, spec} -> Spec.table(spec) end)

    refute "egress_facts" in tables,
           "egress_facts gained a ledger spec — it is a record of attempts (Tao 5), " <>
             "not domain history. If that judgement changed, change it deliberately."
  end
end
