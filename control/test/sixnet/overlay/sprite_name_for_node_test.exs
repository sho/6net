defmodule Sixnet.Overlay.SpriteNameForNodeTest do
  @moduledoc """
  A case node's sprite name is read off its runtime (`AgentRun.sprite_name`),
  which is what the gateway lease path wakes before dialling. Gateway, machine
  and user nodes have no runtime, so they answer `nil`.
  """

  use Sixnet.DataCase, async: true

  import Sixnet.OverlayFixtures

  alias Sixnet.Overlay

  test "a case node resolves to its runtime's sprite name" do
    scope = overlay_scope_fixture()
    run = case_runtime_fixture(scope, %{sprite_name: "sprite-abc"})
    node = node_for_runtime_fixture(scope, run)

    assert Overlay.sprite_name_for_node(node) == "sprite-abc"
  end

  test "a node with no case_runtime_id resolves to nil" do
    scope = overlay_scope_fixture()
    {node, _grant} = machine_node_fixture(scope)

    assert is_nil(node.case_runtime_id)
    assert Overlay.sprite_name_for_node(node) == nil
  end
end
