defmodule Sixnet.Overlay.ReconcileWorkerTest do
  @moduledoc """
  The net under the render outbox.

  `Sixnet.Overlay.RenderWorkerTest` proves that every funnel queues the
  renders its fact owes. What is proved here is the other half: that a render
  owed and never queued — a discarded job, a renderer that was broken when it
  ran, a node that predates all of this — is found again by reading the ledgers
  rather than the queue.

  Most of the assertions below call `Renders.stale_node_ids/1` with
  `slack_seconds: 0`, which is the comparison without the cushion. The cushion
  is five minutes wide and every fact a test writes is seconds old, so with the
  production default every node in the fixture is legitimately stale and the
  query answers nothing about the arm under test. One test asserts the cushion
  itself.
  """

  use Sixnet.DataCase, async: true
  use Oban.Testing, repo: Sixnet.Repo

  import ExUnit.CaptureLog, only: [capture_log: 1]
  import Sixnet.OverlayFixtures

  alias Sixnet.Overlay
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.ReachGrantEvent
  alias Sixnet.Overlay.ReconcileWorker
  alias Sixnet.Overlay.Render.Store
  alias Sixnet.Overlay.Renders
  alias Sixnet.Overlay.RenderWorker

  @expires_at ~U[2036-08-28 10:00:00.000000Z]

  setup do
    stub_head!()

    scope = overlay_scope_fixture()
    gateway = gateway_fixture(scope)
    {laptop, _grant} = user_node_fixture(scope)
    {server, _grant} = machine_node_fixture(scope)

    %{scope: scope, gateway: gateway, laptop: laptop, server: server}
  end

  defp clear_renders, do: Repo.delete_all(Oban.Job)

  # Renders every node in the fixture, which is what leaves each of them a
  # watermark. Without one they are stale unconditionally and no comparison is
  # being tested.
  defp mark_all(ctx) do
    for node <- nodes(ctx) do
      assert :ok = perform_job(RenderWorker, %{"node_id" => node.id})
    end

    clear_renders()
  end

  defp nodes(ctx), do: [ctx.gateway.node, ctx.laptop, ctx.server]

  defp stale(opts \\ [slack_seconds: 0]), do: Renders.stale_node_ids(opts)

  defp relay(ctx, port \\ 8443) do
    {:ok, service} =
      Overlay.declare_service(ctx.scope, ctx.server, %{
        organization_id: ctx.scope.network_id,
        kind: :egress,
        port: port,
        destination: nil
      })

    {:ok, service} = Overlay.approve_service(ctx.scope, service, "the relay we run")
    service
  end

  describe "stale_node_ids/1" do
    test "a node nobody has rendered is stale, whatever its events say", ctx do
      # No mark at all, which is the state of every node on the day this ships.
      assert stale() == Enum.sort(Enum.map(nodes(ctx), & &1.id))
    end

    test "a node whose every event predates its watermark is not stale", ctx do
      mark_all(ctx)

      assert stale() == []
    end

    test "an event on the node's own stream makes it stale", ctx do
      mark_all(ctx)

      {:ok, _node} = Overlay.rename_node(ctx.scope, ctx.laptop, "renamed")

      assert stale() == [ctx.laptop.id]
    end

    test "a grant in another organization makes it stale", ctx do
      mark_all(ctx)

      # A second tenant, with our admin let into it: one node, two addresses,
      # and the grant is the only stream that moved.
      other = network_of(overlay_scope_fixture())
      {:ok, _grant} = Overlay.grant_address(bound_to(ctx.scope, other), ctx.laptop, other)

      assert stale() == [ctx.laptop.id]
    end

    test "declaring a service makes its host stale", ctx do
      mark_all(ctx)

      {:ok, _service} =
        Overlay.declare_service(ctx.scope, ctx.server, %{
          organization_id: ctx.scope.network_id,
          kind: :egress,
          port: 8443,
          destination: nil
        })

      assert stale() == [ctx.server.id]
    end

    test "a path makes both of its ends stale", ctx do
      relay = relay(ctx)
      mark_all(ctx)

      {:ok, _reach} =
        Overlay.grant_reach(ctx.scope, %{
          grantee_node_id: ctx.laptop.id,
          service_id: relay.id,
          basis: :explicit,
          basis_ref: nil,
          expires_at: @expires_at
        })

      # The grantee, and the host of the service the path points at. A World
      # carries both directions, so the arm has to reach through both.
      assert stale() == Enum.sort([ctx.laptop.id, ctx.server.id])
    end

    test "an egress decision makes every node placed in the organization stale", ctx do
      mark_all(ctx)

      {:ok, _egress} =
        Overlay.set_egress_allowlist(ctx.scope, network_of(ctx.scope), ["*.github.com"])

      # Wider than the render fan-out on purpose. The fan-out narrows to the
      # nodes whose documents the decision actually moves; this arm knows only
      # that the organization's stream moved and which nodes are placed in it,
      # and answering too wide costs a render that reports `:unchanged`.
      assert stale() == Enum.sort(Enum.map(nodes(ctx), & &1.id))
    end

    test "a revoked node is never stale", ctx do
      mark_all(ctx)

      {:ok, _node} = Overlay.revoke_node(ctx.scope, ctx.laptop, network_of(ctx.scope), "seized")

      # Its own stream just moved, its grant was deactivated and its path to
      # the gateway was revoked — three arms, and none of them owes it a
      # document. Its removal reaches the head as a DELETE.
      refute ctx.laptop.id in stale()
    end

    test "the default slack keeps a node warm after its last event", ctx do
      mark_all(ctx)

      # Nothing has happened since the marks were written, and with the
      # cushion every node is still owed a render: an event inserted before the
      # watermark may have committed after it, and the mark cannot tell. It
      # errs towards a render that writes nothing.
      assert Renders.stale_node_ids() == Enum.sort(Enum.map(nodes(ctx), & &1.id))
      assert Renders.slack_seconds() == 300
    end

    test "a path that lapses by the clock makes both its ends stale", ctx do
      relay = relay(ctx)

      # A watermark between the grant and its expiry is the only window in
      # which "no ledger has said anything and the World is nonetheless wrong"
      # is true. It is written at an instant computed from the expiry rather
      # than by rendering and hoping the clock cooperates.
      expires_at = DateTime.add(DateTime.utc_now(), 2, :second)

      {:ok, _reach} =
        Overlay.grant_reach(ctx.scope, %{
          grantee_node_id: ctx.laptop.id,
          service_id: relay.id,
          basis: :explicit,
          basis_ref: nil,
          expires_at: expires_at
        })

      watermark = DateTime.add(expires_at, -1, :second)

      for node <- nodes(ctx) do
        {:ok, _mark} = Store.mark_rendered(Repo, node.id, watermark, :rendered)
      end

      events = Repo.aggregate(ReachGrantEvent, :count)

      # Every event is older than the watermark and the path is still live.
      assert stale() == []

      # The clock passes the expiry, and nothing else happens at all.
      assert await_stale(Enum.sort([ctx.laptop.id, ctx.server.id]))

      # Not one event was appended: the path did not end, it stopped being
      # true. That is the whole reason this arm exists.
      assert Repo.aggregate(ReachGrantEvent, :count) == events
    end

    test "renaming an organization preserves its slug and marks its nodes stale", ctx do
      mark_all(ctx)

      {:ok, organization} =
        ctx.scope
        |> network_of()
        |> Ecto.Changeset.change(name: "Renamed Organization")
        |> Repo.update()

      assert organization.name == "Renamed Organization"
      assert organization.slug == network_of(ctx.scope).slug
      # The organization updated_at arm still catches a real update.
      assert stale() == Enum.sort(Enum.map(nodes(ctx), & &1.id))
    end

    test "a pass names at most the configured batch, oldest node first", ctx do
      assert Renders.batch() == 500
      assert length(stale()) == 3

      # The order is `n.id`, so a batch is a stable prefix of the fleet: the
      # same nodes are named until they are rendered, and only then the next.
      [first, second, _third] = Enum.sort(Enum.map(nodes(ctx), & &1.id))

      assert Renders.stale_node_ids(slack_seconds: 0, limit: 2) == [first, second]
    end
  end

  describe "perform/1" do
    test "queues a render for every node the ledgers say is owed one", ctx do
      clear_renders()

      assert :ok = perform_job(ReconcileWorker, %{})

      for node <- nodes(ctx) do
        assert_enqueued(worker: RenderWorker, args: %{"node_id" => node.id})
      end
    end

    test "a node whose last render was discarded within the hour is skipped", ctx do
      clear_renders()
      discard(ctx.laptop, DateTime.utc_now())

      handler = attach_telemetry()

      assert :ok = perform_job(ReconcileWorker, %{})

      refute_enqueued(worker: RenderWorker, args: %{"node_id" => ctx.laptop.id})
      assert_enqueued(worker: RenderWorker, args: %{"node_id" => ctx.server.id})

      assert_received {:reconcile, measurements, metadata}
      assert measurements.stale == 3
      assert measurements.skipped == 1
      assert measurements.enqueued == 2

      # WHICH node, not merely how many. A count says something is stuck and
      # nothing an operator can act on, and this is the only place the answer
      # exists.
      assert metadata.skipped_node_ids == [ctx.laptop.id]

      :telemetry.detach(handler)
    end

    test "a discard older than the ceiling holds nothing back", ctx do
      clear_renders()
      discard(ctx.laptop, DateTime.add(DateTime.utc_now(), -2, :hour))

      assert :ok = perform_job(ReconcileWorker, %{})

      assert_enqueued(worker: RenderWorker, args: %{"node_id" => ctx.laptop.id})
    end

    test "a discard the node has since rendered past holds nothing back", ctx do
      clear_renders()
      discard(ctx.laptop, DateTime.utc_now())
      {:ok, _later} = Oban.insert(RenderWorker.new(%{node_id: ctx.laptop.id}))

      # It is the LAST job that decides. This one is `available`, so the node
      # is not behind the ceiling — and the enqueue below finds it and
      # coalesces into it.
      assert :ok = perform_job(ReconcileWorker, %{})

      assert_enqueued(worker: RenderWorker, args: %{"node_id" => ctx.laptop.id})
    end
  end

  describe "a pass, of slugs that are not one DNS label" do
    defp said do
      log = capture_log(fn -> assert :ok = perform_job(ReconcileWorker, %{}) end)
      log |> String.split("\n") |> Enum.filter(&(&1 =~ "DNS label"))
    end

    defp slugged!(slug) do
      network = network_of(overlay_scope_fixture())
      {1, _} = Repo.update_all(from(n in Network, where: n.id == ^network.id), set: [slug: slug])
      network.id
    end

    test "says nothing where there is none" do
      assert said() == []
    end

    test "says it each minute while there is one, by id and never by slug", ctx do
      id = slugged!("first.second")

      for _minute <- 1..2 do
        assert [line] = said()
        assert line =~ "[error] 1 open networks have a slug that is not one DNS label: #{id}. "
        refute line =~ "first"
        refute line =~ ctx.scope.network_id
      end

      Repo.update_all(from(n in Network, where: n.id == ^id), set: [slug: "first-second"])
      assert said() == []
    end

    test "leaves a closed network out" do
      id = slugged!("first.second")

      Repo.update_all(from(n in Network, where: n.id == ^id),
        set: [closed_at: DateTime.utc_now()]
      )

      assert said() == []
    end

    test "names ten, and counts the rest" do
      ids = for n <- 1..12, do: slugged!("first.#{n}")
      {named, rest} = ids |> Enum.sort() |> Enum.split(10)

      assert [line] = said()
      assert line =~ "12 open networks"
      assert line =~ Enum.join(named, ", ") <> " and 2 more. "
      for id <- rest, do: refute(line =~ id)
    end

    test "queues the renders that are owed as in any other", ctx do
      {1, _} =
        Repo.update_all(from(n in Network, where: n.id == ^ctx.scope.network_id),
          set: [slug: "first.second"]
        )

      clear_renders()
      assert [_line] = said()
      for node <- nodes(ctx), do: assert_enqueued(worker: RenderWorker, args: %{node_id: node.id})
    end

    test "asks about slugs last, when the renders are queued" do
      clear_renders()
      test = self()

      :telemetry.attach(
        {__MODULE__, test},
        [:sixnet, :repo, :query],
        fn _event, _took, %{query: query}, _config ->
          if self() == test, do: send(test, {:asked, query})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach({__MODULE__, test}) end)
      assert :ok = perform_job(ReconcileWorker, %{})

      asked = asked()
      assert List.last(asked) =~ "octet_length"
      assert Enum.any?(asked, &(&1 =~ ~s(INSERT INTO "public"."oban_jobs")))
    end

    defp asked do
      receive do
        {:asked, query} -> [query | asked()]
      after
        0 -> []
      end
    end
  end

  describe "the index on render jobs by node" do
    test "is what the discard lookup reads", ctx do
      clear_renders()

      # A table with a history in it: an index over the few rows a test makes
      # is one the planner has no reason to read.
      Repo.query!("""
      INSERT INTO oban_jobs (state, queue, worker, args, attempt, max_attempts)
      SELECT (ARRAY['completed', 'cancelled', 'discarded', 'available', 'executing'])[1 + n % 5]::oban_job_state,
             'overlay',
             (ARRAY['Sixnet.Overlay.RenderWorker', 'Sixnet.Overlay.ReconcileWorker'])[1 + n % 2],
             jsonb_build_object('node_id', gen_random_uuid()), 1, 5
      FROM generate_series(1, 5000) AS n
      """)

      Repo.query!("ANALYZE oban_jobs")

      handler = {__MODULE__, make_ref()}
      test = self()

      :ok =
        :telemetry.attach(
          handler,
          [:sixnet, :repo, :query],
          fn _event, _measurements, %{query: query, params: params}, _config ->
            if self() == test and query =~ ~r/^SELECT DISTINCT ON .* FROM "oban_jobs"/ do
              send(test, {:lookup, query, params})
            end
          end,
          nil
        )

      assert :ok = perform_job(ReconcileWorker, %{})
      :telemetry.detach(handler)

      # One statement, about the three nodes the pass found owed.
      assert_received {:lookup, query, [node_ids]}
      refute_received {:lookup, _query, _params}
      assert Enum.sort(node_ids) == Enum.sort(Enum.map(nodes(ctx), & &1.id))

      # The index is partial: the planner reads it only for a query that says,
      # in so many words, what its predicate says. A worker renamed on one
      # side and not the other, or bound and not written into the query, and
      # this plan reads every job in the table instead.
      #
      # It is planned as a prepared statement is once its plan is cached,
      # without the values.
      Repo.query!("SET LOCAL plan_cache_mode = force_generic_plan")
      Repo.query!("PREPARE discard_lookup AS " <> query)

      ids = Enum.map_join(node_ids, ", ", &("'" <> Ecto.UUID.cast!(&1) <> "'"))
      %{rows: plan} = Repo.query!("EXPLAIN EXECUTE discard_lookup(ARRAY[#{ids}]::text[])")
      Repo.query!("DEALLOCATE discard_lookup")

      assert Enum.join(plan, "\n") =~ "oban_jobs_overlay_node_id_idx",
             "the discard lookup does not read the index:\n#{query}\n#{Enum.join(plan, "\n")}"
    end
  end

  describe "the crontab" do
    test "runs the reconciler every minute" do
      crontab =
        :sixnet
        |> Application.fetch_env!(Oban)
        |> Keyword.fetch!(:plugins)
        |> Enum.find_value(fn
          {Oban.Plugins.Cron, opts} -> Keyword.fetch!(opts, :crontab)
          _other -> nil
        end)

      assert {"* * * * *", ReconcileWorker} in crontab
    end
  end

  # A render that failed its last attempt and was given up on. Oban moves a job
  # there itself; under `testing: :manual` no queue is running to do it.
  defp discard(node, at) do
    {:ok, job} =
      %{node_id: node.id}
      |> RenderWorker.new()
      |> Ecto.Changeset.change(state: "discarded", discarded_at: at)
      |> Repo.insert()

    job
  end

  defp attach_telemetry do
    handler = "reconcile-test-#{System.unique_integer([:positive])}"
    test = self()

    :telemetry.attach(
      handler,
      [:sixnet, :overlay, :reconcile],
      fn _event, measurements, metadata, _config ->
        send(test, {:reconcile, measurements, metadata})
      end,
      nil
    )

    handler
  end

  # Polls until the comparison answers `expected`, which is how a test waits on
  # a deadline the DATABASE's clock decides. Sleeping for the remaining
  # milliseconds would be waiting on this VM's clock instead, and the two are
  # the same only by luck.
  defp await_stale(expected),
    do: await_stale(expected, System.monotonic_time(:millisecond) + 5_000)

  defp await_stale(expected, deadline) do
    cond do
      stale() == expected ->
        true

      System.monotonic_time(:millisecond) > deadline ->
        flunk("the path never lapsed; stale said #{inspect(stale())}")

      true ->
        Process.sleep(25)
        await_stale(expected, deadline)
    end
  end
end
