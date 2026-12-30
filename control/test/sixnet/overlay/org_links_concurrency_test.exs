defmodule Sixnet.Overlay.OrgLinksConcurrencyTest do
  @moduledoc """
  A link's revocation, and the close of its provider, across real
  transactions, on connections of their own.

  Four things a sandboxed test cannot show, because it has one connection
  and one transaction:

    * that a revoke is all or nothing. Stopped before its commit it has
      changed nothing; stopped the moment it has committed, the link is
      revoked, its guests are ended and the renders are in the queue.
    * that a guest asked for while a revoke is under way does not outlive it,
      and that the two do not deadlock. The guest's insert checks its foreign
      key on the link's row while holding the consumer's grant lock, and the
      revoke holds that row while it waits for that lock.
    * that the close of a provider's network queues the consumer's nodes in
      the transaction that closes it: none when the close does not commit,
      and all of them by its commit, with no moment between at which the
      network is closed and they are owed nothing.
    * that a network's places are given the names their events have, or a new
      one, all at once or not at all: beside another writer and beside a
      second command, with no other name seen on the way.

  So this runs unsandboxed and deletes what it committed.
  """

  use ExUnit.Case, async: false

  import Ecto.Query
  import Sixnet.OverlayFixtures
  import Sixnet.Unboxed

  alias Ecto.Adapters.SQL.Sandbox
  alias Sixnet.Actor
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeGrantEvent
  alias Sixnet.Overlay.OrgLink
  alias Sixnet.Overlay.OrgLinks
  alias Sixnet.Overlay.Policies
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Overlay.Roster
  alias Sixnet.Repo
  alias Sixnet.Subjects.Subject

  setup do
    discard_commits_on_exit()
    Req.Test.set_req_test_to_shared()
    stub_head!()

    {provider_scope, consumer_scope} =
      unboxed(fn -> {overlay_scope_fixture(), overlay_scope_fixture()} end)

    # Registered before anything else is committed, and reading what to
    # delete from the database, so a setup that fails further down still
    # cleans up after itself.
    organizations = [provider_scope.network_id, consumer_scope.network_id]

    on_exit(fn ->
      unboxed(fn ->
        node_ids =
          Repo.all(
            from(g in NodeGrant, where: g.organization_id in ^organizations, select: g.node_id)
          )

        machine_ids = Repo.all(from(n in Node, where: n.id in ^node_ids, select: n.machine_id))

        Repo.delete_all(from(n in Node, where: n.id in ^node_ids))
        Repo.delete_all(from(o in Network, where: o.id in ^organizations))
        Repo.delete_all(from(s in Subject, where: s.id in ^machine_ids))
      end)
    end)

    ctx =
      unboxed(fn ->
        provider = Repo.get!(Network, provider_scope.network_id)
        consumer = Repo.get!(Network, consumer_scope.network_id)

        {db, _grant} = machine_node_fixture(provider_scope)
        {cache, _grant} = machine_node_fixture(provider_scope)
        {member, _grant} = machine_node_fixture(consumer_scope)

        {:ok, _policy, _checked} =
          Policies.set(actor(), provider, """
          { "exports": [ { "to": "#{consumer.slug}", "dst": ["*"], "ip": ["tcp:5432"] } ] }
          """)

        link =
          Repo.insert!(%OrgLink{
            provider_org_id: provider.id,
            consumer_org_id: consumer.id,
            status: :active,
            accepted_at: DateTime.utc_now()
          })

        :ok = OrgLinks.sync_link(actor(), link)

        # Exported like the others, and with no guest yet: nothing has synced
        # the link since it was enrolled.
        {late, _grant} = machine_node_fixture(provider_scope)

        %{
          provider: provider,
          consumer: consumer,
          link: link,
          db: db,
          cache: cache,
          late: late,
          member: member
        }
      end)

    assert guests(ctx) == %{ctx.db.id => :active, ctx.cache.id => :active}
    ctx
  end

  describe "a revoke is all or nothing" do
    test "stopped before it commits, it has changed nothing", ctx do
      jobs = renders()

      # Its status is written and its guests are ended by then, in a
      # transaction that never commits.
      killed_at(&(&1.query =~ "oban_jobs"), fn ->
        OrgLinks.revoke(actor(), ctx.provider, ctx.link.id)
      end)

      assert status(ctx.link) == :active
      assert guests(ctx) == %{ctx.db.id => :active, ctx.cache.id => :active}
      assert renders() == jobs
    end

    test "stopped the moment it has committed, it has done all of it", ctx do
      jobs = renders()

      killed_at(&(&1.query == "commit"), fn ->
        OrgLinks.revoke(actor(), ctx.provider, ctx.link.id)
      end)

      assert status(ctx.link) == :revoked
      assert guests(ctx) == %{ctx.db.id => :inactive, ctx.cache.id => :inactive}

      # Both ends, queued by the transaction that revoked the link: the
      # hosts whose guests it ended, the provider's exported node that had no
      # guest yet, and the consumer's own node.
      queued = renders() -- jobs
      assert ctx.db.id in queued
      assert ctx.cache.id in queued
      assert ctx.late.id in queued
      assert ctx.member.id in queued
    end
  end

  describe "the close of a provider's network, and its reopen" do
    test "stopped before it commits, it has closed nothing and queued nobody", ctx do
      jobs = renders()

      # The network is marked closed by then, in a transaction that never
      # commits.
      killed_at(&(&1.query =~ "oban_jobs"), fn -> Roster.close_network(ctx.provider) end)

      refute closed?(ctx.provider)
      assert renders() == jobs
    end

    test "stopped the moment it has committed, the consumer's node is in the queue", ctx do
      jobs = renders()

      killed_at(&(&1.query == "commit"), fn -> Roster.close_network(ctx.provider) end)

      assert closed?(ctx.provider)

      # The provider's own, as before, and the consumer's member with them.
      queued = renders() -- jobs
      assert ctx.db.id in queued
      assert ctx.member.id in queued

      # Nothing of the link is ended by it.
      assert status(ctx.link) == :active
      assert guests(ctx) == %{ctx.db.id => :active, ctx.cache.id => :active}
    end

    test "a reopen stopped the moment it has committed has queued it again", ctx do
      assert {:ok, _closed} = unboxed(fn -> Roster.close_network(ctx.provider) end)
      jobs = renders()

      killed_at(&(&1.query == "commit"), fn ->
        Roster.reopen_network(Repo.get!(Network, ctx.provider.id))
      end)

      refute closed?(ctx.provider)
      assert ctx.member.id in (renders() -- jobs)
    end
  end

  describe "a guest asked for while its link is being revoked" do
    test "made first, it is ended by the revoke, and neither waits for ever", ctx do
      # The guest's writer holds the consumer's grant lock and has read the
      # link as active. Its insert, which checks the link's row, is still to
      # come.
      making =
        paused_after(&(&1.source == "org_links"), fn ->
          Grants.ensure_link_guest(
            actor(),
            ctx.late.id,
            ctx.consumer,
            ctx.link.id,
            {"late", "provider"}
          )
        end)

      # The revoke takes the link's row and waits for that grant lock.
      revoking = Task.async(fn -> unboxed(fn -> revoke(ctx) end) end)
      assert eventually(fn -> waiting_for_advisory_lock() == 1 end)

      assert {:ok, %NodeGrant{status: :active}} = resume(making)
      assert {:ok, %OrgLink{status: :revoked}} = Task.await(revoking, 20_000)

      assert status(ctx.link) == :revoked

      assert guests(ctx) == %{
               ctx.db.id => :inactive,
               ctx.cache.id => :inactive,
               ctx.late.id => :inactive
             }
    end

    test "asked for once the revoke holds the lock, it is refused", ctx do
      # The revoke has written the link's status and holds the consumer's
      # grant lock, and is about to read the guests.
      revoking =
        paused_after(
          &(&1.source == "node_grants" and &1.query =~ ~s("link_id" = )),
          fn -> revoke(ctx) end
        )

      making =
        Task.async(fn ->
          unboxed(fn ->
            Grants.ensure_link_guest(
              actor(),
              ctx.late.id,
              ctx.consumer,
              ctx.link.id,
              {"late", "provider"}
            )
          end)
        end)

      assert eventually(fn -> waiting_for_advisory_lock() == 1 end)

      assert {:ok, %OrgLink{status: :revoked}} = resume(revoking)
      assert {:error, :link_not_active} = Task.await(making, 20_000)

      assert guests(ctx) == %{ctx.db.id => :inactive, ctx.cache.id => :inactive}
    end
  end

  describe "a network's places given the names their events have" do
    test "wait for a writer that holds the network's grant lock, and are then written", ctx do
      place = place_of(ctx, ctx.db)
      show!(place, "another")

      # Another writer of the network's places, with its lock and nothing else.
      holding =
        paused_after(&(&1.query =~ "pg_advisory_xact_lock"), fn ->
          Repo.transaction(fn -> Grants.lock_org(NodeGrantEvent, ctx.consumer.id) end)
        end)

      writing = Task.async(fn -> put_right(ctx) end)
      assert eventually(fn -> waiting_for_advisory_lock() == 1 end)

      assert {:ok, :ok} = resume(holding)
      assert {:ok, [%{now: name, holder: nil}]} = Task.await(writing, 20_000)
      assert name == place.dns_label
      assert shown(place) == place.dns_label
    end

    test "are given a new one once by two commands at the same moment", ctx do
      place = name_taken!(ctx)
      first = paused_after(&set_aside?/1, fn -> Grants.put_names_right(ctx.consumer) end)
      second = Task.async(fn -> put_right(ctx) end)
      assert eventually(fn -> waiting_for_advisory_lock() == 1 end)

      assert {:ok, [%{now: new}]} = resume(first)
      assert {:ok, []} = Task.await(second, 20_000)
      assert shown(place) == new
      assert kinds(place) == ["granted", "relabeled"]
    end

    test "are given a new one once by the command and a write after it", ctx do
      place = name_taken!(ctx)
      command = paused_after(&set_aside?/1, fn -> Grants.put_names_right(ctx.consumer) end)
      write = Task.async(fn -> unboxed(fn -> Grants.deactivate(actor(), place, "ended") end) end)
      assert eventually(fn -> waiting_for_advisory_lock() == 1 end)

      assert {:ok, [%{now: new}]} = resume(command)
      assert {:ok, %NodeGrant{status: :inactive, dns_label: ^new}} = Task.await(write, 20_000)
      assert kinds(place) == ["granted", "relabeled", "deactivated"]
    end

    test "are given a new one once by a write and the command after it", ctx do
      place = name_taken!(ctx)

      write =
        paused_after(&(&1.query =~ ~s(INSERT INTO "node_grant_events")), fn ->
          Grants.deactivate(actor(), place, "ended")
        end)

      command = Task.async(fn -> put_right(ctx) end)
      assert eventually(fn -> waiting_for_advisory_lock() == 1 end)

      assert {:ok, %NodeGrant{status: :inactive, dns_label: new}} = resume(write)
      assert new != place.dns_label
      assert {:ok, []} = Task.await(command, 20_000)
      assert shown(place) == new
      assert kinds(place) == ["granted", "relabeled", "deactivated"]
    end

    test "are seen by nobody else under any other name, in a ring of three", ctx do
      ring = for node <- [ctx.db, ctx.cache, ctx.member], do: place_of(ctx, node)
      for place <- ring, do: show!(place, "aside-#{place.host_index}")
      wrong = tl(Enum.map(ring, & &1.dns_label)) ++ [hd(ring).dns_label]
      for {place, name} <- Enum.zip(ring, wrong), do: show!(place, name)

      command = paused_after(&set_aside?/1, fn -> Grants.put_names_right(ctx.consumer) end)
      assert Enum.map(ring, &shown/1) == wrong

      assert {:ok, [_, _, _]} = resume(command)
      assert Enum.map(ring, &shown/1) == Enum.map(ring, & &1.dns_label)
      for place <- ring, do: assert(kinds(place) == ["granted"])
    end

    test "are as they were where it is stopped before it commits", ctx do
      place = name_taken!(ctx)
      jobs = renders()

      for stop? <- [&set_aside?/1, &(&1.query =~ "oban_jobs")] do
        killed_at(stop?, fn -> Grants.put_names_right(ctx.consumer) end)
        assert shown(place) == "another"
        assert kinds(place) == ["granted"]
        assert renders() == jobs
      end
    end

    defp put_right(ctx), do: unboxed(fn -> Grants.put_names_right(ctx.consumer) end)
    defp set_aside?(meta), do: meta.query =~ ~s(UPDATE "node_grants") and meta.query =~ "::text"

    defp place_of(ctx, node) do
      unboxed(fn ->
        Repo.get_by!(NodeGrant, node_id: node.id, organization_id: ctx.consumer.id)
      end)
    end

    defp show!(%NodeGrant{id: id}, name) do
      row = from(g in NodeGrant, where: g.id == ^id)
      {1, _} = unboxed(fn -> Repo.update_all(row, set: [dns_label: name]) end)
    end

    defp shown(%NodeGrant{id: id}), do: unboxed(fn -> Repo.get!(NodeGrant, id).dns_label end)

    defp kinds(%NodeGrant{id: id}) do
      events =
        from(e in NodeGrantEvent, where: e.node_grant_id == ^id, order_by: e.seq, select: e.kind)

      unboxed(fn -> Repo.all(events) end)
    end

    # The database's place shows another name than its events give it, and
    # another device in the network has that one.
    defp name_taken!(ctx) do
      place = place_of(ctx, ctx.db)
      show!(place, "another")

      unboxed(fn ->
        scope = Actor.system(:test, network_id: ctx.consumer.id)
        {_node, grant} = machine_node_fixture(scope, name: place.dns_label)
        assert grant.dns_label == place.dns_label
      end)

      place
    end
  end

  # ── What is committed ─────────────────────────────────────────────────────

  defp actor, do: Actor.system(:test)

  defp revoke(ctx), do: OrgLinks.revoke(actor(), ctx.provider, ctx.link.id)

  defp status(%OrgLink{id: id}), do: unboxed(fn -> Repo.get!(OrgLink, id).status end)

  defp closed?(%Network{id: id}),
    do: unboxed(fn -> Repo.get!(Network, id).closed_at != nil end)

  # Every guest in the consumer, by its node.
  defp guests(ctx) do
    unboxed(fn ->
      from(g in NodeGrant,
        where: g.organization_id == ^ctx.consumer.id and not is_nil(g.link_id),
        select: {g.node_id, g.status}
      )
      |> Repo.all()
      |> Map.new()
    end)
  end

  # The node of every render in the queue.
  defp renders do
    unboxed(fn ->
      Repo.all(
        from(job in Oban.Job,
          where: job.worker == ^inspect(RenderWorker),
          order_by: job.id,
          select: fragment("?->>'node_id'", job.args)
        )
      )
    end)
  end

  # ── Writers stopped part of the way ───────────────────────────────────────

  # Runs `fun` on a connection of its own and kills its process at the first
  # statement `stop?` accepts, once the database has answered it.
  defp killed_at(stop?, fun) do
    handler = attach(fn meta -> if stop?.(meta), do: Process.exit(self(), :kill) end)

    {pid, ref} =
      spawn_monitor(fn ->
        Process.put(handler, :armed)
        unboxed(fun)
      end)

    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 20_000
    # Its connection goes with it; wait for the database to have let go.
    assert eventually(fn -> open_transactions() == 0 end)
  end

  # Runs `fun` on a connection of its own and holds it at the first statement
  # `stop?` accepts, having told the test.
  defp paused_after(stop?, fun) do
    test = self()

    handler =
      attach(fn meta ->
        if stop?.(meta) do
          Process.put(Process.get(:handler), :spent)
          send(test, {:paused, self()})

          receive do
            :resume -> :ok
          after
            20_000 -> raise "never told to resume"
          end
        end
      end)

    task =
      Task.async(fn ->
        Process.put(:handler, handler)
        Process.put(handler, :armed)
        unboxed(fun)
      end)

    pid = task.pid
    assert_receive {:paused, ^pid}, 10_000
    task
  end

  defp resume(task) do
    send(task.pid, :resume)
    Task.await(task, 20_000)
  end

  # A handler that acts only in the process that armed it.
  defp attach(act) do
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:sixnet, :repo, :query],
        fn _event, _measurements, meta, _config ->
          if Process.get(handler) == :armed, do: act.(meta)
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)
    handler
  end

  defp waiting_for_advisory_lock do
    %{rows: [[count]]} =
      unboxed(fn ->
        Repo.query!("""
        SELECT count(*) FROM pg_locks
        WHERE locktype = 'advisory' AND NOT granted
          AND database = (SELECT oid FROM pg_database WHERE datname = current_database())
        """)
      end)

    count
  end

  # Transactions open in this database other than the one asking.
  defp open_transactions do
    %{rows: [[count]]} =
      unboxed(fn ->
        Repo.query!("""
        SELECT count(*) FROM pg_stat_activity
        WHERE datname = current_database() AND pid <> pg_backend_pid()
          AND state LIKE 'idle in transaction%'
        """)
      end)

    count
  end

  defp eventually(fun, tries \\ 200, _slept \\ :ok) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> eventually(fun, tries - 1, Process.sleep(25))
    end
  end

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)
end
