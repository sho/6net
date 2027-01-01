defmodule Sixnet.Overlay.RevocationTest do
  @moduledoc """
  `Overlay.revoke_runtime/1`: node, runtime token and reach grants end together,
  inside master §4's two-second SLA; the head is told out of band and its
  refusal is survivable; and revoking twice is a no-op.

  And `Overlay.revoke_node/4`, the other door onto the same fact: a machine's
  node is forgotten on the head exactly as a runtime's is, through the shared
  transactional `Sixnet.Overlay.HeadRemovalWorker` job.

  The head is `Sixnet.Overlay.Head.Client`, a Req-based client, stubbed with
  `Req.Test.stub` the way `Sixnet.Overlay.EnrollmentCreateTest` stubs it —
  `delete_node/2` is a `DELETE /api/v1/node/{head_node_id}`.
  """

  use Sixnet.DataCase, async: false
  use Oban.Testing, repo: Sixnet.Repo

  import ExUnit.CaptureLog
  import Sixnet.AccountsFixtures
  import Sixnet.OverlayFixtures

  alias Sixnet.Overlay
  alias Sixnet.Overlay.Head.Client
  alias Sixnet.Overlay.HeadRemovalWorker
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.ReachGrant
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Overlay.RuntimeToken
  alias Sixnet.Repo

  test "revoking a runtime deletes the node on the head, kills the token and the grants" do
    ctx = running_case_runtime_fixture()
    test_pid = self()

    Req.Test.stub(Client, fn conn ->
      assert conn.method == "DELETE"
      assert conn.request_path == "/api/v1/node/#{ctx.node.head_node_id}"
      send(test_pid, :head_deleted)
      Plug.Conn.send_resp(conn, 200, "{}")
    end)

    assert {:ok, %{node: _node}} = Overlay.revoke_runtime(ctx.runtime)

    refute_received :head_deleted
    assert_enqueued(worker: HeadRemovalWorker, args: %{node_id: ctx.node.id})
    assert :ok = perform_job(HeadRemovalWorker, %{node_id: ctx.node.id})
    assert_received :head_deleted

    assert %Node{status: :revoked} = Repo.reload!(ctx.node)
    assert %RuntimeToken{revoked_at: %DateTime{}} = Repo.reload!(ctx.token)
    assert %ReachGrant{status: :revoked} = Repo.reload!(ctx.reach_grant)
  end

  test "revocation completes within the 2 second SLA" do
    ctx = running_case_runtime_fixture()
    Req.Test.stub(Client, fn conn -> Plug.Conn.send_resp(conn, 200, "{}") end)

    {elapsed_us, {:ok, _}} = :timer.tc(fn -> Overlay.revoke_runtime(ctx.runtime) end)

    assert elapsed_us < 2_000_000,
           "revocation took #{div(elapsed_us, 1000)} ms; master §4 requires < 2 s"
  end

  test "a head that refuses the delete still revokes locally and leaves the render behind" do
    ctx = running_case_runtime_fixture()
    Req.Test.stub(Client, fn conn -> Plug.Conn.send_resp(conn, 502, "no") end)

    # The refusal is survivable but not silent — the operator gets a breadcrumb
    # that the head still holds a node whose address is already dead.
    log =
      capture_log(fn ->
        assert {:ok, %{node: _node}} = Overlay.revoke_runtime(ctx.runtime)
      end)

    assert own_lines(log) == []
    assert {:error, {:head, 502, _}} = perform_job(HeadRemovalWorker, %{node_id: ctx.node.id})

    # The truth is Sixnet's; the head is a cache (design §4). The local
    # revocation stands and the render enqueued in the same transaction
    # reconverges the head.
    assert %Node{status: :revoked} = Repo.reload!(ctx.node)
    assert_enqueued(worker: RenderWorker, args: %{node_id: ctx.node.id})
  end

  test "revoking twice is a no-op, not an error" do
    ctx = running_case_runtime_fixture()
    Req.Test.stub(Client, fn conn -> Plug.Conn.send_resp(conn, 200, "{}") end)

    assert {:ok, %{node: _node}} = Overlay.revoke_runtime(ctx.runtime)
    assert {:ok, :already_revoked} = Overlay.revoke_runtime(ctx.runtime)
  end

  test "a node of a closed organization can still withdraw itself" do
    scope = overlay_scope_fixture()
    {node, _grant, credential} = credentialled_node_fixture(scope)

    mark_organization_closed(network_of(scope))

    assert {:ok, :revoked} = Overlay.self_revoke_node(node.id, credential)
    assert %Node{status: :revoked} = Repo.reload!(node)
  end

  test "unknown and malformed self-revoke ids still verify a credential" do
    parent = self()
    tracer = spawn_link(fn -> collect_verifications(parent, 0) end)
    target = {Sixnet.Overlay.Credentials, :verify, 2}
    Code.ensure_loaded!(Sixnet.Overlay.Credentials)
    assert :erlang.trace_pattern(target, true, [:local]) == 1
    :erlang.trace(self(), true, [:call, {:tracer, tracer}])
    on_exit(fn -> :erlang.trace_pattern(target, false, [:local]) end)

    for id <- [UUIDv7.generate(), "not-a-uuid"] do
      assert {:error, :unauthorized} = Overlay.self_revoke_node(id, "wrong")
    end

    :erlang.trace(self(), false, [:call])
    delivery = :erlang.trace_delivered(self())
    assert_receive {:trace_delivered, _, ^delivery}
    send(tracer, :count)
    assert_receive {:verification_count, 2}
  end

  defp collect_verifications(parent, count) do
    receive do
      {:trace, _, :call, _} -> collect_verifications(parent, count + 1)
      :count -> send(parent, {:verification_count, count})
    end
  end

  test "machine deletion with no head configured still commits and announces disconnect" do
    scope = overlay_scope_fixture()
    {node, _grant} = machine_node_fixture(scope)
    machine = Repo.get!(Sixnet.Subjects.Subject, node.machine_id)
    previous = Application.fetch_env!(:sixnet, Sixnet.Overlay.Head)
    on_exit(fn -> Application.put_env(:sixnet, Sixnet.Overlay.Head, previous) end)
    Application.put_env(:sixnet, Sixnet.Overlay.Head, [])
    Sixnet.Overlay.Connections.subscribe(node.id)

    log =
      capture_log(fn ->
        assert {:ok, deleted} = Sixnet.Overlay.remove_machine(scope, machine)
        assert deleted.removed_at
      end)

    assert_received {:node_connection, :credential_revoked}
    assert Repo.reload!(node).status == :revoked
    assert_enqueued(worker: Sixnet.Overlay.HeadRemovalWorker, args: %{node_id: node.id})
    assert own_lines(log) == []

    assert capture_log(fn ->
             assert :ok = perform_job(HeadRemovalWorker, %{node_id: node.id})
           end) =~ "head not configured"
  end

  test "the platform's own machine is told of at home, with an address and without" do
    scope = overlay_scope_fixture()
    {%{machine_id: placed}, _grant} = machine_node_fixture(scope)

    %{id: placeless, tenant_id: nil, organization_id: home} =
      machine_fixture(%{organization: network_of(scope)})

    attrs = %{machine_id: placeless, name: "new", head_node_id: "hn-new"}
    {:ok, _node} = Overlay.enroll_node(scope, attrs)
    Sixnet.Events.subscribe(home)

    for id <- [placed, placeless] do
      assert {:ok, _} = Overlay.remove_machine(scope, Repo.get!(Sixnet.Subjects.Subject, id))
      assert_received {:resource_changed, %{table: "nodes"}}
    end
  end

  describe "revoke_node/4 — the machine door" do
    setup do
      %{scope: overlay_scope_fixture()}
    end

    test "tells the head to forget the node, the way a runtime revocation does", ctx do
      {node, _grant} = machine_node_fixture(ctx.scope)
      test_pid = self()

      Req.Test.stub(Client, fn conn ->
        assert conn.method == "DELETE"
        assert conn.request_path == "/api/v1/node/#{node.head_node_id}"
        send(test_pid, :head_deleted)
        Plug.Conn.send_resp(conn, 200, "{}")
      end)

      assert {:ok, %Node{status: :revoked}} =
               Overlay.revoke_node(
                 ctx.scope,
                 node,
                 network_of(ctx.scope),
                 "the server was seized"
               )

      refute_received :head_deleted
      assert :ok = perform_job(HeadRemovalWorker, %{node_id: node.id})
      assert_received :head_deleted
    end

    test "a node the head never registered is nothing to forget", ctx do
      machine = machine_fixture(%{organization: network_of(ctx.scope)})

      {node, _grant} =
        granted_node_fixture(ctx.scope, %{machine_id: machine.id, head_node_id: nil})

      Req.Test.stub(Client, fn _conn ->
        flunk("a node with no head_node_id must not dial the head")
      end)

      assert {:ok, %Node{status: :revoked}} =
               Overlay.revoke_node(ctx.scope, node, network_of(ctx.scope), "never joined")
    end

    test "a head that refuses leaves the revocation standing, and says so", ctx do
      {node, _grant} = machine_node_fixture(ctx.scope)
      Req.Test.stub(Client, fn conn -> Plug.Conn.send_resp(conn, 503, "no") end)

      log =
        capture_log(fn ->
          assert {:ok, %Node{status: :revoked}} =
                   Overlay.revoke_node(
                     ctx.scope,
                     node,
                     network_of(ctx.scope),
                     "the laptop was lost"
                   )
        end)

      # capture_log hears every process: another test's DB-target pool can log
      # its own failed reconnect here. Only a line of ours counts.
      assert own_lines(log) == []
      assert {:error, {:head, 503, _}} = perform_job(HeadRemovalWorker, %{node_id: node.id})

      # The truth is Sixnet's; the head is a cache (design §4).
      assert %Node{status: :revoked} = Repo.reload!(node)
      assert_enqueued(worker: RenderWorker, args: %{node_id: node.id})
    end
  end

  defp own_lines(log) do
    log
    |> String.split("\n", trim: true)
    |> Enum.reject(&String.contains?(&1, "Postgrex.Protocol"))
  end
end
