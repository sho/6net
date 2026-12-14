defmodule Sixnet.Overlay.OwnNodeTest do
  use Sixnet.DataCase, async: true
  use Oban.Testing, repo: Sixnet.Repo

  import Sixnet.AccountsFixtures
  import Sixnet.OverlayFixtures

  alias Sixnet.Overlay
  alias Sixnet.Overlay.Node
  alias Sixnet.Repo

  setup do
    stub_head!()
    scope = overlay_scope_fixture()
    _gateway = gateway_fixture(scope)
    {phone, _grant} = user_node_fixture(scope, name: "iphone")
    %{scope: scope, phone: phone}
  end

  test "a person revokes their own node; a teammate, even an admin, is told not_your_machine",
       ctx do
    other = user_fixture()
    organization_membership_fixture(network_of(ctx.scope), other, %{role: :admin})
    other_scope = scope_for_user(other, network_of(ctx.scope), :inertia)

    assert {:error, :not_your_machine} =
             Overlay.revoke_own_node(other_scope, ctx.phone.id, "lost")

    assert {:ok, %Node{status: :revoked}} =
             Overlay.revoke_own_node(ctx.scope, ctx.phone.id, "lost")

    assert Repo.get!(Node, ctx.phone.id).status == :revoked
    assert {:error, :unknown} = Overlay.revoke_own_node(ctx.scope, Ecto.UUID.generate(), "lost")
  end
end
