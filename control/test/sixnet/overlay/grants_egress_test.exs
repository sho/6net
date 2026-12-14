defmodule Sixnet.Overlay.GrantsEgressTest do
  @moduledoc """
  The case→relay reach grant derived on runtime start and withdrawn when the
  runtime ends (design §8; S5 Task 8).

  There is no `case_runtimes` table and no `ended_at`: a runtime is an
  `agent_runs` row, its organization is `agent_runs.organization_id`, and its
  case node is reached through `node → case_runtime_id → agent_runs`. These
  drive the context's own doors through `egress_path_fixture/1`, which builds a
  selected relay and a case node — `reach: false` leaves the path unopened, so
  the derivation is the thing under test rather than the fixture.
  """

  use Sixnet.DataCase, async: false

  import Ecto.Query
  import Sixnet.OverlayFixtures

  alias Sixnet.Actor
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.OrgEgressEvent
  alias Sixnet.Overlay.ReachGrant
  alias Sixnet.Overlay.ReachGrantEvent
  alias Sixnet.Repo

  @expires_at ~U[2030-01-01 00:00:00.000000Z]

  defp actor, do: Actor.system(:overlay_egress)

  test "a runtime starting under a selection gets one expiring grant to the relay" do
    ctx = egress_path_fixture(reach: false)

    assert {:ok, [%ReachGrant{} = grant]} =
             Grants.derive_for_runtime_start(actor(), ctx.case_runtime, expires_at: @expires_at)

    assert grant.grantee_node_id == ctx.case_node.id
    assert grant.service_id == ctx.service.id
    assert grant.basis == :org_egress_selection
    assert grant.basis_ref == ctx.service.id
    assert grant.status == :active
    assert DateTime.compare(grant.expires_at, @expires_at) == :eq
  end

  test "a runtime starting with no selection gets no grant" do
    ctx = egress_path_fixture(select_egress: false, reach: false)

    assert {:ok, []} = Grants.derive_for_runtime_start(actor(), ctx.case_runtime)

    assert Repo.aggregate(
             from(reach in ReachGrant, where: reach.basis == :org_egress_selection),
             :count
           ) == 0
  end

  test "re-deriving on a restart appends no second event" do
    ctx = egress_path_fixture(reach: false)

    {:ok, [first]} =
      Grants.derive_for_runtime_start(actor(), ctx.case_runtime, expires_at: @expires_at)

    {:ok, [again]} =
      Grants.derive_for_runtime_start(actor(), ctx.case_runtime, expires_at: @expires_at)

    assert again.id == first.id

    assert Repo.aggregate(
             from(event in ReachGrantEvent, where: event.reach_grant_id == ^first.id),
             :count
           ) == 1
  end

  test "the grant names the selection event that caused it" do
    ctx = egress_path_fixture(reach: false)

    {:ok, [grant]} =
      Grants.derive_for_runtime_start(actor(), ctx.case_runtime, expires_at: @expires_at)

    selection_event_id =
      Repo.one(
        from(event in OrgEgressEvent,
          where:
            event.organization_id == ^ctx.organization.id and event.kind == "service_selected",
          order_by: [desc: event.org_seq],
          limit: 1,
          select: event.id
        )
      )

    granted =
      Repo.one!(
        from(event in ReachGrantEvent,
          where: event.reach_grant_id == ^grant.id and event.kind == "granted"
        )
      )

    assert granted.causation_id == selection_event_id
  end

  test "withdrawal revokes the grant" do
    ctx = egress_path_fixture(reach: false)

    {:ok, [grant]} =
      Grants.derive_for_runtime_start(actor(), ctx.case_runtime, expires_at: @expires_at)

    assert {:ok, [%ReachGrant{status: :revoked}]} =
             Grants.withdraw_for_runtime_end(actor(), ctx.case_runtime)

    assert %ReachGrant{status: :revoked} = Repo.reload!(grant)
  end

  test "withdrawing on a runtime with no grants is a no-op, not an error" do
    ctx = egress_path_fixture(select_egress: false, reach: false)

    assert {:ok, []} = Grants.withdraw_for_runtime_end(actor(), ctx.case_runtime)
  end

  test "a re-derive after a withdrawal re-opens the same path" do
    ctx = egress_path_fixture(reach: false)

    {:ok, [grant]} =
      Grants.derive_for_runtime_start(actor(), ctx.case_runtime, expires_at: @expires_at)

    {:ok, _} = Grants.withdraw_for_runtime_end(actor(), ctx.case_runtime)

    assert {:ok, [%ReachGrant{id: reopened_id, status: :active}]} =
             Grants.derive_for_runtime_start(actor(), ctx.case_runtime, expires_at: @expires_at)

    assert reopened_id == grant.id
  end

  test "a re-derive with an expiry the live path already covers appends nothing" do
    ctx = egress_path_fixture(reach: false)

    {:ok, [grant]} =
      Grants.derive_for_runtime_start(actor(), ctx.case_runtime, expires_at: @expires_at)

    earlier = ~U[2029-01-01 00:00:00.000000Z]
    {:ok, _} = Grants.derive_for_runtime_start(actor(), ctx.case_runtime, expires_at: earlier)

    assert %ReachGrant{expires_at: expires_at} = Repo.reload!(grant)
    assert DateTime.compare(expires_at, @expires_at) == :eq

    assert Repo.aggregate(
             from(event in ReachGrantEvent, where: event.reach_grant_id == ^grant.id),
             :count
           ) == 1
  end

  test "a re-derive over a path active on the row but past its expiry reopens it with the new one" do
    ctx = egress_path_fixture(reach: false)
    lapsed = DateTime.add(DateTime.utc_now(), -60, :second)

    {:ok, [grant]} =
      Grants.derive_for_runtime_start(actor(), ctx.case_runtime, expires_at: lapsed)

    assert %ReachGrant{status: :active} = Repo.reload!(grant)

    {:ok, _} = Grants.derive_for_runtime_start(actor(), ctx.case_runtime, expires_at: @expires_at)

    assert %ReachGrant{id: same, status: :active, expires_at: expires_at} = Repo.reload!(grant)
    assert same == grant.id
    assert DateTime.compare(expires_at, @expires_at) == :eq

    assert Repo.aggregate(
             from(event in ReachGrantEvent, where: event.reach_grant_id == ^grant.id),
             :count
           ) == 2
  end
end
