defmodule Sixnet.Overlay.LinkSweepWorkerTest do
  @moduledoc """
  The sweep brings the guests into line with the links, for what a writer
  left undone.

  Each of a link's writers commits and then makes or ends guests as a second
  step. Here each is stopped between the two, and one pass of the sweep does
  what the second step would have. Then what a pass must not do: write
  anything when there is nothing to repair, take a guest another link holds,
  or run without a bound.
  """

  use SixnetWeb.ConnCase, async: true
  use Oban.Testing, repo: Sixnet.Repo

  import Ecto.Query
  import ExUnit.CaptureLog
  import Sixnet.OrgLinkFixtures
  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.LinkSweepWorker
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.OrgLinks
  alias Sixnet.Overlay.Policies
  alias Sixnet.Repo

  @sweep [:sixnet, :overlay, :link_sweep]
  @refused [:sixnet, :overlay, :link_guest, :refused]

  defp actor, do: Actor.system(:test)

  defp sweep(opts \\ []), do: OrgLinks.sweep(Actor.system(:link_sweep), opts)

  defp status(%NodeGrant{id: id}), do: Repo.get!(NodeGrant, id).status

  # One telemetry event, sent to the test for as long as the test runs.
  defp listen(event) do
    test = self()
    name = {__MODULE__, make_ref()}

    :telemetry.attach(
      name,
      event,
      fn ^event, measurements, metadata, _config ->
        send(test, {event, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(name) end)
  end

  # The first statement of each writer's second step.
  defp syncing_the_provider?(meta) do
    meta.source == "org_links" and meta.query =~ ~s("provider_org_id" = ) and
      not (meta.query =~ "JOIN")
  end

  defp ending_the_exports?(meta),
    do: meta.source == "node_grants" and meta.query =~ ~s(JOIN "org_links")

  defp export_everything(ctx) do
    ~s({ "exports": [ { "to": "#{ctx.acme_org.slug}", "dst": ["*"], "ip": ["tcp:5432"] } ] })
  end

  describe "a pass with nothing to repair" do
    test "queues no render and writes no event" do
      ctx = linked!(hosts: 2)
      before = emptied_queue()
      events = grant_events()
      listen(@sweep)

      assert :ok = perform_job(LinkSweepWorker, %{})

      assert queued() == before
      assert grant_events() == events
      assert Repo.aggregate(Oban.Job, :count) == 0
      assert Enum.map(ctx.guests, &status/1) == [:active, :active]

      assert_received {@sweep, %{links: 1, made: 0, ended: 0, refused: 0, duration_ms: _},
                       %{next: nil}}
    end

    test "does nothing for a link that is revoked or only offered" do
      ctx = linked!()
      {:ok, _revoked} = OrgLinks.revoke(actor(), ctx.partner_org, ctx.link_id)
      {:ok, _offered, _token} = OrgLinks.offer(actor(), ctx.partner_org, ctx.acme_org.slug)
      events = grant_events()

      assert %{links: 0, made: 0, ended: 0, refused: 0, next: nil} = sweep()
      assert grant_events() == events
    end
  end

  describe "a link accepted whose guests were never made" do
    test "has them made by one pass, and both ends rendered" do
      ctx = linked!(hosts: 2)
      [db, cache] = ctx.hosts
      {:ok, _revoked} = OrgLinks.revoke(actor(), ctx.partner_org, ctx.link_id)

      # A second link between the same two, accepted by a process that is
      # stopped before it makes the guests.
      {:ok, _offered, token} = OrgLinks.offer(actor(), ctx.partner_org, ctx.acme_org.slug)

      stopped_at(
        fn meta -> meta.source == "network_policies" end,
        fn -> OrgLinks.accept(actor(), ctx.acme_org, token) end
      )

      [link] = OrgLinks.list(ctx.acme).incoming
      assert link.status == :active
      assert Enum.map(ctx.guests, &status/1) == [:inactive, :inactive]

      before = emptied_queue()
      listen(@sweep)

      assert :ok = perform_job(LinkSweepWorker, %{})

      assert Enum.map(ctx.guests, &status/1) == [:active, :active]
      assert Enum.map(ctx.guests, &Repo.get!(NodeGrant, &1.id).link_id) == [link.id, link.id]

      nodes = queued_since(before)
      assert db in nodes
      assert cache in nodes
      assert ctx.ada_laptop in nodes

      assert_received {@sweep, %{links: 1, made: 2, ended: 0, refused: 0}, _metadata}

      # And the next pass has nothing left to do.
      events = grant_events()
      assert %{made: 0, ended: 0, refused: 0} = sweep()
      assert grant_events() == events
    end
  end

  describe "an export withdrawn whose guest was never ended" do
    test "by a policy: one pass ends the guest and renders both ends" do
      ctx = linked!()
      [host] = ctx.hosts
      [guest] = ctx.guests

      stopped_at(&syncing_the_provider?/1, fn ->
        Policies.set(actor(), ctx.partner_org, export_nothing())
      end)

      assert status(guest) == :active
      before = emptied_queue()

      assert %{links: 1, made: 0, ended: 1, refused: 0} = sweep()

      assert status(guest) == :inactive
      nodes = queued_since(before)
      assert host in nodes
      assert ctx.ada_laptop in nodes
    end

    test "by the host losing its grant in the provider: one pass ends the guest" do
      ctx = linked!()
      [host] = ctx.hosts
      [guest] = ctx.guests
      own = grant(host, ctx.partner)

      stopped_at(&ending_the_exports?/1, fn -> Grants.deactivate(actor(), own, "test") end)

      assert grant(host, ctx.partner).status == :inactive
      assert status(guest) == :active
      before = emptied_queue()

      assert %{made: 0, ended: 1, refused: 0} = sweep()

      assert status(guest) == :inactive
      assert host in queued_since(before)
    end
  end

  describe "an export withdrawn whose guest cannot be ended" do
    test "is counted as refused by the sweep, and the guest is left for the next pass" do
      ctx = linked!()
      [guest] = ctx.guests

      stopped_at(&syncing_the_provider?/1, fn ->
        Policies.set(actor(), ctx.partner_org, export_nothing())
      end)

      spoil!(guest)
      listen(@refused)

      capture_log(fn -> assert %{links: 1, made: 0, ended: 0, refused: 1} = sweep() end)

      assert status(guest) == :active
      assert_received {@refused, %{count: 1}, %{source: :sweep, node_id: node_id}}
      assert node_id == guest.node_id

      mend!(guest)
      assert %{ended: 1, refused: 0} = sweep()
      assert status(guest) == :inactive
    end
  end

  describe "an export that moved with no sync at all" do
    test "a node granted into the provider that the export names gets its guest" do
      ctx = linked!()

      # Every node of the provider's, where the fixture's export names a tag.
      call!(ctx.cred, :put, "/networks/#{ctx.partner}/policy", 200, %{
        policy: export_everything(ctx)
      })

      newcomer = node!(ctx.partner, %{machine_id: machine!(ctx.cred, ctx.partner)})
      assert grant(newcomer, ctx.acme) == nil

      assert %{made: 1, refused: 0} = sweep()
      assert %NodeGrant{status: :active, link_id: link_id} = grant(newcomer, ctx.acme)
      assert link_id == ctx.link_id
    end
  end

  describe "a guest a revoke could not end" do
    test "is counted as refused for as long as it refuses, and ended by the pass after" do
      ctx = linked!(hosts: 2)
      [refusing, ended] = ctx.guests
      spoil!(refusing)
      capture_log(fn -> {:ok, _} = OrgLinks.revoke(actor(), ctx.partner_org, ctx.link_id) end)
      assert Enum.map([refusing, ended], &status/1) == [:active, :inactive]

      listen(@refused)

      log =
        capture_log([level: :error], fn ->
          assert %{links: 0, made: 0, ended: 0, refused: 1} = sweep()
        end)

      assert status(refusing) == :active
      assert log =~ "a link guest's write was refused (sweep)"
      assert log =~ "link=#{ctx.link_id}"
      assert log =~ "node=#{refusing.node_id}"

      assert_received {@refused, %{count: 1},
                       %{source: :sweep, link_id: link_id, node_id: node_id}}

      assert {link_id, node_id} == {ctx.link_id, refusing.node_id}

      mend!(refusing)
      before = emptied_queue()

      assert %{links: 0, made: 0, ended: 1, refused: 0} = sweep()

      assert status(refusing) == :inactive
      nodes = queued_since(before)
      assert refusing.node_id in nodes
      assert ctx.ada_laptop in nodes

      # Nothing is left for the pass after that.
      events = grant_events()
      assert %{ended: 0, refused: 0} = sweep()
      assert grant_events() == events
    end
  end

  describe "a node two providers export to one consumer" do
    test "keeps its guest under the link that holds it, pass after pass" do
      ctx = linked!()
      [host] = ctx.hosts
      [guest] = ctx.guests

      # A second provider that the same node belongs to, exporting all of its
      # nodes to the same consumer.
      second = network!(ctx.cred)
      second_org = Repo.get!(Network, second)
      {:ok, _grant} = Grants.grant(actor(), Repo.get!(Node, host), second_org)

      call!(ctx.cred, :put, "/networks/#{second}/policy", 200, %{policy: export_everything(ctx)})

      %{"link" => %{"id" => second_link}, "token" => token} =
        call!(ctx.cred, :post, "/networks/#{second}/links", 201, %{
          consumer_slug: ctx.acme_org.slug
        })

      call!(ctx.cred, :post, "/networks/#{ctx.acme}/links/accept", 200, %{token: token})

      # The accept's own sync left the guest to the first link.
      holder = Repo.get!(NodeGrant, guest.id).link_id
      assert holder == ctx.link_id
      refute holder == second_link

      events = grant_events()

      for _pass <- 1..3 do
        assert %{links: 2, made: 0, ended: 0, refused: 0} = sweep()
      end

      assert grant_events() == events
      assert Repo.get!(NodeGrant, guest.id).link_id == holder
      assert status(guest) == :active
    end
  end

  describe "a bounded pass" do
    setup do
      first = linked!()

      # A second and a third link into the same consumer.
      others = for _ <- 1..2, do: another_provider!(first)

      links = Enum.sort([first.link_id | Enum.map(others, & &1.link_id)])
      %{ctx: first, others: others, links: links}
    end

    test "takes the links in a ring, starting after the one the last pass stopped at", %{
      links: [one, two, three]
    } do
      assert %{links: 1, next: ^one} = sweep(links: 1)
      assert %{links: 1, next: ^two} = sweep(links: 1, after: one)
      assert %{links: 1, next: ^three} = sweep(links: 1, after: two)
      assert %{links: 1, next: ^one} = sweep(links: 1, after: three)

      assert %{links: 2, next: ^one} = sweep(links: 2, after: two)
      assert %{links: 3, next: nil} = sweep(links: 3, after: two)
      assert %{links: 3, next: nil} = sweep()
    end

    test "repairs only the links it took", %{ctx: ctx, others: others, links: links} do
      # Every link has a guest to make: a new node in each provider.
      newcomers =
        for provider <- [ctx.partner | Enum.map(others, & &1.provider)], into: %{} do
          {provider, node!(provider, %{machine_id: machine!(ctx.cred, provider)})}
        end

      # The fixture's provider exports a tag; the newcomer there is given it by
      # a writer that is stopped before it syncs.
      stopped_at(&syncing_the_provider?/1, fn ->
        Grants.set_tags(
          Actor.new(:user, id: ctx.ops_id, network_id: ctx.partner, role: :manage),
          newcomers[ctx.partner],
          ctx.partner,
          ["tag:shared-db"]
        )
      end)

      made = fn -> Enum.count(newcomers, fn {_provider, node} -> grant(node, ctx.acme) end) end
      assert made.() == 0

      assert %{links: 1, made: 1, next: next} = sweep(links: 1)
      assert next == hd(links)
      assert made.() == 1

      assert %{links: 2, made: 2} = sweep(links: 2, after: next)
      assert made.() == 3
    end

    test "stops at its budget, having taken one link at least", %{links: [one, _two, _three]} do
      assert %{links: 1, next: ^one} = sweep(budget_ms: 0)
    end

    test "is carried on by the next job from where this one stopped", %{
      links: [one, two, three]
    } do
      listen(@sweep)

      for expected <- [one, two, three, one] do
        {:ok, job} = Oban.insert(LinkSweepWorker.new(%{"links" => 1}))
        assert :ok = LinkSweepWorker.perform(job)
        assert_received {@sweep, %{links: 1}, %{next: ^expected}}
        completed!(job)
      end
    end

    test "starts at the beginning when the last job reached every link", %{links: [one, _, _]} do
      listen(@sweep)

      {:ok, whole} = Oban.insert(LinkSweepWorker.new(%{}))
      assert :ok = LinkSweepWorker.perform(whole)
      assert_received {@sweep, %{links: 3}, %{next: nil}}
      completed!(whole)

      {:ok, job} = Oban.insert(LinkSweepWorker.new(%{"links" => 1}))
      assert :ok = LinkSweepWorker.perform(job)
      assert_received {@sweep, %{links: 1}, %{next: ^one}}
    end
  end

  # As the queue does once the job has answered `:ok`.
  defp completed!(%Oban.Job{id: id}) do
    Repo.update_all(from(job in Oban.Job, where: job.id == ^id),
      set: [state: "completed", completed_at: DateTime.utc_now()]
    )
  end

  describe "the guests under links that are not active" do
    test "are ended a batch at a time, lowest id first, and the rest by the next pass" do
      ctx = linked!(hosts: 3)
      for guest <- ctx.guests, do: spoil!(guest)
      capture_log(fn -> {:ok, _} = OrgLinks.revoke(actor(), ctx.partner_org, ctx.link_id) end)
      for guest <- ctx.guests, do: mend!(guest)
      assert Enum.map(ctx.guests, &status/1) == [:active, :active, :active]

      assert %{ended: 2, refused: 0} = sweep(strays: 2)

      [left] = Enum.filter(ctx.guests, &(status(&1) == :active))
      assert left.id == ctx.guests |> Enum.map(& &1.id) |> Enum.max()

      assert %{ended: 1} = sweep(strays: 2)
      assert %{ended: 0} = sweep(strays: 2)
    end
  end

  test "a second job asked for within the minute joins the first" do
    assert {:ok, %Oban.Job{conflict?: false, id: id}} = Oban.insert(LinkSweepWorker.new(%{}))
    assert {:ok, %Oban.Job{conflict?: true, id: ^id}} = Oban.insert(LinkSweepWorker.new(%{}))

    assert [_only] = all_enqueued(worker: LinkSweepWorker)
  end

  test "the crontab runs it every minute" do
    {Oban.Plugins.Cron, cron} =
      :sixnet
      |> Application.fetch_env!(Oban)
      |> Keyword.fetch!(:plugins)
      |> Enum.find(&match?({Oban.Plugins.Cron, _}, &1))

    assert {"* * * * *", LinkSweepWorker} in Keyword.fetch!(cron, :crontab)
  end
end

defmodule Sixnet.Overlay.LinkSweepWorkerOwnersTest do
  @moduledoc """
  Whom a pass of the sweep queues a reconcile for, so that their device's place
  becomes their own, and that everybody has their turn.

  Not `async`: one of the tests writes and reads thousands of rows, in a
  transaction that holds the prefix's lock to its end, and every other test that
  makes a network would wait for it.
  """

  use SixnetWeb.ConnCase, async: false
  use Oban.Testing, repo: Sixnet.Repo

  import Ecto.Query
  import Sixnet.OrgLinkFixtures

  alias Sixnet.Actor
  alias Sixnet.Overlay.LinkSweepWorker
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaim
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.OrgLinks
  alias Sixnet.Overlay.UserGrantWorker
  alias Sixnet.Repo
  alias Sixnet.Subjects.Membership
  alias Sixnet.Subjects.Subject

  defp sweep(opts), do: OrgLinks.sweep(Actor.system(:link_sweep), opts)

  describe "the people whose device's place is to become their own" do
    # 500 whose reconcile is discarded each time, and one after them in the
    # order they are taken.
    test "are 500 a pass, in turn: after 500 whose reconcile always fails, the second pass has the next" do
      ctx = linked!()
      failing = members_with_a_links_place!(ctx, 500)
      [last] = members_with_a_links_place!(ctx, 1)
      assert last > Enum.max(failing)
      Repo.delete_all(Oban.Job)

      assert queued_by_a_pass() == Enum.sort(failing)
      second = queued_by_a_pass()
      assert last in second
      assert length(second) == 500

      # And round: whoever a pass left out, the next has.
      third = queued_by_a_pass()
      assert length(third) == 500
      assert Enum.uniq(second ++ third) |> length() == 501
    end

    test "all of them at each pass, where one pass reaches them all" do
      ctx = linked!()
      people = Enum.sort(members_with_a_links_place!(ctx, 3))
      Repo.delete_all(Oban.Job)

      assert queued_by_a_pass() == people
      assert queued_by_a_pass() == people
      assert %{owners_next: nil} = sweep(owners: 3)
      assert %{owners_next: next} = sweep(owners: 2)
      assert next == Enum.at(people, 1)
    end

    # Whom one run of the job queues a reconcile for. Then the job is done, and
    # each reconcile has failed for the last time.
    defp queued_by_a_pass do
      {:ok, job} = Oban.insert(LinkSweepWorker.new(%{}))
      assert :ok = LinkSweepWorker.perform(job)
      completed!(job)

      waiting = from(j in Oban.Job, where: j.worker == ^inspect(UserGrantWorker))

      people =
        Repo.all(
          from(j in waiting,
            where: j.state == "available",
            select: fragment("?->>'user_id'", j.args)
          )
        )

      Repo.update_all(waiting, set: [state: "discarded", discarded_at: DateTime.utc_now()])
      Enum.sort(people)
    end

    # Members of the consumer, each with a device that had a place there by the
    # link and has it no longer. Rows alone, as no writer makes so many quickly.
    defp members_with_a_links_place!(ctx, count) do
      now = DateTime.utc_now()
      tenant = ctx.acme_org.tenant_id
      first = Repo.aggregate(NodeGrant, :max, :host_index) + 1

      rows =
        for index <- first..(first + count - 1) do
          {UUIDv7.generate(), UUIDv7.generate(), index}
        end

      insert = fn schema, row ->
        stamped = &Map.merge(%{id: UUIDv7.generate(), inserted_at: now, updated_at: now}, &1)
        {^count, _} = Repo.insert_all(schema, Enum.map(rows, &stamped.(row.(&1))))
      end

      # The planner has no statistics of rows this transaction wrote, and a
      # nested loop over them takes seconds.
      Repo.query!("SET LOCAL enable_nestloop = off")

      insert.(Subject, fn {person, _node, _index} ->
        %{id: person, kind: "user", label: "one of many", tenant_id: tenant}
      end)

      insert.(Membership, fn {person, _node, _index} ->
        %{organization_id: ctx.acme, user_id: person}
      end)

      insert.(Node, fn {person, node, _index} ->
        %{id: node, name: "one of many", user_id: person, status: :active}
      end)

      insert.(NodeClaim, fn {person, node, _index} ->
        %{node_id: node, tenant_id: tenant, name: "one", user_id: person, claimed_at: now}
      end)

      insert.(NodeGrant, fn {_person, node, index} ->
        %{
          node_id: node,
          organization_id: ctx.acme,
          host_index: index,
          dns_label: "one-#{index}.partner",
          status: :inactive,
          link_id: ctx.link_id
        }
      end)

      Enum.map(rows, &elem(&1, 0))
    end
  end

  # As the queue does once the job has answered `:ok`.
  defp completed!(%Oban.Job{id: id}) do
    Repo.update_all(from(job in Oban.Job, where: job.id == ^id),
      set: [state: "completed", completed_at: DateTime.utc_now()]
    )
  end
end

defmodule Sixnet.Overlay.LinkSweepWorkerLogTest do
  @moduledoc """
  What a pass of the sweep says in the log.

  Its line is at info, and the test environment logs from warning up, so this
  lowers the level while a pass runs. That is a setting of the whole node,
  which is why it is a module of its own and not `async`.
  """

  use SixnetWeb.ConnCase, async: false
  use Oban.Testing, repo: Sixnet.Repo

  import ExUnit.CaptureLog
  import Sixnet.OrgLinkFixtures

  alias Sixnet.Actor
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.LinkSweepWorker

  # The level is lowered for the pass alone, so the fixtures' requests are not
  # written to the console at info.
  defp pass do
    level = Logger.level()
    Logger.configure(level: :info)

    try do
      capture_log([level: :info], fn -> :ok = perform_job(LinkSweepWorker, %{}) end)
    after
      Logger.configure(level: level)
    end
  end

  test "a pass with nothing to repair says nothing" do
    linked!()
    refute pass() =~ "link sweep"
  end

  test "a pass that repaired something says what, in one line" do
    ctx = linked!(hosts: 2)

    # Two guests ended behind the link's back: the exports still call for them.
    for guest <- ctx.guests do
      {:ok, _ended} = Grants.deactivate_link_guest(Actor.system(:test), guest, "test")
    end

    assert pass() =~ "link sweep: links=1 made=2 ended=0 refused=0 failed=0"
  end
end

defmodule Sixnet.Overlay.LinkSweepWorkerRefusedTest do
  @moduledoc """
  Nothing one guest or one link does stops a pass of the sweep.

  A guest's write the database refuses is raised, not answered. Here it is
  refused in each of the sweep's arms, and the pass counts it, passes it over
  and does the rest; a link that cannot be reconciled at all is passed over
  the same way, and the ring moves past it. Then a guest that a new link took
  over between the sweep's read of it and its end.

  Not `async`: the tests add a trigger to a table, which holds a lock on that
  table until the test's transaction ends.
  """

  use SixnetWeb.ConnCase, async: false
  use Oban.Testing, repo: Sixnet.Repo

  import Ecto.Query
  import ExUnit.CaptureLog
  import Sixnet.OrgLinkFixtures

  alias Sixnet.Actor
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.LinkSweepWorker
  alias Sixnet.Overlay.NetworkPolicy
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.OrgLinks
  alias Sixnet.Overlay.Policies
  alias Sixnet.Repo

  @moduletag capture_log: true

  @sweep [:sixnet, :overlay, :link_sweep]

  defp actor, do: Actor.system(:test)

  defp sweep(opts \\ []), do: OrgLinks.sweep(Actor.system(:link_sweep), opts)

  defp status(%NodeGrant{id: id}), do: Repo.get!(NodeGrant, id).status

  # The sweep's event, sent to the test for as long as the test runs.
  defp listen do
    test = self()
    name = {__MODULE__, make_ref()}

    :telemetry.attach(
      name,
      @sweep,
      fn _event, measurements, metadata, _config ->
        send(test, {@sweep, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(name) end)
  end

  defp syncing_the_provider?(meta) do
    meta.source == "org_links" and meta.query =~ ~s("provider_org_id" = ) and
      not (meta.query =~ "JOIN")
  end

  # A guest ended behind its link's back: the link's exports still call for it.
  defp missing!(node_id, ctx) do
    {:ok, _ended} = Grants.deactivate_link_guest(actor(), guest!(node_id, ctx.acme), "test")
  end

  describe "a guest under a revoked link whose end the database refuses" do
    setup do
      ctx = linked!()
      [refusing] = ctx.guests
      other = another_provider!(ctx)
      missing!(other.host, ctx)

      refuse_in_the_database!(refusing)
      {:ok, _revoked} = OrgLinks.revoke(actor(), ctx.partner_org, ctx.link_id)
      assert status(refusing) == :active

      %{ctx: ctx, refusing: refusing, other: other}
    end

    test "is counted and passed over, and the links after it are repaired", %{
      ctx: ctx,
      refusing: refusing,
      other: other
    } do
      {counts, reported} = refusals(fn -> sweep() end)

      assert %{links: 1, made: 1, ended: 0, refused: 1, failed: 0} = counts
      assert status(refusing) == :active
      assert %NodeGrant{status: :active} = grant(other.host, ctx.acme)

      assert [{%{count: 1}, %{source: :sweep, reason: %Postgrex.Error{}} = metadata}] = reported
      assert {metadata.link_id, metadata.node_id} == {ctx.link_id, refusing.node_id}

      # Refused again by the next pass, and ended by the one after the
      # database stops refusing.
      assert %{ended: 0, refused: 1, made: 0} = sweep()
      allow_in_the_database!()
      assert %{ended: 1, refused: 0} = sweep()
      assert status(refusing) == :inactive
    end

    test "does not fail the job", %{ctx: ctx, refusing: refusing, other: other} do
      listen()

      assert :ok = perform_job(LinkSweepWorker, %{})

      assert_received {@sweep, %{links: 1, made: 1, refused: 1, failed: 0}, _metadata}
      assert status(refusing) == :active
      assert %NodeGrant{status: :active} = grant(other.host, ctx.acme)
    end
  end

  describe "an export withdrawn whose guest the database refuses to end" do
    test "is counted and passed over, and the link's other guests are ended" do
      ctx = linked!(hosts: 3)
      [first, refusing, last] = ctx.guests

      stopped_at(&syncing_the_provider?/1, fn ->
        Policies.set(actor(), ctx.partner_org, export_nothing())
      end)

      refuse_in_the_database!(refusing)

      {counts, reported} = refusals(fn -> sweep() end)

      assert %{links: 1, made: 0, ended: 2, refused: 1, failed: 0} = counts
      assert Enum.map([first, refusing, last], &status/1) == [:inactive, :active, :inactive]

      assert [{%{count: 1}, %{source: :sweep, reason: %Postgrex.Error{}} = metadata}] = reported
      assert {metadata.link_id, metadata.node_id} == {ctx.link_id, refusing.node_id}

      allow_in_the_database!()
      assert %{ended: 1, refused: 0} = sweep()
      assert status(refusing) == :inactive
    end
  end

  describe "a missing guest the database refuses to make" do
    test "is counted and passed over, and the link's other guests are made" do
      ctx = linked!(hosts: 3)
      [first, refused, last] = ctx.hosts
      for host <- ctx.hosts, do: missing!(host, ctx)

      # A row that was never there, so the make is a `granted`.
      Repo.delete_all(from(g in NodeGrant, where: g.id == ^guest!(refused, ctx.acme).id))
      refuse_guest_for!(refused)

      {counts, reported} = refusals(fn -> sweep() end)

      assert %{links: 1, made: 2, ended: 0, refused: 1, failed: 0} = counts
      assert %NodeGrant{status: :active} = grant(first, ctx.acme)
      assert %NodeGrant{status: :active} = grant(last, ctx.acme)
      assert grant(refused, ctx.acme) == nil

      assert [{%{count: 1}, %{source: :sweep, node_id: ^refused, reason: %Postgrex.Error{}}}] =
               reported
    end
  end

  describe "a link that cannot be reconciled" do
    setup do
      first = linked!()
      others = for _ <- 1..2, do: another_provider!(first)

      by_link =
        Map.new(
          [%{link_id: first.link_id, host: hd(first.hosts), provider: first.partner} | others],
          &{&1.link_id, &1}
        )

      [one, two, three] = links = Enum.sort(Map.keys(by_link))

      # The link in the middle of the ring: its provider's stored policy has
      # an export the compiler cannot read, so reading its exports raises.
      broken = by_link[two]

      Repo.update_all(
        from(p in NetworkPolicy, where: p.organization_id == ^broken.provider),
        set: [parsed_policy: %{"exports" => [%{"to" => first.acme_org.slug}]}]
      )

      # The links either side of it each have a guest to make.
      for link <- [one, three], do: missing!(by_link[link].host, first)

      %{ctx: first, links: links, by_link: by_link}
    end

    test "is counted and logged, and the links after it are repaired all the same", %{
      ctx: ctx,
      links: [one, two, three],
      by_link: by_link
    } do
      log =
        capture_log([level: :error], fn ->
          assert %{links: 3, made: 2, failed: 1, refused: 0, next: nil} = sweep()
        end)

      assert log =~ "link sweep: link=#{two} could not be reconciled"
      assert log =~ "FunctionClauseError"

      for link <- [one, three] do
        assert %NodeGrant{status: :active} = grant(by_link[link].host, ctx.acme)
      end

      # It fails again the next time round, and still holds nothing back.
      assert %{links: 3, made: 0, failed: 1, next: nil} = sweep()
    end

    test "is passed by the ring: the next job starts after it", %{links: [one, two, three]} do
      listen()

      for {expected, failed} <- [{one, 0}, {two, 1}, {three, 0}, {one, 0}] do
        {:ok, job} = Oban.insert(LinkSweepWorker.new(%{"links" => 1}))
        assert :ok = LinkSweepWorker.perform(job)
        assert_received {@sweep, %{links: 1, failed: ^failed}, %{next: ^expected}}

        Repo.update_all(from(j in Oban.Job, where: j.id == ^job.id),
          set: [state: "completed", completed_at: DateTime.utc_now()]
        )
      end
    end

    test "says so in the job's one line, also when it is all a pass has to say" do
      pass = fn ->
        level = Logger.level()
        Logger.configure(level: :info)

        try do
          capture_log([level: :info], fn -> :ok = perform_job(LinkSweepWorker, %{}) end)
        after
          Logger.configure(level: level)
        end
      end

      assert pass.() =~ "link sweep: links=3 made=2 ended=0 refused=0 failed=1"
      assert pass.() =~ "link sweep: links=3 made=0 ended=0 refused=0 failed=1"
    end
  end

  describe "a sync whose guest the database refuses to end" do
    test "raises to the writer that called it, as it did before there was a sweep" do
      ctx = linked!()
      [guest] = ctx.guests

      stopped_at(&syncing_the_provider?/1, fn ->
        Policies.set(actor(), ctx.partner_org, export_nothing())
      end)

      refuse_in_the_database!(guest)

      assert_raise Postgrex.Error, ~r/this guest's end is refused/, fn ->
        OrgLinks.sync_link(actor(), ctx.link)
      end

      assert status(guest) == :active
    end

    test "raises to the save of a policy, which is saved, and the sweep counts the guest" do
      ctx = linked!()
      [guest] = ctx.guests
      refuse_in_the_database!(guest)

      assert_raise Postgrex.Error, ~r/this guest's end is refused/, fn ->
        Policies.set(actor(), ctx.partner_org, export_nothing())
      end

      assert Policies.get(ctx.partner).raw_policy == export_nothing()
      assert status(guest) == :active

      capture_log(fn -> assert %{ended: 0, refused: 1, failed: 0} = sweep() end)
    end
  end

  # Runs `during` once, in this process, straight after the first statement
  # `at?` accepts has been answered.
  defp interleaved(at?, during, fun) do
    test = self()
    name = {__MODULE__, make_ref()}

    :telemetry.attach(
      name,
      [:sixnet, :repo, :query],
      fn _event, _measure, meta, _config ->
        if self() == test and not Process.get(name, false) and at?.(meta) do
          Process.put(name, true)
          during.()
        end
      end,
      nil
    )

    result = fun.()
    :telemetry.detach(name)
    assert Process.get(name), "the statement to interleave at was not seen"
    result
  end

  describe "a guest a new link takes over between the sweep's read and its end" do
    test "under an active link whose export was withdrawn: it is left to the new link" do
      ctx = linked!()
      [guest] = ctx.guests

      # No longer exported, and its guest not ended: the pass reads it as one
      # to end under this link.
      stopped_at(&syncing_the_provider?/1, fn ->
        Policies.set(actor(), ctx.partner_org, export_nothing())
      end)

      reading_this_links_guests? = fn meta ->
        meta.source == "node_grants" and meta.query =~ ~s("link_id" = ) and
          meta.query =~ "ORDER BY" and not (meta.query =~ "JOIN")
      end

      # Meanwhile the link is revoked, the export comes back, and a new link
      # between the same two takes the guest over.
      meanwhile = fn ->
        {:ok, _revoked} = OrgLinks.revoke(actor(), ctx.partner_org, ctx.link_id)
        export!(ctx)
        {:ok, _newer, token} = OrgLinks.offer(actor(), ctx.partner_org, ctx.acme_org.slug)
        {:ok, newer} = OrgLinks.accept(actor(), ctx.acme_org, token)
        Process.put(:newer, {newer.id, grant_events()})
      end

      counts = interleaved(reading_this_links_guests?, meanwhile, fn -> sweep() end)
      {newer, events} = Process.get(:newer)

      assert %{ended: 0, refused: 0} = counts
      assert %NodeGrant{status: :active, link_id: ^newer} = Repo.get!(NodeGrant, guest.id)
      assert grant_events() == events
    end

    test "is left to the new link: one event, the takeover, and no end" do
      ctx = linked!()
      [guest] = ctx.guests

      # Left active under a revoked link, and able to be ended again.
      spoil!(guest)
      {:ok, _revoked} = OrgLinks.revoke(actor(), ctx.partner_org, ctx.link_id)
      mend!(guest)
      assert status(guest) == :active

      {:ok, newer, token} = OrgLinks.offer(actor(), ctx.partner_org, ctx.acme_org.slug)
      events = grant_events()

      # The new link is accepted the moment the sweep has read its strays,
      # in the sweep's own process, before it ends the first of them.
      reading_the_strays? = fn meta ->
        meta.source == "node_grants" and meta.query =~ "LIMIT" and
          meta.query =~ ~s(JOIN "org_links")
      end

      accept = fn -> {:ok, _active} = OrgLinks.accept(actor(), ctx.acme_org, token) end
      counts = interleaved(reading_the_strays?, accept, fn -> sweep() end)

      assert %{ended: 0, made: 0, refused: 0} = counts
      assert %NodeGrant{status: :active, link_id: link_id} = Repo.get!(NodeGrant, guest.id)
      assert link_id == newer.id

      # The takeover's `reactivated`, and neither an end nor a second making.
      assert grant_events() == events + 1
    end
  end
end

defmodule Sixnet.Overlay.LinkSweepWorkerCallsTest do
  @moduledoc """
  What a pass of the sweep asks of the writer of guests. The writer changes
  nothing for a guest that is as it should be, and takes the consumer's grant
  lock to find that out, so a pass asks it only for one that is not.

  Not `async`: a function's calls are traced for the whole node.
  """

  use SixnetWeb.ConnCase, async: false

  import Sixnet.OrgLinkFixtures
  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.OrgLinks
  alias Sixnet.Repo
  alias Sixnet.TracedCalls

  defp asked_for do
    writer = {Grants, :ensure_link_guest, 5}
    calls = TracedCalls.during([writer], fn -> OrgLinks.sweep(Actor.system(:link_sweep)) end)

    for %{arguments: [_actor, node_id, _consumer, link_id, _name]} <- calls,
        do: {node_id, link_id}
  end

  test "none for a device that is there by another active link, and one when that link ends" do
    ctx = linked!()
    [host] = ctx.hosts

    second = network!(ctx.cred)

    {:ok, _grant} =
      Grants.grant(Actor.system(:test), Repo.get!(Node, host), Repo.get!(Network, second))

    call!(ctx.cred, :put, "/networks/#{second}/policy", 200, %{
      policy:
        ~s({ "exports": [ { "to": "#{ctx.acme_org.slug}", "dst": ["*"], "ip": ["tcp:5432"] } ] })
    })

    %{"link" => %{"id" => link}, "token" => token} =
      call!(ctx.cred, :post, "/networks/#{second}/links", 201, %{
        consumer_slug: ctx.acme_org.slug
      })

    call!(ctx.cred, :post, "/networks/#{ctx.acme}/links/accept", 200, %{token: token})
    assert asked_for() == []

    call!(ctx.cred, :delete, "/networks/#{ctx.partner}/links/#{ctx.link_id}", 200)
    assert asked_for() == [{host, link}]
    assert asked_for() == []
  end
end
