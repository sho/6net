defmodule Sixnet.Overlay.PolicySaveConcurrencyTest do
  @moduledoc """
  The save of a policy beside what else happens to its network, on connections
  of their own.

  A save reads the network, runs the policy's tests on what it read, and only
  then takes the policy lock and writes. The tests may take eight seconds. What
  a sandboxed test cannot show, because it has one connection:

    * that nobody waits for them: a device is revoked, and another policy
      saved, while they run;
    * what a save does when its tests are done and the network is no longer as
      they were told it was.

  A save is stopped here in the middle of its tests, by the clock it asks. So
  this runs unsandboxed and deletes what it committed.
  """

  use ExUnit.Case, async: false

  import Ecto.Query
  import Sixnet.OverlayFixtures
  import Sixnet.Unboxed, only: [discard_commits_on_exit: 0]

  alias Ecto.Adapters.SQL.Sandbox
  alias Sixnet.Actor
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.NetworkPolicyEvent
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.Nodes
  alias Sixnet.Overlay.Policies
  alias Sixnet.Overlay.Policy.Tester
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Overlay.Roster
  alias Sixnet.Repo
  alias Sixnet.Subjects.Subject
  alias Sixnet.TracedCalls

  setup do
    discard_commits_on_exit()
    Req.Test.set_req_test_to_shared()
    stub_head!()
    scope = unboxed(fn -> overlay_scope_fixture() end)
    id = scope.network_id

    on_exit(fn ->
      unboxed(fn ->
        nodes =
          Repo.all(
            from(n in Node,
              join: g in NodeGrant,
              on: g.node_id == n.id,
              where: g.organization_id == ^id,
              select: {n.id, n.machine_id}
            )
          )

        {nodes, machines} = Enum.unzip(nodes)
        Repo.delete_all(from(n in Node, where: n.id in ^nodes))
        Repo.delete_all(from(o in Network, where: o.id == ^id))
        Repo.delete_all(from(s in Subject, where: s.id in ^machines))
      end)
    end)

    unboxed(fn ->
      {db, db_grant} = machine_node_fixture(scope)
      {web, _grant} = machine_node_fixture(scope)

      %{network: Repo.get!(Network, id), db: db, web: web, db_name: db_grant.dns_label}
    end)
  end

  describe "while the tests of a save run" do
    test "a device is revoked, and the save is then written for the devices there are", ctx do
      saving = save_stopped_in_its_tests(ctx)
      assert locks() == 0
      assert open_transactions() == 0

      # The revocation takes the policy lock, and is done before the save is.
      assert {:ok, _revoked} = revoke(ctx.db)
      refute active?(ctx, ctx.db)
      assert Process.alive?(saving.pid)
      before = last_render()

      # Its tests go on with the device they were given, and hold.
      assert {:ok, %{revision: 1}, %{tests_passed: 1}} = go_on(saving, 0)
      assert policy(ctx).raw_policy == document(ctx)
      assert rendered_since(before) == [ctx.web.id]
    end

    # As long as a run may take, and the revocation is not told of it.
    test "a device is revoked, and the save is then refused for its time", ctx do
      saving = save_stopped_in_its_tests(ctx)
      assert {:ok, _revoked} = revoke(ctx.db)
      refute active?(ctx, ctx.db)

      assert {:error, {:invalid_policy, [%{code: "tests_out_of_time"}]}} =
               go_on(saving, Tester.budget_ms())

      assert policy(ctx).revision == 0
      assert events(ctx) == 0
    end

    test "another save is written, and is the policy in force until the first is", ctx do
      saving = save_stopped_in_its_tests(ctx)
      assert {:ok, %{revision: 1}, _said} = unboxed(fn -> save(ctx, "{}") end)
      assert policy(ctx).raw_policy == "{}"

      assert {:ok, %{revision: 2}, _said} = go_on(saving, 0)
      assert policy(ctx).raw_policy == document(ctx)
    end

    test "another save is written, and the first is refused if it named what it replaces", ctx do
      saving = save_stopped_in_its_tests(ctx, expected_etag: "empty")
      assert {:ok, saved, _said} = unboxed(fn -> save(ctx, "{}") end)

      assert go_on(saving, 0) == {:error, :etag_mismatch}
      assert policy(ctx).etag == saved.etag
      assert events(ctx) == 1
    end

    test "the network is closed, and the save writes nothing", ctx do
      saving = save_stopped_in_its_tests(ctx)
      assert {:ok, _closed} = unboxed(fn -> Roster.close_network(ctx.network) end)

      assert go_on(saving, 0) == {:error, :organization_closed}
      assert policy(ctx).revision == 0
      assert events(ctx) == 0
    end
  end

  # A device is revoked between two statements of the reading. It is in what
  # both of them found, as it was in the network when the first was asked.
  test "a policy is checked against the network of one moment", ctx do
    test = self()
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:sixnet, :repo, :query],
        fn _event, _measured, %{source: source}, _config ->
          if Process.get(:reading) == test and source == "node_grants" do
            Process.put(:reading, :read)
            {:ok, _revoked} = Task.await(Task.async(fn -> revoke(ctx.db) end))
          end
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    unboxed(fn ->
      Process.put(:reading, test)

      seen =
        TracedCalls.during([{Tester, :run, 3}], fn ->
          assert {:ok, %{tests_passed: 1}} = Policies.validate(ctx.network, document(ctx))
        end)

      assert [%{arguments: [_policy, _network, opts]}] = seen
      assert ctx.db.id in Enum.map(opts.grants, & &1.node_id)
      assert is_map_key(opts.claims, ctx.db.id)
    end)

    refute active?(ctx, ctx.db)
  end

  # ── A save, stopped ───────────────────────────────────────────────────────

  # One test, that a device which is there is reached on a port.
  defp document(ctx) do
    Jason.encode!(%{
      "tagOwners" => %{"tag:from" => ["*"]},
      "acls" => [
        %{"action" => "accept", "proto" => "tcp", "src" => ["*"], "dst" => ["*:443"]}
      ],
      "tests" => [%{"src" => "tag:from", "accept" => ["#{ctx.db_name}:443"]}]
    })
  end

  defp save(ctx, document, opts \\ []),
    do: Policies.set(Actor.system(:test), ctx.network, document, opts)

  # The third time a save asks what time it is, its test has begun.
  defp save_stopped_in_its_tests(ctx, opts \\ []) do
    test = self()

    clock = fn ->
      asked = Process.get(:asked, 0) + 1
      Process.put(:asked, asked)

      if asked == 3 do
        send(test, {:stopped, self()})

        receive do
          {:go_on, now} -> Process.put(:now, now)
        after
          20_000 -> raise "never told to go on"
        end
      end

      Process.get(:now, 0)
    end

    saving =
      Task.async(fn -> unboxed(fn -> save(ctx, document(ctx), [{:clock, clock} | opts]) end) end)

    pid = saving.pid
    assert_receive {:stopped, ^pid}, 10_000
    saving
  end

  defp go_on(saving, now) do
    send(saving.pid, {:go_on, now})
    Task.await(saving, 20_000)
  end

  defp revoke(node), do: unboxed(fn -> Nodes.revoke(Actor.system(:test), node, "lost") end)

  # ── What is there ─────────────────────────────────────────────────────────

  defp policy(ctx), do: unboxed(fn -> Policies.get(ctx.network.id) end)

  defp active?(ctx, node),
    do: unboxed(fn -> ctx.network.id in Grants.active_organization_ids(node.id) end)

  defp events(ctx) do
    unboxed(fn ->
      Repo.aggregate(
        from(e in NetworkPolicyEvent, where: e.organization_id == ^ctx.network.id),
        :count
      )
    end)
  end

  defp last_render, do: unboxed(fn -> Repo.aggregate(Oban.Job, :max, :id) || 0 end)

  defp rendered_since(job) do
    worker = inspect(RenderWorker)

    unboxed(fn ->
      Repo.all(
        from(j in Oban.Job, where: j.id > ^job and j.worker == ^worker, select: j.args["node_id"])
      )
    end)
  end

  defp locks do
    count("""
    SELECT count(*) FROM pg_locks
    WHERE locktype = 'advisory'
      AND database = (SELECT oid FROM pg_database WHERE datname = current_database())
    """)
  end

  # Of the others: this question is asked in none.
  defp open_transactions do
    count("""
    SELECT count(*) FROM pg_stat_activity
    WHERE datname = current_database() AND pid <> pg_backend_pid()
      AND state LIKE 'idle in transaction%'
    """)
  end

  defp count(sql) do
    unboxed(fn ->
      %{rows: [[count]]} = Repo.query!(sql)
      count
    end)
  end

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)
end
