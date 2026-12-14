defmodule Sixnet.Overlay.RebuildTest do
  @moduledoc """
  Every projection here is a cache of its own stream — proved by breaking the
  cache and watching the stream put it back.

  `mix ledger.rebuild --ledger <key> --org <slug>` is the operator's repair,
  and a rebuild nobody has run is a rebuild that does not work. These drive
  `Sixnet.Ledger.rebuild/3` directly, which is the same body the Mix task
  and `Sixnet.Release.ledger_rebuild/1` call.

  ## Why five of the six are damaged rather than deleted

  The obvious proof is "delete the row, rebuild, watch it come back". It is
  the wrong proof for five of these six, because **deleting the row deletes
  the facts**.

  Each of `node_events`, `enrollment_events`, `node_grant_events`,
  `node_service_events` and `reach_grant_events` carries a foreign key to the
  row its stream describes, declared `ON DELETE CASCADE DEFERRABLE INITIALLY
  DEFERRED` — deferred because a ledger's projection is the only writer of the
  row, so the first event is always inserted before the row exists (see the
  comment at `priv/repo/migrations/20260828201334_create_overlay_nodes.exs`).
  The cascade is what lets a revoked node's stream go with the node, and the
  append-only trigger's `WHEN (pg_trigger_depth() = 0)` guard is written to
  allow exactly that. So `Repo.delete_all` on `nodes` takes `node_events` with
  it, and the rebuild that followed would have nothing left to fold: it
  answers `{:error, :empty_stream}`, which proves the FK works and says
  nothing about the projection.

  Damaging the row instead is the proof the claim actually needs, and it is
  the stronger one: a row that DISAGREES with its stream is the failure mode a
  rebuild exists for — a bad deploy, a hand-written `UPDATE`, a projection bug
  fixed later — and "the row is gone" is not. The append-only trigger sits on
  the event tables and not on these, which is what makes the damage possible
  to write in the first place.

  `org_egress_events` is the one exception and the reason it is: its subject
  is the ORGANIZATION, so its foreign key points at `organizations` and not at
  `org_egress`. Deleting the `org_egress` row leaves the stream standing, so
  that one is deleted, which is also what
  `Sixnet.Overlay.OrgEgressLedgerTest` already does for its own reasons.

  ## What "agreement with the stream" means here

  Every column the ledger's `project/2` or `project/3` writes, compared to the
  snapshot taken before the damage — the clock is dropped, because a rebuild
  moves `updated_at` by construction, and `inserted_at` is asserted along with
  everything else.
  """

  use Sixnet.DataCase, async: true

  import Sixnet.OverlayFixtures

  alias Sixnet.Ledger
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Overlay.EnrollmentEvent
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeEvent
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeGrantEvent
  alias Sixnet.Overlay.NodeKey
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.NodeServiceEvent
  alias Sixnet.Overlay.OrgEgress
  alias Sixnet.Overlay.OrgEgressEvent
  alias Sixnet.Overlay.ReachGrant
  alias Sixnet.Overlay.ReachGrantEvent
  alias Sixnet.Overlay.ReachGrants

  @expires_at ~U[2036-08-28 10:00:00.000000Z]

  setup do
    %{scope: overlay_scope_fixture()}
  end

  describe "overlay_nodes" do
    test "a node row rewritten out of band is put back by its stream", ctx do
      {:ok, node} =
        Overlay.enroll_node(ctx.scope, %{
          name: "n1",
          user_id: ctx.scope.id,
          head_node_id: "hn-rebuild-#{unique()}",
          node_key: "nodekey:aa"
        })

      {:ok, _node} = Overlay.rename_node(ctx.scope, node, "laptop")
      {:ok, _node} = Overlay.rotate_node_key(ctx.scope, node, "nodekey:aa", "nodekey:bb")

      before = snapshot(Node, node.id)
      keys_before = key_intervals(node.id)

      # `nodes` carries no append-only trigger — it is the cache, not the facts
      # — so this is a write the database is happy to take. That is exactly the
      # disagreement a rebuild exists to end.
      Repo.update_all(from(row in Node, where: row.id == ^node.id),
        set: [name: "not what the stream says", status: :revoked, version: "9.9.9"]
      )

      Repo.delete_all(from(key in NodeKey, where: key.node_id == ^node.id))

      refute snapshot(Node, node.id) == before

      {:ok, _rebuilt} = Ledger.rebuild(NodeEvent.ledger_spec(), node.id)

      assert snapshot(Node, node.id) == before

      # And the two tables beside it: `project/2` writes all three, so a proof
      # that stops at the aggregate row proves two-thirds of the claim.
      assert key_intervals(node.id) == keys_before
    end
  end

  describe "overlay_enrollments" do
    test "an enrollment row rewritten out of band is put back by its stream", ctx do
      {:ok, enrollment} =
        Overlay.mint_enrollment(ctx.scope, %{
          user_id: ctx.scope.id,
          nonce_hash: "sha256:#{unique()}"
        })

      {:ok, _enrollment} =
        Overlay.issue_enrollment(ctx.scope, enrollment, "preauth-#{unique()}", @expires_at)

      before = snapshot(Enrollment, enrollment.id)

      Repo.update_all(from(row in Enrollment, where: row.id == ^enrollment.id),
        set: [state: :refused, preauth_key_id: "somebody-else's-key", reason: "invented"]
      )

      refute snapshot(Enrollment, enrollment.id) == before

      {:ok, _rebuilt} =
        Ledger.rebuild(EnrollmentEvent.ledger_spec(), enrollment.id,
          organization_id: ctx.scope.network_id
        )

      assert snapshot(Enrollment, enrollment.id) == before
    end
  end

  describe "overlay_node_grants" do
    test "a grant row rewritten out of band is put back by its stream", ctx do
      {_node, grant} = user_node_fixture(ctx.scope)

      before = snapshot(NodeGrant, grant.id)

      # The host index too: an address that names the wrong node is the worst
      # disagreement this table can hold, because a filter somewhere is
      # already written against the right one.
      Repo.update_all(from(row in NodeGrant, where: row.id == ^grant.id),
        set: [dns_label: "not-the-minted-label", host_index: 4_242, status: :inactive]
      )

      refute snapshot(NodeGrant, grant.id) == before

      {:ok, _rebuilt} =
        Ledger.rebuild(NodeGrantEvent.ledger_spec(), grant.id,
          organization_id: ctx.scope.network_id
        )

      assert snapshot(NodeGrant, grant.id) == before
    end
  end

  describe "overlay_node_services" do
    test "a service row rewritten out of band is put back by its stream", ctx do
      {node, _grant} = machine_node_fixture(ctx.scope)

      {:ok, service} =
        Overlay.declare_service(ctx.scope, node, %{
          organization_id: ctx.scope.network_id,
          kind: :db,
          port: 5432,
          destination: "10.0.0.4:5432"
        })

      {:ok, _service} = Overlay.approve_service(ctx.scope, service, "the customer's database")

      before = snapshot(NodeService, service.id)

      Repo.update_all(from(row in NodeService, where: row.id == ^service.id),
        set: [port: 9999, destination: "10.0.0.5:9999", status: :declared]
      )

      refute snapshot(NodeService, service.id) == before

      {:ok, _rebuilt} =
        Ledger.rebuild(NodeServiceEvent.ledger_spec(), service.id,
          organization_id: ctx.scope.network_id
        )

      assert snapshot(NodeService, service.id) == before
    end

    test "an ssh row rewritten out of band is put back by its stream", ctx do
      {node, _grant} = user_node_fixture(ctx.scope)

      {:ok, ssh} =
        Overlay.declare_service(ctx.scope, node, %{
          organization_id: ctx.scope.network_id,
          kind: :ssh,
          port: 22
        })

      {:ok, _ssh} = Overlay.approve_service(ctx.scope, ssh, "their own machines may reach it")

      before = snapshot(NodeService, ssh.id)

      Repo.update_all(from(row in NodeService, where: row.id == ^ssh.id),
        set: [kind: :api, port: 2222, status: :declared]
      )

      refute snapshot(NodeService, ssh.id) == before

      {:ok, _rebuilt} =
        Ledger.rebuild(NodeServiceEvent.ledger_spec(), ssh.id,
          organization_id: ctx.scope.network_id
        )

      assert snapshot(NodeService, ssh.id) == before
    end
  end

  describe "overlay_reach_grants" do
    test "a path row rewritten out of band is put back by its stream", ctx do
      {server, _server_grant} = machine_node_fixture(ctx.scope)
      {laptop, _laptop_grant} = user_node_fixture(ctx.scope)

      {:ok, service} =
        Overlay.declare_service(ctx.scope, server, %{
          organization_id: ctx.scope.network_id,
          kind: :db,
          port: 5432,
          destination: "10.0.0.4:5432"
        })

      {:ok, reach} =
        Overlay.grant_reach(ctx.scope, %{
          grantee_node_id: laptop.id,
          service_id: service.id,
          basis: :db_grant,
          basis_ref: service.id,
          expires_at: @expires_at
        })

      before = snapshot(ReachGrant, reach.id)

      # A live path on a basis nobody decided, dying at a date nobody chose:
      # invariant 3's evidence, falsified. The expiry has to STAY, and that is
      # itself worth knowing — `reach_grants_expiry_unless_unbounded` is
      # a database CHECK, so it bounds even a hand-written UPDATE. The columns
      # a check does not reach are exactly the ones a rebuild has to repair.
      Repo.update_all(from(row in ReachGrant, where: row.id == ^reach.id),
        set: [
          status: :revoked,
          basis: :explicit,
          basis_ref: nil,
          expires_at: ~U[2027-01-01 00:00:00.000000Z]
        ]
      )

      refute snapshot(ReachGrant, reach.id) == before

      {:ok, _rebuilt} =
        Ledger.rebuild(ReachGrantEvent.ledger_spec(), reach.id,
          organization_id: ctx.scope.network_id
        )

      assert snapshot(ReachGrant, reach.id) == before
    end

    test "a same_owner path rewritten out of band is put back by its stream", ctx do
      {mac, _mac_grant} = user_node_fixture(ctx.scope)
      {ryzen, _ryzen_grant} = user_node_fixture(ctx.scope)

      {:ok, ssh} =
        Overlay.declare_service(ctx.scope, ryzen, %{
          organization_id: ctx.scope.network_id,
          kind: :ssh,
          port: 22
        })

      {:ok, reach} =
        ReachGrants.grant_same_owner(ctx.scope, mac.id, ssh, owner_id: ctx.scope.id)

      before = snapshot(ReachGrant, reach.id)

      Repo.update_all(from(row in ReachGrant, where: row.id == ^reach.id),
        set: [status: :revoked, basis: :platform_default, basis_ref: nil]
      )

      refute snapshot(ReachGrant, reach.id) == before

      {:ok, _rebuilt} =
        Ledger.rebuild(ReachGrantEvent.ledger_spec(), reach.id,
          organization_id: ctx.scope.network_id
        )

      assert snapshot(ReachGrant, reach.id) == before
    end
  end

  describe "overlay_org_egress" do
    test "an egress row DELETED out of band is put back by its stream", ctx do
      {node, _grant} = machine_node_fixture(ctx.scope)

      {:ok, relay} =
        Overlay.declare_service(ctx.scope, node, %{
          organization_id: ctx.scope.network_id,
          kind: :egress,
          port: 1080,
          destination: nil
        })

      {:ok, relay} = Overlay.approve_service(ctx.scope, relay, "the relay we run")

      {:ok, _egress} =
        Overlay.set_egress_allowlist(ctx.scope, network_of(ctx.scope), ["api.stripe.com"])

      {:ok, _egress} =
        Overlay.select_egress_service(ctx.scope, network_of(ctx.scope), relay.id)

      before = org_egress(ctx.scope.network_id)

      # The only one of the six that can be deleted and still rebuilt: this
      # ledger's subject is the organization, so `org_egress_events` references
      # `organizations` and not this row. See the moduledoc.
      Repo.delete_all(from(row in OrgEgress, where: row.organization_id == ^ctx.scope.network_id))

      refute Repo.get_by(OrgEgress, organization_id: ctx.scope.network_id)

      {:ok, _rebuilt} =
        Ledger.rebuild(OrgEgressEvent.ledger_spec(), ctx.scope.network_id,
          organization_id: ctx.scope.network_id
        )

      after_rebuild = org_egress(ctx.scope.network_id)

      # Not the whole struct: a deleted row comes back with a new id and new
      # timestamps, which is the honest consequence of deleting it. Every
      # column the projection derives from the stream is here.
      assert after_rebuild.organization_id == before.organization_id
      assert after_rebuild.selected_service_id == before.selected_service_id
      assert after_rebuild.allowed_hosts == before.allowed_hosts
    end
  end

  describe "the shape of the six" do
    test "deleting the projection of the other five deletes their facts too", ctx do
      # The claim the moduledoc rests on, asserted rather than described: the
      # deferred cascading FK means "throw the cache away" is not available for
      # these, and a rebuild after it has nothing to fold.
      {_node, grant} = user_node_fixture(ctx.scope)

      assert Ledger.stream(NodeGrantEvent.ledger_spec(), grant.id, Repo,
               organization_id: ctx.scope.network_id
             ) != []

      Repo.delete_all(from(row in NodeGrant, where: row.id == ^grant.id))

      assert Ledger.stream(NodeGrantEvent.ledger_spec(), grant.id, Repo,
               organization_id: ctx.scope.network_id
             ) == []

      assert Ledger.rebuild(NodeGrantEvent.ledger_spec(), grant.id,
               organization_id: ctx.scope.network_id
             ) == {:error, :empty_stream}
    end
  end

  defp unique, do: System.unique_integer([:positive])

  # Every column the projection writes, minus the clock a rebuild necessarily
  # moves. `inserted_at` stays in: a rebuild that reinserted the row rather
  # than updating it would be a different thing, and this notices.
  defp snapshot(schema, id) do
    schema
    |> Repo.get!(id)
    |> Map.from_struct()
    |> Map.drop([:__meta__, :updated_at])
  end

  defp key_intervals(node_id) do
    Repo.all(
      from(key in NodeKey,
        where: key.node_id == ^node_id,
        order_by: [asc: key.node_key],
        select: {key.node_key, key.active_from, key.active_until}
      )
    )
  end

  defp org_egress(org_id), do: Repo.get_by!(OrgEgress, organization_id: org_id)
end
