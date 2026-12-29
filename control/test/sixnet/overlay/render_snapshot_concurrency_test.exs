defmodule Sixnet.Overlay.RenderSnapshotConcurrencyTest do
  @moduledoc """
  A render reads one moment, whatever commits while it reads
  (`Sixnet.Overlay.RenderWorker`, "One moment").

  Each test commits a change on another connection between two statements of a
  render. The documents the render stores are then those of a render that ran
  with nothing going on, before the change or after a part of it that had
  committed by itself, and the render after it has the whole change.

  The sandbox cannot show it. A change made there is made in the render's own
  transaction, which sees its own writes at any isolation. So this runs
  unsandboxed and deletes what it committed.

  What a tenant is answered of a node's documents is held to the same
  (`Sixnet.Api.Inspection.world/4`).
  """

  use ExUnit.Case, async: false

  import Ecto.Query
  import Sixnet.AccountsFixtures
  import Sixnet.OverlayFixtures
  import Sixnet.Unboxed

  alias Ecto.Adapters.SQL.Sandbox
  alias Sixnet.Actor
  alias Sixnet.Api
  alias Sixnet.HeldRenderLock
  alias Sixnet.Overlay
  alias Sixnet.Overlay.CAKey
  alias Sixnet.Overlay.GatewayMove
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Grants.Slot
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.Nodes
  alias Sixnet.Overlay.Platform
  alias Sixnet.Overlay.Policies
  alias Sixnet.Overlay.Render.Store
  alias Sixnet.Overlay.RenderMark
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Overlay.TenantRevision
  alias Sixnet.Overlay.TenantRevisionMark
  alias Sixnet.Repo
  alias Sixnet.Snapshot
  alias Sixnet.Subjects.Subject
  alias Sixnet.Tenants
  alias Sixnet.Tenants.Tenant

  # A render says each time that a tenant has no login origin.
  @moduletag capture_log: true

  @step {__MODULE__, :step}
  @port 7_000
  @render_lock "hashtextextended('overlay:render', 0)"

  # The installation's gateway is `new`. Two networks, of two tenants, have
  # `old` for theirs, and a service each.
  setup do
    discard_commits_on_exit()
    Req.Test.set_req_test_to_shared()
    stub_head!()

    # Nothing else commits while an unboxed test runs, so what this made is
    # whatever was not there before.
    platform = Network.platform_id()

    was =
      unboxed(fn ->
        %{
          nodes: Repo.all(from(n in Node, select: n.id)),
          subjects: Repo.all(from(s in Subject, select: s.id)),
          networks: Repo.all(from(n in Network, select: n.id)),
          tenants: Repo.all(from(t in Tenant, select: t.id)),
          prefix: Repo.one(from(n in Network, where: n.id == ^platform, select: n.overlay_prefix))
        }
      end)

    on_exit(fn ->
      unboxed(fn ->
        # A tenant's numbers name their node with no foreign key.
        Repo.delete_all(from(r in TenantRevision, where: r.node_id not in ^was.nodes))
        Repo.delete_all(from(m in TenantRevisionMark, where: m.node_id not in ^was.nodes))
        Repo.delete_all(from(n in Node, where: n.id not in ^was.nodes))
        Repo.delete_all(from(s in Subject, where: s.id not in ^was.subjects))
        Repo.delete_all(from(n in Network, where: n.id not in ^was.networks))
        Repo.delete_all(from(t in Tenant, where: t.id not in ^was.tenants))
        Repo.delete_all(from(s in Slot, where: s.organization_id == ^platform))
        Repo.delete_all(CAKey)

        Repo.update_all(from(n in Network, where: n.id == ^platform),
          set: [overlay_prefix: was.prefix]
        )
      end)
    end)

    :ok =
      :telemetry.attach(@step, [:sixnet, :repo, :query], &__MODULE__.step/4, nil)

    on_exit(fn -> :telemetry.detach(@step) end)

    unboxed(fn ->
      scope = overlay_scope_fixture()
      platform = platform_scope(scope)
      %{node: new} = gateway_fixture(platform)

      machine = machine_fixture(%{organization: system_org_fixture()})
      before = %{name: "gateway-one", machine_id: machine.id, head_node_id: "hn-#{unique()}"}
      {:ok, old} = Overlay.enroll_node(platform, before)

      elsewhere = overlay_scope_fixture()
      {laptop, _grant} = user_node_fixture(scope)

      [{one, server}, {two, _far}] =
        for tenant <- [scope, elsewhere] do
          network = Repo.get!(Network, tenant.network_id)
          {host, _grant} = machine_node_fixture(tenant)
          {:ok, _placed} = Platform.place_gateway(actor(), old, network)

          {:ok, service} =
            Overlay.declare_service(tenant, host, %{
              organization_id: network.id,
              kind: :api,
              port: 8_443,
              destination: nil
            })

          {:ok, _service} = Overlay.approve_service(tenant, service, "ours")
          {network, host}
        end

      %{scope: scope, old: old, new: new, laptop: laptop, server: server, one: one, two: two}
    end)
  end

  describe "a network that is moved from one gateway to another between two reads" do
    test "is in the new gateway's documents from the next render, and this one is as it was",
         %{new: new, one: one, two: two} do
      unboxed(fn -> out_of(one) end)
      before = render!(new)
      cancel_waiting()

      # The places are read, and then the network is given, with a path to its
      # service.
      assert during(new, &(&1 =~ ~s(FROM "node_grants")), fn -> out_of(two) end) == before

      # The job the move queued was not taken for one this render had seen.
      assert waiting(new) > 0
      later = render!(new)
      assert length(later.world["addresses"]) == length(before.world["addresses"]) + 1
      assert waiting(new) == 0
      assert render!(new) == later
    end

    test "is in the old gateway's documents until the next render",
         %{old: old, two: two} do
      before = render!(old)
      cancel_waiting()

      assert during(old, &(&1 =~ ~s(FROM "node_services")), fn -> out_of(two) end) == before
      assert waiting(old) > 0
      later = render!(old)
      assert later != before
      assert render!(old) == later
    end
  end

  # After each statement of a render in turn, so that no pair of its reads is
  # left out.
  describe "a change that commits after any one statement of a render" do
    test "is in both documents or in neither: a network closed", %{old: old, two: two} do
      swept(old, [fn -> {:ok, _} = Overlay.close_network(two) end], [
        fn -> {:ok, _} = Overlay.reopen_network(Repo.get!(Network, two.id)) end
      ])
    end

    # The laptop is never let in: the policy that lets the tag in is gone
    # before the laptop has the tag.
    test "opens nothing that was never open: a tag given once a policy no longer names it",
         %{server: server, laptop: laptop, one: one} do
      policy = fn ports ->
        {:ok, _policy, _warnings} =
          Policies.set(actor(), one, """
          {"tagOwners": {"tag:in": ["*"]},
           "grants": [{"src": ["tag:in"], "dst": ["*"], "ip": ["tcp:#{ports}"]}]}
          """)
      end

      tags = fn tags -> {:ok, _grant} = Grants.set_tags(actor(), laptop.id, one.id, tags) end

      unboxed(fn -> policy.(@port) end)

      seen =
        swept(
          server,
          [fn -> policy.(@port + 1) end, fn -> tags.(["tag:in"]) end],
          [fn -> tags.([]) end, fn -> policy.(@port) end]
        )

      refute Enum.any?(seen, &opens?(&1.world, @port))

      # And the port is one a World would say was open.
      unboxed(fn -> tags.(["tag:in"]) end)
      assert opens?(render!(server).world, @port)
    end

    test "is in what a tenant is shown of its home or not: its network closed",
         %{laptop: laptop, one: one} do
      shown = fn -> unboxed(fn -> RenderWorker.home_alone(laptop.id, one.tenant_id) end) end
      open = shown.()
      assert %{"gateway" => %{"address" => _address}} = open

      closed = %{"gateway" => nil, "egress" => nil}

      after_each_statement(
        shown,
        fn ->
          {:ok, _} = Overlay.close_network(one)
        end,
        fn seen ->
          assert seen in [open, closed]
          assert shown.() == closed
          unboxed(fn -> {:ok, _} = Overlay.reopen_network(Repo.get!(Network, one.id)) end)
        end
      )
    end
  end

  # After each statement of the answer in turn, as of a render.
  describe "a change that commits after any one statement of what a tenant is answered" do
    setup %{old: old} do
      [mine, theirs] = for name <- ~w(mine theirs), do: tenant!(name, old)
      %{mine: mine, theirs: theirs}
    end

    test "is in the whole answer or in none of it: a network the device is given a place in",
         %{old: old, mine: mine} do
      gains_networks(old, mine, device!(mine))
    end

    test "is in the whole answer or in none of it where another tenant has the device too",
         %{old: old, mine: mine, theirs: theirs} do
      device = device!(mine)
      unboxed(fn -> claimed!(theirs, device) end)
      gains_networks(old, mine, device)
    end

    # The answer goes by whether another has the device, and by what is stored
    # for it once another has. A claim is never undone, so each is of a device
    # of its own.
    test "is in the whole answer or in none of it: another tenant's claim on the device",
         %{mine: mine, theirs: theirs} do
      # The change is made in a process of its own.
      {:ok, devices} = Agent.start_link(fn -> nil end)

      fresh = fn ->
        device = device!(mine)
        before = answer(mine, device)
        Agent.update(devices, fn _last -> {device, before} end)
      end

      current = fn -> Agent.get(devices, & &1) end
      fresh.()

      after_each_statement(
        fn -> answer(mine, elem(current.(), 0)) end,
        fn -> claimed!(theirs, elem(current.(), 0)) end,
        fn seen ->
          {device, before} = current.()
          later = answer(mine, device)
          assert later != before
          assert seen in [before, later]
          fresh.()
        end
      )
    end
  end

  describe "the render lock" do
    # The wait for it is over before the moment is fixed. A render that read
    # from before its wait would number its World as the last one did.
    test "is waited for before the moment: what its last holder wrote is read",
         %{old: old} do
      render!(old)
      holder = HeldRenderLock.hold()
      rendering = Task.async(fn -> render!(old) end)
      assert Task.yield(rendering, 300) == nil

      # Written while the render waits, as the holder of the lock would.
      unboxed(fn ->
        Repo.query!(
          "INSERT INTO world_revisions (node_id, revision, renderer_version, rendered) " <>
            "SELECT node_id, revision + 1, renderer_version, '{}' FROM world_revisions " <>
            "WHERE node_id = $1 ORDER BY revision DESC LIMIT 1",
          [Ecto.UUID.dump!(old.id)]
        )
      end)

      written = revision(old)
      HeldRenderLock.let_go(holder)
      Task.await(rendering, 20_000)
      assert revision(old) == written + 1
    end

    test "is given back by a render that raises", %{old: old} do
      assert_raise RuntimeError, "half way", fn ->
        unboxed(fn -> Store.locked_snapshot(fn _at -> raise "half way" end) end)
      end

      HeldRenderLock.let_go(HeldRenderLock.hold())
      assert %{world: %{}} = render!(old)
    end

    # The holder lets go and cancels the wait in one statement, so the lock is
    # the render's before the cancel arrives. A cancel that arrives once the
    # wait is over cancels nothing, and it is done again.
    test "is given back by a render whose wait for it is cancelled as it is had", %{old: old} do
      cancelled =
        Enum.find(1..50, fn _ ->
          holder = lock_session()
          asked = in_session(holder, "SELECT pg_advisory_lock(#{@render_lock})")
          assert [[_void]] = asked

          waiter = rendering_session(old)
          assert eventually(fn -> waits?(waiter.session) end)

          in_session(
            holder,
            "SELECT pg_advisory_unlock(#{@render_lock}), pg_cancel_backend(#{waiter.session})"
          )

          outcome = Task.await(waiter.task, 20_000)
          assert eventually(fn -> render_lock_holders() == [] end)
          end_session(holder)
          match?(%Postgrex.Error{postgres: %{code: :query_canceled}}, outcome)
        end)

      assert cancelled
      assert %{world: %{}} = render!(old)
    end

    test "is let go with its session where the unlock is not answered as one", %{old: old} do
      test = self()

      # The body gives the lock back itself, so the unlock after it finds none.
      unboxed(fn ->
        Store.locked_snapshot(fn _at ->
          %{rows: [[session, true]]} =
            Repo.query!("SELECT pg_backend_pid(), pg_advisory_unlock(#{@render_lock})")

          send(test, {:session, session})
          {:ok, nil}
        end)
      end)

      assert_receive {:session, session}
      assert eventually(fn -> not session?(session) end)
      assert %{world: %{}} = render!(old)
    end

    test "is not taken inside a transaction, whose moment may be before it" do
      unboxed(fn ->
        Repo.transaction(fn ->
          assert_raise ArgumentError, fn -> Store.locked_snapshot(fn _at -> {:ok, nil} end) end
        end)
      end)
    end
  end

  describe "a row a render writes, changed since its moment" do
    test "has the render made again from the start, and written once",
         %{old: old, two: two} do
      render!(old)
      unboxed(fn -> {:ok, _} = Overlay.close_network(two) end)
      written = revision(old)

      assert {:ok, 2} = attempts(old, 1)
      assert revision(old) == written + 1
      stored = documents(old)
      assert render!(old) == stored
    end

    test "every time, is raised after the third, with nothing written",
         %{old: old, two: two} do
      render!(old)
      unboxed(fn -> {:ok, _} = Overlay.close_network(two) end)
      written = revision(old)

      assert {%Postgrex.Error{postgres: %{code: :serialization_failure}}, 3} = attempts(old, 9)
      assert revision(old) == written
      HeldRenderLock.let_go(HeldRenderLock.hold())
    end
  end

  test "a snapshot asked for inside a transaction reads as that transaction does" do
    isolation = fn ->
      %{rows: [[level]]} = Repo.query!("SHOW transaction_isolation")
      {:ok, level}
    end

    unboxed(fn ->
      assert Snapshot.transact(isolation) == {:ok, "repeatable read"}

      assert Repo.transaction(fn -> Snapshot.transact(isolation) end) ==
               {:ok, {:ok, "read committed"}}
    end)
  end

  # ── A change between two statements ───────────────────────────────────────

  # Attached to every query of the repository, and does something only in a
  # process that has put a step: a function of the statement that has just
  # run. What a step commits it commits elsewhere.
  def step(_event, _measurements, %{query: query}, _config) do
    if step = Process.get(@step), do: step.(query)
  end

  defp stepped(step, fun) do
    Process.put(@step, step)
    result = fun.()
    Process.delete(@step)
    result
  end

  defp elsewhere(fun), do: Task.await(Task.async(fn -> unboxed(fun) end), 20_000)

  # The documents of a render during which `change` commits, after the first
  # statement that `after?` picks.
  defp during(node, after?, change) do
    stepped(
      fn query ->
        if Process.get(:changed) != true and after?.(query) do
          Process.put(:changed, true)
          elsewhere(change)
        end
      end,
      fn -> perform!(node) end
    )

    assert Process.delete(:changed)
    documents(node)
  end

  # Runs `fun` once for each of its statements, with `change` committed after
  # that one, and gives each answer to `check`, which puts things back.
  defp after_each_statement(fun, change, check, nth \\ 1) do
    Process.put(:ran, 0)

    answer =
      stepped(
        fn query ->
          # A transaction's own statements read nothing.
          if query not in ["begin", "commit", "rollback"] do
            ran = Process.get(:ran) + 1
            Process.put(:ran, ran)
            if ran == nth, do: elsewhere(change)
          end
        end,
        fun
      )

    if Process.get(:ran) >= nth do
      [check.(answer) | after_each_statement(fun, change, check, nth + 1)]
    else
      # The last pass changed nothing, and there were statements to change it
      # after.
      assert nth > 5
      []
    end
  end

  # What a render of the node stores with `steps` committed after each of its
  # statements in turn: always the documents of a quiet render before them,
  # between two of them or after them. And the render after it stores the last.
  # `back` undoes the steps. Answers everything that was stored.
  defp swept(node, steps, back) do
    truths =
      [render!(node)] ++
        for step <- steps do
          unboxed(step)
          render!(node)
        end

    Enum.each(back, &unboxed/1)
    assert render!(node) == hd(truths)
    assert List.last(truths) != hd(truths)

    after_each_statement(
      fn -> render!(node) end,
      fn -> Enum.each(steps, & &1.()) end,
      fn stored ->
        assert stored in truths
        assert render!(node) == List.last(truths)
        Enum.each(back, &unboxed/1)
        assert render!(node) == hd(truths)
        stored
      end
    )
  end

  # A render with its mark changed elsewhere after the clock, in the first
  # `times` tries at it: what it came to, and how many tries it made.
  defp attempts(node, times) do
    Process.put(:tries, 0)

    outcome =
      stepped(
        fn query ->
          cond do
            query =~ "ISOLATION LEVEL" ->
              Process.put(:tries, Process.get(:tries) + 1)

            query =~ ~s(FROM "node_grants") and Process.get(:marked) != Process.get(:tries) and
                Process.get(:tries) <= times ->
              Process.put(:marked, Process.get(:tries))
              mark = from(mark in RenderMark, where: mark.node_id == ^node.id)
              elsewhere(fn -> Repo.update_all(mark, set: [outcome: :unchanged]) end)

            true ->
              :ok
          end
        end,
        fn ->
          try do
            perform!(node)
          rescue
            error in Postgrex.Error -> error
          end
        end
      )

    if outcome == :ok, do: {:ok, Process.get(:tries)}, else: {outcome, Process.get(:tries)}
  end

  # ── The render lock's sessions ────────────────────────────────────────────

  # A session of its own, which runs what it is sent.
  defp lock_session do
    Task.async(fn ->
      unboxed(fn ->
        Stream.repeatedly(fn ->
          receive do
            {:run, from, sql} -> send(from, {:ran, Repo.query!(sql).rows})
            :done -> :done
          end
        end)
        |> Enum.find(&(&1 == :done))
      end)
    end)
  end

  defp in_session(session, sql) do
    send(session.pid, {:run, self(), sql})
    assert_receive {:ran, rows}, 10_000
    rows
  end

  defp end_session(session) do
    send(session.pid, :done)
    Task.await(session)
  end

  # A render, the database's id of the session it runs in, and what it came to.
  defp rendering_session(node) do
    test = self()

    task =
      Task.async(fn ->
        unboxed(fn ->
          %{rows: [[session]]} = Repo.query!("SELECT pg_backend_pid()")
          send(test, {:renders_in, session})

          try do
            RenderWorker.perform(%Oban.Job{id: 0, args: %{"node_id" => node.id}})
          rescue
            error in Postgrex.Error -> error
          end
        end)
      end)

    assert_receive {:renders_in, session}, 10_000
    %{task: task, session: session}
  end

  defp waits?(session), do: [session] in advisory_locks("NOT granted")

  # Nothing else holds an advisory lock while an unboxed test runs.
  defp render_lock_holders, do: advisory_locks("granted")

  defp advisory_locks(which) do
    unboxed(fn ->
      Repo.query!("""
      SELECT pid FROM pg_locks WHERE locktype = 'advisory' AND #{which}
        AND database = (SELECT oid FROM pg_database WHERE datname = current_database())
      """).rows
    end)
  end

  defp session?(session) do
    unboxed(fn ->
      Repo.query!("SELECT 1 FROM pg_stat_activity WHERE pid = $1", [session]).rows != []
    end)
  end

  defp eventually(check),
    do: Enum.any?(1..400, fn _ -> check.() or Process.sleep(10) != :ok end)

  # ── What the tests do and read ────────────────────────────────────────────

  defp out_of(network) do
    {:ok, %{steps: [%{result: :removed}]}} = GatewayMove.out_of(network.id)
  end

  # A tenant with a network and a person in it.
  defp tenant!(name, gateway) do
    {:ok, tenant, _credential} = unboxed(fn -> Tenants.create("#{name}-#{unique()}") end)
    person = UUIDv7.generate()
    unboxed(fn -> {:ok, _person} = Api.put_person(tenant, person, %{"label" => name}) end)

    %{
      tenant: tenant,
      person: person,
      network: unboxed(fn -> joined!(tenant, person, gateway) end)
    }
  end

  # Another network of the tenant's, with the person in it.
  defp joined!(tenant, person, gateway) do
    id = UUIDv7.generate()
    names = %{"name" => "Network", "slug" => "net-#{unique()}"}
    {:ok, :created, network} = Api.put_network(tenant, id, names)
    {:ok, _membership} = Api.add_member(tenant, id, person)
    {:ok, _placed} = Platform.place_gateway(actor(), gateway, network)
    Repo.get!(Network, id)
  end

  # A device of the person's in the tenant's network, with its documents.
  defp device!(%{person: person, network: network}) do
    unboxed(fn ->
      owner = %{name: "box", head_node_id: "hn-#{unique()}", user_id: person}
      {:ok, device} = Overlay.enroll_node(acting_in(network), owner)
      placed!(device, network)
      device
    end)
  end

  defp placed!(device, network) do
    {:ok, _grant} = Overlay.grant_address(acting_in(network), device, network)
    rendered!(device)
  end

  # The device is the other tenant's as well, and is rendered with its place there.
  defp claimed!(%{person: person, network: network}, device) do
    {:ok, _node} = Nodes.claim(acting_in(network), device, %{name: "box", user_id: person})
    placed!(device, network)
  end

  defp acting_in(network), do: Actor.system(:test, network_id: network.id)

  # What the tenant is answered of the device's documents.
  defp answer(%{tenant: tenant, network: network}, device, revision \\ nil) do
    unboxed(fn ->
      {:ok, documents} = Api.Inspection.world(tenant, network.id, device.id, revision)
      documents
    end)
  end

  # Each answer is the one from before the tenant's new network or the one from
  # after it, and the World it gave a number to is the one of that number. The
  # network is closed again before the next: a place more is a read more.
  defp gains_networks(gateway, mine, device) do
    truth = fn -> answer(mine, device) end
    placed = fn documents -> length(documents.world.rendered["addresses"]) end
    first = truth.()

    after_each_statement(
      truth,
      fn -> placed!(device, joined!(mine.tenant, mine.person, gateway)) end,
      fn seen ->
        later = truth.()
        assert answer(mine, device, to_string(seen.world.revision)).world == seen.world
        unboxed(fn -> left!(mine, device) end)
        {seen, later, truth.()}
      end
    )
    |> Enum.reduce(first, fn {seen, later, closed}, before ->
      assert placed.(later) == placed.(before) + 1
      assert seen in [before, later]
      closed
    end)
  end

  # Every network of the tenant's but its first is closed.
  defp left!(%{tenant: tenant, network: network}, device) do
    others =
      from(n in Network,
        where: n.tenant_id == ^tenant.id and n.id != ^network.id and is_nil(n.closed_at)
      )

    for other <- Repo.all(others), do: {:ok, _closed} = Overlay.close_network(other)
    rendered!(device)
  end

  defp perform!(node), do: unboxed(fn -> rendered!(node) end)

  # A job no queue has, which is in no table.
  defp rendered!(node),
    do: :ok = RenderWorker.perform(%Oban.Job{id: 0, args: %{"node_id" => node.id}})

  defp render!(node) do
    perform!(node)
    documents(node)
  end

  defp documents(node) do
    unboxed(fn ->
      %{
        world: Map.delete(Store.latest_world(node.id).rendered, "revision"),
        config: Map.delete(Store.latest_config(node.id).rendered, "revision")
      }
    end)
  end

  defp revision(node), do: unboxed(fn -> Store.latest_world(node.id).revision end)

  # Whether a rule of a policy's, which are the ranged ones, has the port.
  defp opens?(world, port) do
    Enum.any?(world["filters"], fn rule ->
      Enum.any?(Map.get(rule, "port_ranges", []), fn [from, to] -> port in from..to end)
    end)
  end

  defp waiting_jobs do
    from(job in Oban.Job,
      where: job.worker == ^inspect(RenderWorker) and job.state == "available"
    )
  end

  defp waiting(node) do
    unboxed(fn ->
      waiting_jobs()
      |> where([job], fragment("?->>'node_id'", job.args) == ^node.id)
      |> Repo.aggregate(:count)
    end)
  end

  defp cancel_waiting,
    do: unboxed(fn -> Repo.update_all(waiting_jobs(), set: [state: "cancelled"]) end)

  defp actor, do: Actor.system(:test, network_id: Network.platform_id())
  defp unique, do: System.unique_integer([:positive])
  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)
end
