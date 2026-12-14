defmodule Sixnet.Overlay.ReachGrantSweeperTest do
  @moduledoc """
  The reach-grant expiry sweeper (S5 Task 8, handed over by S1): a path past
  `expires_at` is appended `expired`, so its row stops saying `:active` after
  the clock has already dropped it from every filter.
  """

  use Sixnet.DataCase, async: false

  import Ecto.Query
  import Sixnet.OverlayFixtures

  alias Sixnet.Actor
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.ReachGrant
  alias Sixnet.Overlay.ReachGrants
  alias Sixnet.Overlay.ReachGrantSweeper
  alias Sixnet.Repo

  @past ~U[2020-01-01 00:00:00.000000Z]
  @future ~U[2030-01-01 00:00:00.000000Z]

  defp actor, do: Actor.system(:overlay_egress)

  test "a grant past its expiry is swept to expired and leaves active_for_org" do
    ctx = egress_path_fixture(reach: false)

    {:ok, [grant]} =
      Grants.derive_for_runtime_start(actor(), ctx.case_runtime, expires_at: @past)

    assert {:ok, %{expired: 1}} = ReachGrantSweeper.sweep()

    assert %ReachGrant{status: :expired} = Repo.reload!(grant)

    refute grant.id in Enum.map(ReachGrants.active_for_org(ctx.organization.id), & &1.id)
  end

  test "an unexpired grant is left active" do
    ctx = egress_path_fixture(reach: false)

    {:ok, [grant]} =
      Grants.derive_for_runtime_start(actor(), ctx.case_runtime, expires_at: @future)

    assert {:ok, %{expired: 0}} = ReachGrantSweeper.sweep()
    assert %ReachGrant{status: :active} = Repo.reload!(grant)
  end

  test "a grant with no expiry is never swept, even at a far-future clock" do
    scope = overlay_scope_fixture()
    _gateway = gateway_fixture(scope)
    {_node, _grant} = machine_node_fixture(scope)

    platform_default =
      Repo.one!(
        from(reach in ReachGrant,
          where: reach.basis == :platform_default and reach.status == :active,
          limit: 1
        )
      )

    assert is_nil(platform_default.expires_at)

    assert {:ok, %{expired: 0}} =
             ReachGrantSweeper.sweep(~U[2999-01-01 00:00:00.000000Z])

    assert %ReachGrant{status: :active} = Repo.reload!(platform_default)
  end

  test "a revoked grant past its expiry is not swept" do
    ctx = egress_path_fixture(reach: false)

    {:ok, [grant]} =
      Grants.derive_for_runtime_start(actor(), ctx.case_runtime, expires_at: @past)

    {:ok, _} = Grants.withdraw_for_runtime_end(actor(), ctx.case_runtime)

    assert {:ok, %{expired: 0}} = ReachGrantSweeper.sweep()
    assert %ReachGrant{status: :revoked} = Repo.reload!(grant)
  end
end
