defmodule Sixnet.Overlay.GrantWorkerTest do
  @moduledoc """
  `GrantWorker` — the after-commit job a first registration enqueues to grant a
  node its place, off the head's synchronous register callback.

  What is proved here is the job's own contract: the transactional outbox (it
  rolls back with its registration and commits with it), the idempotent,
  revoke-safe work it delegates to `Grants.ensure/4` (a revoked or gone node is
  `:obsolete` → `:ok`, no retry), the causation it threads from the `registered`
  event to the `granted` one, and that a render running before the grant still
  converges once the grant lands. `Sixnet.Overlay.EnrollmentFlowTest` proves
  the deferral from the register side.
  """

  use Sixnet.DataCase, async: true
  use Oban.Testing, repo: Sixnet.Repo

  import Sixnet.OverlayFixtures

  alias Sixnet.Ledger
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Overlay.EnrollmentEvent
  alias Sixnet.Overlay.EnrollmentFlow
  alias Sixnet.Overlay.GrantWorker
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeGrantEvent
  alias Sixnet.Overlay.Nodes
  alias Sixnet.Overlay.Render.Store
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Overlay.WorldRevision

  setup do
    %{scope: overlay_scope_fixture()}
  end

  defp unique, do: System.unique_integer([:positive])

  # A node enrolled but never granted — the pending shape the worker meets.
  defp ungranted_node(%{scope: scope}) do
    {:ok, node} =
      Overlay.enroll_node(scope, %{
        name: "node-#{unique()}",
        user_id: scope.id,
        head_node_id: "hn-#{unique()}"
      })

    node
  end

  defp args(node, %{scope: scope}, registered_event_id \\ nil) do
    %{
      node_id: node.id,
      organization_id: scope.network_id,
      registered_event_id: registered_event_id
    }
  end

  defp grant_of(node, %{scope: scope}),
    do: Repo.get_by(NodeGrant, node_id: node.id, organization_id: scope.network_id)

  describe "perform/1" do
    test "grants an ungranted active node", ctx do
      _gw = gateway_fixture(ctx.scope)
      node = ungranted_node(ctx)

      assert :ok = perform_job(GrantWorker, args(node, ctx))
      assert %NodeGrant{status: :active} = grant_of(node, ctx)
    end

    test "an already-granted node is a no-op, still :ok", ctx do
      _gw = gateway_fixture(ctx.scope)
      node = ungranted_node(ctx)

      assert :ok = perform_job(GrantWorker, args(node, ctx))
      grant = grant_of(node, ctx)

      # Idempotent: a retry appends nothing and the same row stands.
      assert :ok = perform_job(GrantWorker, args(node, ctx))
      assert grant_of(node, ctx).id == grant.id
    end

    test "a revoked node is :obsolete, mapped to :ok, and left ungranted", ctx do
      _gw = gateway_fixture(ctx.scope)
      node = ungranted_node(ctx)

      {:ok, _revoked} = Nodes.revoke(ctx.scope, node, "seized")

      # `:obsolete` is a job that is done, not one that failed — so `:ok`, no
      # retry, and no grant.
      assert :ok = perform_job(GrantWorker, args(node, ctx))
      refute grant_of(node, ctx)
    end

    test "a node whose row is gone is :ok, not a crash", ctx do
      # The registration this was owed for rolled back, or the row was deleted.
      gone = %{node_id: UUIDv7.generate(), organization_id: ctx.scope.network_id}

      assert :ok = perform_job(GrantWorker, gone)
    end
  end

  describe "perform/1 for a person's node" do
    test "a person with no live membership there is given nothing, and it costs no prefix", ctx do
      node = ungranted_node(ctx)
      elsewhere = Sixnet.AccountsFixtures.organization_fixture()

      assert :ok = perform_job(GrantWorker, %{args(node, ctx) | organization_id: elsewhere.id})

      refute Repo.get_by(NodeGrant, node_id: node.id, organization_id: elsewhere.id)
      assert is_nil(Repo.reload!(elsewhere).overlay_prefix)
    end

    test "a grant an admin ended is not brought back", ctx do
      node = ungranted_node(ctx)
      assert :ok = perform_job(GrantWorker, args(node, ctx))

      {:ok, _ended} =
        Overlay.deactivate_address(ctx.scope, grant_of(node, ctx), "taken off the network")

      assert :ok = perform_job(GrantWorker, args(node, ctx))
      assert %NodeGrant{status: :inactive} = grant_of(node, ctx)
    end
  end

  describe "transactional outbox" do
    test "the enqueue rolls back with its transaction", ctx do
      node = ungranted_node(ctx)

      assert {:error, :boom} =
               Repo.transact(fn ->
                 {:ok, _job} = GrantWorker.enqueue(node.id, ctx.scope.network_id, nil)
                 {:error, :boom}
               end)

      refute_enqueued(worker: GrantWorker, args: %{"node_id" => node.id})
    end

    test "the enqueue commits with its transaction", ctx do
      node = ungranted_node(ctx)

      assert {:ok, :done} =
               Repo.transact(fn ->
                 {:ok, _job} = GrantWorker.enqueue(node.id, ctx.scope.network_id, nil)
                 {:ok, :done}
               end)

      assert_enqueued(worker: GrantWorker, args: %{"node_id" => node.id})
    end
  end

  test "the granted event's causation is the registered event the worker carries", ctx do
    _gw = gateway_fixture(ctx.scope)

    enrollment = issued(ctx.scope)

    assert {:ok, %{node_id: node_id}} = EnrollmentFlow.register(callback(enrollment))

    # The `registered` event the enqueue carried.
    registered =
      Repo.one!(
        from(e in EnrollmentEvent,
          where: e.enrollment_id == ^enrollment.id and e.kind == "registered"
        )
      )

    Oban.drain_queue(queue: :overlay, with_recursion: true, with_safety: false)

    grant = Repo.get_by!(NodeGrant, node_id: node_id, organization_id: ctx.scope.network_id)

    [granted] =
      NodeGrantEvent.ledger_spec()
      |> Ledger.stream(grant.id, Repo, organization_id: ctx.scope.network_id)
      |> Enum.filter(&(&1.kind == "granted"))

    assert granted.causation_id == registered.id
  end

  test "a render that runs before the grant still converges once the grant lands", ctx do
    _gw = gateway_fixture(ctx.scope)
    node = ungranted_node(ctx)

    # A render while the node is ungranted writes nothing (it is `:ungranted`).
    assert :ok = perform_job(RenderWorker, %{"node_id" => node.id})
    refute Store.latest_world(node.id)

    # The grant, then the render it enqueues: the World lands regardless of the
    # earlier no-op pass.
    assert :ok = perform_job(GrantWorker, args(node, ctx))
    Oban.drain_queue(queue: :overlay, with_recursion: true, with_safety: false)

    assert %WorldRevision{revision: 1} = Store.latest_world(node.id)
  end

  test "two organizations for one node are two jobs, one organization twice is one", %{
    scope: scope
  } do
    second = Sixnet.AccountsFixtures.organization_fixture()
    {node, _grant} = user_node_fixture(scope)
    event_id = Ecto.UUID.generate()

    {:ok, _} = GrantWorker.enqueue(node.id, scope.network_id, event_id)
    {:ok, _} = GrantWorker.enqueue(node.id, second.id, event_id)
    {:ok, _} = GrantWorker.enqueue(node.id, second.id, event_id)

    assert length(
             Enum.filter(all_enqueued(worker: GrantWorker), &(&1.args["node_id"] == node.id))
           ) == 2
  end

  test "without a gateway the grant lands but no World is rendered", ctx do
    node = ungranted_node(ctx)

    assert :ok = perform_job(GrantWorker, args(node, ctx))
    Oban.drain_queue(queue: :overlay, with_recursion: true, with_safety: false)

    # Granted, but the tenant has no gateway, so the render is `:awaiting_gateway`
    # and there is nothing honest to write.
    assert %NodeGrant{status: :active} = grant_of(node, ctx)
    refute Store.latest_world(node.id)
  end

  defp issued(scope) do
    {:ok, enrollment} =
      Overlay.mint_enrollment(scope, %{user_id: scope.id, nonce_hash: "sha256:#{unique()}"})

    {:ok, enrollment} =
      Overlay.issue_enrollment(
        scope,
        enrollment,
        "pk-#{unique()}",
        DateTime.add(DateTime.utc_now(), 600, :second)
      )

    enrollment
  end

  defp callback(%Enrollment{} = enrollment) do
    %{
      preauth_key_id: enrollment.preauth_key_id,
      node_key: "nodekey:#{unique()}",
      machine_key: "mkey:#{unique()}",
      head_node_id: "hn-#{unique()}"
    }
  end
end
