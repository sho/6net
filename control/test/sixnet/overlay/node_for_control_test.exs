defmodule Sixnet.Overlay.NodeForControlTest do
  use Sixnet.DataCase, async: true

  import Sixnet.OverlayFixtures

  alias Sixnet.Overlay

  setup do
    scope = overlay_scope_fixture()
    {node, _grant, credential} = credentialled_machine_node_fixture(scope)
    %{scope: scope, node: node, credential: credential}
  end

  test "the node it names, when the credential matches", ctx do
    assert {:ok, %Overlay.Node{id: id}} = Overlay.node_for_control(ctx.node.id, ctx.credential)
    assert id == ctx.node.id
  end

  test "another node's valid credential is refused for this id", ctx do
    {_other, _grant, other_credential} = credentialled_machine_node_fixture(ctx.scope)
    assert Overlay.node_for_control(ctx.node.id, other_credential) == {:error, :unauthorized}
  end

  test "a wrong credential, an unknown id, a non-uuid and a revoked node are all :unauthorized",
       ctx do
    assert Overlay.node_for_control(ctx.node.id, "nope") == {:error, :unauthorized}

    assert Overlay.node_for_control(Ecto.UUID.generate(), ctx.credential) ==
             {:error, :unauthorized}

    assert Overlay.node_for_control("not-a-uuid", ctx.credential) == {:error, :unauthorized}

    stub_head!()
    {:ok, _revoked} = Overlay.revoke_node(ctx.scope, ctx.node, network_of(ctx.scope), "test")
    assert Overlay.node_for_control(ctx.node.id, ctx.credential) == {:error, :unauthorized}
  end

  describe "a closed organization" do
    defp reopen!(organization) do
      {1, _} =
        from(o in Sixnet.Overlay.Network, where: o.id == ^organization.id)
        |> Repo.update_all(set: [closed_at: nil])
    end

    test "refuses a machine's node by its machine's organization, and a reopen admits it", ctx do
      Sixnet.AccountsFixtures.mark_organization_closed(network_of(ctx.scope))

      assert Overlay.node_for_control(ctx.node.id, ctx.credential) ==
               {:error, :organization_closed}

      # A credential that is not the node's is still the one word.
      assert Overlay.node_for_control(ctx.node.id, "nope") == {:error, :unauthorized}

      reopen!(network_of(ctx.scope))
      assert {:ok, %Overlay.Node{}} = Overlay.node_for_control(ctx.node.id, ctx.credential)
    end

    test "refuses a person's node only once every organization it is placed in is closed", ctx do
      {node, _grant, credential} = credentialled_node_fixture(ctx.scope)
      other = bound_to(ctx.scope, Sixnet.AccountsFixtures.organization_fixture())
      {:ok, _grant} = Overlay.grant_address(other, node, network_of(other))

      Sixnet.AccountsFixtures.mark_organization_closed(network_of(ctx.scope))
      assert {:ok, %Overlay.Node{}} = Overlay.node_for_control(node.id, credential)

      Sixnet.AccountsFixtures.mark_organization_closed(network_of(other))
      assert Overlay.node_for_control(node.id, credential) == {:error, :organization_closed}

      reopen!(network_of(other))
      assert {:ok, %Overlay.Node{}} = Overlay.node_for_control(node.id, credential)
    end
  end
end
