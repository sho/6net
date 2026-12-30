defmodule SixnetWeb.Api.PolicyKeyConcurrencyTest do
  @moduledoc """
  A policy's save and its `Idempotency-Key`, on connections of their own.

  The answer commits with the policy. So a save that stops the moment it has
  committed is answered from its key, and one whose key another call has taken
  over writes nothing. A sandboxed test commits nothing and has one connection,
  so this runs unsandboxed and deletes what it committed.

  So do the counts of the renders a save queues: a render joins a job its own
  transaction queued, and in a sandbox every transaction is the same one.
  """

  use SixnetWeb.ConnCase, async: false

  import Ecto.Query
  import Sixnet.OrgLinkFixtures
  import Sixnet.Unboxed, only: [discard_commits_on_exit: 0]
  import SixnetWeb.ApiHelpers

  alias Ecto.Adapters.SQL.Sandbox
  alias Sixnet.Actor
  alias Sixnet.Idempotency.Key
  alias Sixnet.Overlay.CAKey
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.NetworkPolicy
  alias Sixnet.Overlay.NetworkPolicyEvent
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.OrgLinks
  alias Sixnet.Overlay.Grants.Slot
  alias Sixnet.Overlay.Policies
  alias Sixnet.Overlay.Renders
  alias Sixnet.Repo
  alias Sixnet.Subjects.Subject
  alias Sixnet.Tenants.Tenant

  # A World carries the platform's root, and the first one rendered mints it.
  @made [Node, Network, Subject, Tenant, CAKey]

  setup do
    discard_commits_on_exit()
    Req.Test.set_req_test_to_shared()

    # Nothing else commits while this runs, so what is new is this test's. The
    # platform's network is seeded and stays, so what a place there gives it is
    # put back as it was.
    platform = from(n in Network, where: n.id == ^Network.platform_id())

    {before, prefix} =
      unboxed(fn ->
        {Map.new(@made, &{&1, ids(&1)}), Repo.one(select(platform, [n], n.overlay_prefix))}
      end)

    on_exit(fn ->
      unboxed(fn ->
        for made <- @made, do: Repo.delete_all(from(r in made, where: r.id not in ^before[made]))
        Repo.delete_all(from(s in Slot, where: s.organization_id == ^Network.platform_id()))
        Repo.update_all(platform, set: [overlay_prefix: prefix])
      end)
    end)

    ctx = unboxed(fn -> linked!() end)
    Map.put(ctx, :revision, revision(ctx))
  end

  describe "a save stopped the moment it has committed" do
    test "is answered from its key, and has queued who its exports reach", ctx do
      document = String.replace(exported(ctx), "tcp:5432", "tcp:5433")
      jobs = unboxed(&queued/0)
      stop_once_written(ctx, document)

      assert revision(ctx) == ctx.revision + 1
      queued = for {_job, node} <- unboxed(&queued/0) -- jobs, do: node
      assert hd(ctx.hosts) in queued
      assert ctx.ada_laptop in queued

      # That one is in the consumer alone. The policy's event is not of its
      # network, so the reconciler does not find it owed a render, and no guest
      # has changed, so the sweep has nothing to queue it for.
      stale = unboxed(fn -> Renders.stale_node_ids(slack_seconds: 0) end)
      assert hd(ctx.hosts) in stale
      refute ctx.ada_laptop in stale

      assert_answered_from_the_key(ctx, document)
    end

    test "is answered from its key, and the sweep ends the guests it no longer exports", ctx do
      stop_once_written(ctx, export_nothing())
      assert_answered_from_the_key(ctx, export_nothing())
      assert guest_status(ctx) == :active

      assert %{ended: 1, refused: 0, failed: 0} =
               unboxed(fn -> OrgLinks.sweep(Actor.system(:test)) end)

      assert guest_status(ctx) == :inactive
    end
  end

  # What the partner exports is read before anything is written, and cannot be.
  test "a save that ended in a 500 and wrote nothing leaves its key free", ctx do
    exports = from(p in NetworkPolicy, where: p.organization_id == ^ctx.partner)
    mended = unboxed(fn -> Repo.one!(exports) end).parsed_policy

    set = fn parsed ->
      unboxed(fn -> Repo.update_all(exports, set: [parsed_policy: parsed]) end)
    end

    revision = revision(ctx, ctx.acme)

    # The same document again, and then another.
    set.(%{"exports" => [%{"to" => ctx.acme_org.slug}]})

    for document <- [~s({"acls": []}), ~s({"acls": []}), "{}"] do
      assert_error_sent(500, fn -> unboxed(fn -> save(ctx, document, ctx.acme) end) end)
      refute unboxed(fn -> Repo.exists?(Key) end)
    end

    set.(mended)
    first = unboxed(fn -> save(ctx, "{}", ctx.acme) end)
    assert json_response(first, 200)["revision"] == revision + 1
    assert Plug.Conn.get_resp_header(first, "idempotency-replayed") == []

    again = unboxed(fn -> save(ctx, "{}", ctx.acme) end)
    assert again.resp_body == first.resp_body
    assert Plug.Conn.get_resp_header(again, "idempotency-replayed") == ["true"]
  end

  # By an actor whose name the policy's event would have, so it is turned down
  # in the transaction that writes the policy.
  test "a save refused for text the database does not hold leaves its key free", ctx do
    named = Map.put(acting(ctx.ops_id), "x-sixnet-actor-display", "O\0ps")
    before = {revision(ctx), events(ctx)}

    refused = unboxed(fn -> save(ctx, "{}", ctx.partner, named) end)
    assert json_response(refused, 422) == %{"error" => "invalid"}
    refute unboxed(fn -> Repo.exists?(Key) end)
    assert {revision(ctx), events(ctx)} == before

    saved = unboxed(fn -> save(ctx, "{}") end)
    assert json_response(saved, 200)["revision"] == ctx.revision + 1
    assert Plug.Conn.get_resp_header(saved, "idempotency-replayed") == []
    assert_answered_from_the_key(ctx, "{}")
  end

  describe "a save queues" do
    test "each node of both ends once, where no guest changes", ctx do
      document = String.replace(exported(ctx), "tcp:5432", "tcp:5433")
      renders = renders_of(ctx, document)
      assert Enum.uniq(Map.values(renders)) == [1]

      # The provider's own, its gateway among them, and the consumer's.
      placed = Enum.uniq(placed(ctx.partner) ++ placed(ctx.acme))
      assert Enum.sort(Map.keys(renders)) == Enum.sort(placed)
      assert ctx.ada_laptop in placed(ctx.acme)
      assert hd(ctx.hosts) in placed(ctx.partner)
      assert guest_status(ctx) == :active
    end

    # A guest ends after the save, in a transaction of its own, so what it
    # changes is queued with it.
    test "the consumer's again with the end of a guest", ctx do
      renders = renders_of(ctx, export_nothing())
      assert guest_status(ctx) == :inactive
      assert renders[ctx.ada_laptop] == 2
      assert renders[hd(ctx.hosts)] == 2

      for node <- placed(ctx.partner) -- [hd(ctx.hosts)], do: assert(renders[node] == 1)
    end
  end

  # The first is held before it writes for longer than its claim lasts.
  test "a save whose key another call has taken over writes nothing, and says so", ctx do
    first = held_in_its_reading(fn -> save(ctx, "{}") end)
    unboxed(fn -> age_claims(301) end)

    second = unboxed(fn -> save(ctx, "{}") end)
    assert %{"revision" => revision} = json_response(second, 200)
    assert revision == ctx.revision + 1

    send(first.pid, :go_on)
    refused = Task.await(first, 20_000)
    assert json_response(refused, 409) == %{"error" => "idempotency_key_in_use"}

    assert revision(ctx) == revision
    assert events(ctx) == revision

    # Sent again, it is given what the other was.
    assert_answered_from_the_key(ctx, "{}")
    assert unboxed(fn -> save(ctx, "{}") end).resp_body == second.resp_body
  end

  # ── Saves ─────────────────────────────────────────────────────────────────

  defp save(ctx, document, network \\ nil, headers \\ %{}) do
    path = "/networks/#{network || ctx.partner}/policy"
    headers = Map.put(headers, "idempotency-key", "one")
    call(ctx.cred, :put, path, %{policy: document}, headers)
  end

  defp assert_answered_from_the_key(ctx, document) do
    {revision, events} = {revision(ctx), events(ctx)}
    conn = unboxed(fn -> save(ctx, document) end)

    assert %{
             "policy" => ^document,
             "revision" => ^revision,
             "etag" => _,
             "updated_at" => _,
             "tests_passed" => 0,
             "warnings" => _
           } = json_response(conn, 200)

    assert Plug.Conn.get_resp_header(conn, "idempotency-replayed") == ["true"]
    assert {revision(ctx), events(ctx)} == {revision, events}
  end

  # The commit of the claim comes first, so it is the one after the event.
  defp stop_once_written(ctx, document) do
    committed? = fn meta ->
      if meta.query =~ ~s(INSERT INTO "network_policy_events"), do: Process.put(:written, true)
      meta.query == "commit" and Process.get(:written, false)
    end

    stopped_at(committed?, fn -> unboxed(fn -> save(ctx, document) end) end)
  end

  # Its key is claimed by then, and no lock is held.
  defp held_in_its_reading(call) do
    test = self()
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:sixnet, :repo, :query],
        fn _event, _measured, %{source: source}, _config ->
          if source == "node_grants" and Process.get(handler) == :armed do
            Process.put(handler, :spent)
            send(test, {:held, self()})

            receive do
              :go_on -> :ok
            after
              20_000 -> raise "never told to go on"
            end
          end
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    held =
      Task.async(fn ->
        Process.put(handler, :armed)
        unboxed(call)
      end)

    pid = held.pid
    assert_receive {:held, ^pid}, 10_000
    held
  end

  # ── What is there ─────────────────────────────────────────────────────────

  # How many renders of each node saving this queues.
  defp renders_of(ctx, document) do
    jobs = unboxed(&queued/0)
    assert json_response(unboxed(fn -> save(ctx, document) end), 200)
    Enum.frequencies(for {_job, node} <- unboxed(&queued/0) -- jobs, do: node)
  end

  # The nodes with a place there.
  defp placed(network) do
    active = from(g in NodeGrant, where: g.organization_id == ^network and g.status == :active)
    unboxed(fn -> Repo.all(select(active, [g], g.node_id)) end)
  end

  defp exported(ctx), do: unboxed(fn -> Policies.get(ctx.partner).raw_policy end)

  defp revision(ctx, network \\ nil),
    do: unboxed(fn -> Policies.get(network || ctx.partner).revision end)

  defp events(ctx) do
    written = from(e in NetworkPolicyEvent, where: e.organization_id == ^ctx.partner)
    unboxed(fn -> Repo.aggregate(written, :count) end)
  end

  defp guest_status(%{guests: [guest]}), do: unboxed(fn -> Repo.reload!(guest).status end)

  defp age_claims(seconds) do
    Repo.update_all(Key, set: [claimed_at: DateTime.add(DateTime.utc_now(), -seconds)])
  end

  defp ids(schema), do: Repo.all(from(r in schema, select: r.id))
  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)
end
