defmodule Sixnet.Overlay.ReachRefusalSweeperTest do
  use Sixnet.DataCase, async: true

  import Sixnet.OverlayFixtures

  alias Sixnet.Overlay.ReachRefusal
  alias Sixnet.Overlay.ReachRefusalSweeper

  test "rows older than thirty days go; younger ones stay" do
    stub_head!()
    scope = overlay_scope_fixture()
    {_mac, mac_grant} = user_node_fixture(scope, name: "mac")
    {ryzen, ryzen_grant} = user_node_fixture(scope, name: "ryzen")
    reach_refusal_fixture(ryzen, mac_grant, ryzen_grant)
    now = DateTime.utc_now()

    assert {:ok, %{deleted: 0}} = ReachRefusalSweeper.sweep(DateTime.add(now, 29, :day))
    assert Repo.aggregate(ReachRefusal, :count) == 1
    assert {:ok, %{deleted: 1}} = ReachRefusalSweeper.sweep(DateTime.add(now, 31, :day))
    assert Repo.aggregate(ReachRefusal, :count) == 0
  end
end
