defmodule Sixnet.Overlay.RenderTablesTest do
  @moduledoc """
  The three tables the renderer writes, and what the database says about them.

  They are derived state, not ledgers (design §3: "rendering is derived state,
  not a ledger, and has one writer: the renderer"), so they carry no
  `gentility_append_only` trigger and no `ledger_spec/0` — a retention pass has
  to be able to delete from all three, and that is asserted here rather than
  assumed.

  Their uniqueness is asserted the other way round from most schemas here: the
  constraints are NOT declared on the changesets, so a violation raises
  `Ecto.ConstraintError` instead of coming back as a changeset error. One
  writer holds one global lock while it allocates every number in these tables,
  so a duplicate is not a caller's mistake to be told about — it is the lock
  having failed, and it should stop the render rather than be pattern-matched
  on.
  """

  use Sixnet.DataCase, async: true

  import Sixnet.OverlayFixtures

  alias Sixnet.Overlay.Change
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeConfigRevision
  alias Sixnet.Overlay.WorldRevision

  setup do
    scope = overlay_scope_fixture()
    {node, _grant} = user_node_fixture(scope)
    %{scope: scope, node: node}
  end

  test "a node's world revisions are numbered once each", %{node: node} do
    attrs = %{node_id: node.id, revision: 1, renderer_version: 1, rendered: %{"a" => 1}}

    assert %WorldRevision{revision: 1} =
             Repo.insert!(WorldRevision.changeset(%WorldRevision{}, attrs))

    assert_raise Ecto.ConstraintError, ~r/world_revisions_node_id_revision_index/, fn ->
      Repo.insert!(WorldRevision.changeset(%WorldRevision{}, attrs))
    end
  end

  test "a node's config revisions are numbered once each", %{node: node} do
    attrs = %{node_id: node.id, revision: 1, renderer_version: 1, rendered: %{"a" => 1}}

    assert %NodeConfigRevision{revision: 1} =
             Repo.insert!(NodeConfigRevision.changeset(%NodeConfigRevision{}, attrs))

    assert_raise Ecto.ConstraintError, ~r/node_config_revisions_node_id_revision_index/, fn ->
      Repo.insert!(NodeConfigRevision.changeset(%NodeConfigRevision{}, attrs))
    end
  end

  test "the two documents are numbered independently of each other", %{node: node} do
    # A render that moves only the config writes a config revision and no
    # world revision (Reading 3), so the two counters drift apart on purpose.
    assert %{revision: 1} =
             Repo.insert!(
               WorldRevision.changeset(%WorldRevision{}, %{
                 node_id: node.id,
                 revision: 1,
                 renderer_version: 1,
                 rendered: %{}
               })
             )

    for revision <- 1..3 do
      assert %{revision: ^revision} =
               Repo.insert!(
                 NodeConfigRevision.changeset(%NodeConfigRevision{}, %{
                   node_id: node.id,
                   revision: revision,
                   renderer_version: 1,
                   rendered: %{}
                 })
               )
    end
  end

  test "a change seq names one row, installation-wide", %{node: node} do
    attrs = %{seq: 1, node_id: node.id, world_revision: 1}

    assert %Change{seq: 1} = Repo.insert!(Change.changeset(%Change{}, attrs))

    assert_raise Ecto.ConstraintError, ~r/overlay_changes_pkey/, fn ->
      Repo.insert!(Change.changeset(%Change{}, attrs))
    end
  end

  test "every row records when it was written, without being told", %{node: node} do
    world =
      Repo.insert!(
        WorldRevision.changeset(%WorldRevision{}, %{
          node_id: node.id,
          revision: 1,
          renderer_version: 1,
          rendered: %{}
        })
      )

    change =
      Repo.insert!(Change.changeset(%Change{}, %{seq: 1, node_id: node.id, world_revision: 1}))

    # `at` is the database's, read back on write: retention reads it, and a
    # clock the writer chose is a clock a writer can get wrong. It is `now()`,
    # which is the TRANSACTION's clock — so a World and the change announcing
    # it are stamped identically, and no retention pass can split the pair.
    assert %DateTime{} = world.at
    assert change.at == world.at
  end

  test "the rows go when the node goes", %{node: node} do
    Repo.insert!(
      WorldRevision.changeset(%WorldRevision{}, %{
        node_id: node.id,
        revision: 1,
        renderer_version: 1,
        rendered: %{}
      })
    )

    Repo.insert!(
      NodeConfigRevision.changeset(%NodeConfigRevision{}, %{
        node_id: node.id,
        revision: 1,
        renderer_version: 1,
        rendered: %{}
      })
    )

    Repo.insert!(Change.changeset(%Change{}, %{seq: 1, node_id: node.id, world_revision: 1}))

    Repo.delete!(Repo.get!(Node, node.id))

    assert Repo.aggregate(WorldRevision, :count) == 0
    assert Repo.aggregate(NodeConfigRevision, :count) == 0
    assert Repo.aggregate(Change, :count) == 0
  end

  test "none of the three is append-only", %{node: node} do
    # Retention deletes from all three (design §3: latest revision per node
    # plus 30 days; `overlay_changes` compacts to the latest seq per node).
    # A `gentility_append_only` trigger here would make that impossible, which
    # is the point of asserting it rather than reading the migration.
    world =
      Repo.insert!(
        WorldRevision.changeset(%WorldRevision{}, %{
          node_id: node.id,
          revision: 1,
          renderer_version: 1,
          rendered: %{}
        })
      )

    change =
      Repo.insert!(Change.changeset(%Change{}, %{seq: 1, node_id: node.id, world_revision: 1}))

    assert %WorldRevision{} = Repo.delete!(world)
    assert %Change{} = Repo.delete!(change)
  end
end
