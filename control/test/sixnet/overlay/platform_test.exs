defmodule Sixnet.Overlay.PlatformTest do
  # No `overlay_scope_fixture/0` in a setup here on purpose: that fixture
  # creates the platform organization, and these tests are about an
  # installation that has none yet.
  use Sixnet.DataCase, async: true

  import Sixnet.AccountsFixtures

  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Platform
  alias Sixnet.Repo

  describe "gateway_node/0 before the platform organization exists" do
    test "is nil, not a crash" do
      refute Repo.get(Network, Network.platform_id())

      assert Platform.gateway_node() == nil
    end

    test "so a customer's egress picture still draws, with an empty hub" do
      # Production before cutover: every organization's Egress page, rather
      # than a 500 on each.
      scope = workos_user_org_scope_fixture()

      assert {:ok, picture} = Overlay.egress_picture(scope, network_of(scope))
      assert picture.gateway == nil
    end
  end
end
