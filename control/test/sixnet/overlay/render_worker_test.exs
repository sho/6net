defmodule Sixnet.Overlay.RenderWorkerTest do
  @moduledoc """
  The job that turns the ledgers into the two documents.

  `Sixnet.Overlay.RenderTest` proves what the documents SAY, from structs
  and without a database. What is proved here is everything the renderer is
  not allowed to know: which rows to load, when a revision is worth writing,
  and which of the two documents the head is told about.

  The fixtures drive the context's own doors, so every row below is one a
  ledger's projection wrote — a render is only as trustworthy as the facts it
  reads, and a hand-inserted fact is one the application could not have
  produced.
  """

  use Sixnet.DataCase, async: false
  use Oban.Testing, repo: Sixnet.Repo

  import Ecto.Query
  import Sixnet.OverlayFixtures

  alias Sixnet.Overlay
  alias Sixnet.Overlay.CA
  alias Sixnet.Overlay.Change
  alias Sixnet.Overlay.NodeConfigRevision
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.RenderMark
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Overlay.WorldRevision

  @expires_at ~U[2036-08-28 10:00:00.000000Z]

  setup do
    previous = Application.get_env(:sixnet, :login_origin)
    Application.put_env(:sixnet, :login_origin, "https://mcp.example")

    on_exit(fn ->
      if previous,
        do: Application.put_env(:sixnet, :login_origin, previous),
        else: Application.delete_env(:sixnet, :login_origin)
    end)

    stub_head!()

    scope = overlay_scope_fixture()
    gateway = gateway_fixture(scope)
    {laptop, _grant} = user_node_fixture(scope)
    {server, _grant} = machine_node_fixture(scope)

    %{scope: scope, gateway: gateway, laptop: laptop, server: server}
  end

  defp render(node), do: perform_job(RenderWorker, %{"node_id" => node.id})

  defp worlds(node), do: Repo.all(from(w in WorldRevision, where: w.node_id == ^node.id))
  defp configs(node), do: Repo.all(from(c in NodeConfigRevision, where: c.node_id == ^node.id))
  defp changes(node), do: Repo.all(from(c in Change, where: c.node_id == ^node.id))

  # The fixtures enrol, grant and approve, and every one of those appends
  # queues a render of its own. Clearing the table is what makes an assertion
  # about the call under test rather than about its setup.
  defp clear_renders, do: Repo.delete_all(Oban.Job)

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

  defp mark(node), do: Repo.get!(RenderMark, node.id)

  # A node enrolled but not yet placed: what a grant is about to be tested on.
  defp enrolled(ctx) do
    {:ok, node} =
      Overlay.enroll_node(ctx.scope, %{
        name: "fresh-#{System.unique_integer([:positive])}",
        head_node_id: "hn-fresh-#{System.unique_integer([:positive])}",
        user_id: ctx.scope.id
      })

    node
  end

  # The organization leaving through the relay, and one node taking it up: the
  # only shape in which an egress decision moves anybody's document.
  defp egress_path(ctx, node) do
    relay = relay(ctx)
    {:ok, egress} = Overlay.select_egress_service(ctx.scope, network_of(ctx.scope), relay.id)

    {:ok, reach} =
      Overlay.grant_reach(ctx.scope, %{
        grantee_node_id: node.id,
        service_id: relay.id,
        basis: :org_egress_selection,
        basis_ref: egress.id,
        expires_at: @expires_at
      })

    reach
  end

  defp render_jobs do
    Repo.aggregate(
      from(job in Oban.Job, where: job.worker == "Sixnet.Overlay.RenderWorker"),
      :count
    )
  end

  # Every node a render is owed for, sorted — the assertion that says a funnel
  # queued these and nothing else.
  defp queued_node_ids do
    from(job in Oban.Job,
      where: job.worker == "Sixnet.Overlay.RenderWorker",
      distinct: true,
      select: fragment("?->>'node_id'", job.args)
    )
    |> Repo.all()
    |> Enum.sort()
  end

  test "config backfill covers origin and grant IDs in bounded idempotent batches", ctx do
    alias Sixnet.Overlay.OriginBackfill
    alias Sixnet.Overlay.Render.Store

    for node <- [ctx.laptop, ctx.server] do
      assert :ok = render(node)
      config = Store.latest_config(node.id)

      {:ok, _} =
        Repo.transact(fn ->
          legacy =
            if node.id == ctx.laptop.id do
              Map.delete(config.rendered, "origin")
            else
              Map.update!(config.rendered, "grants", fn grants ->
                Enum.map(grants, &Map.delete(&1, "org_id"))
              end)
            end

          Store.put_config(Repo, node.id, 1, legacy)
        end)
    end

    clear_renders()
    other_scope = overlay_scope_fixture()
    assert {:ok, %{selected: 0}} = OriginBackfill.run(other_scope.network_id)

    assert {:error, :invalid_batch_limit} =
             OriginBackfill.run(ctx.scope.network_id, limit: 0)

    assert {:ok, %{selected: 1, next: cursor}} =
             OriginBackfill.run(ctx.scope.network_id, limit: 1)

    assert {:ok, %{selected: 1}} = OriginBackfill.run(ctx.scope.network_id, limit: 1)
    assert render_jobs() == 1

    assert {:ok, %{selected: 1}} =
             OriginBackfill.run(ctx.scope.network_id, limit: 1, after_node_id: cursor)

    assert render_jobs() == 2

    for node <- [ctx.laptop, ctx.server] do
      old = Store.latest_config(node.id)
      assert :ok = render(node)
      fresh = Store.latest_config(node.id)
      assert fresh.revision == old.revision + 1
      assert {:ok, origin} = Sixnet.Urls.login_origin()
      assert fresh.rendered["origin"] == origin
      assert Enum.all?(fresh.rendered["grants"], &(&1["org_id"] == ctx.scope.network_id))
      assert :ok = render(node)
      assert Store.latest_config(node.id).revision == fresh.revision
    end

    assert {:ok, %{selected: 0, next: nil}} = OriginBackfill.run(ctx.scope.network_id)
  end

  test "missing or invalid canonical origin cannot stop config rendering", ctx do
    for value <- [nil, "not-a-url", "http://remote.example"] do
      if value,
        do: Application.put_env(:sixnet, :login_origin, value),
        else: Application.delete_env(:sixnet, :login_origin)

      log = ExUnit.CaptureLog.capture_log(fn -> assert :ok = render(ctx.laptop) end)
      assert log =~ "Login origin unavailable"
      config = Sixnet.Overlay.Render.Store.latest_config(ctx.laptop.id).rendered
      refute Map.has_key?(config, "origin")
      assert config["grants"] != []
      assert config["gateway"]["address"] != nil
    end
  end

  describe "perform/1" do
    test "renders both documents and announces the World with one change", ctx do
      assert :ok = render(ctx.laptop)

      assert [%WorldRevision{revision: 1, renderer_version: 1, rendered: world}] =
               worlds(ctx.laptop)

      assert [%NodeConfigRevision{revision: 1, renderer_version: 1, rendered: config}] =
               configs(ctx.laptop)

      assert [%Change{seq: 1, world_revision: 1}] = changes(ctx.laptop)

      # The document the head serves, rendered from rows rather than structs:
      # the node's address, the platform's one name answered by this
      # organization's gateway, and the platform_default path the grant earned.
      assert world["revision"] == 1
      assert world["head_node_id"] == ctx.laptop.head_node_id
      assert [address] = world["addresses"]
      assert [%{"name" => "sixnet.internal", "addr" => gateway_address}] = world["dns"]

      # The overlay's own name space, out of configuration and onto the
      # document: Sixnet composes the node's fully-qualified name, not the
      # head.
      assert world["base_domain"] == "overlay.internal"

      assert [%{"org" => org, "label" => label, "fqdn" => fqdn}] = world["names"]
      assert fqdn == "#{label}.#{org}.overlay.internal."

      assert world["filters"] == [
               %{"src" => "#{address}/128", "dst" => "#{gateway_address}/128", "ports" => [443]}
             ]

      # The relay, out of configuration and into the document in the shape Go
      # unmarshals — `Sixnet.Overlay.DerpMap` owns those key names so a
      # deployment supplies a host and three ports and nothing else.
      assert world["derp_map"] == %{
               "Regions" => %{
                 "900" => %{
                   "RegionID" => 900,
                   "RegionCode" => "sixnet",
                   "RegionName" => "6net",
                   "Nodes" => [
                     %{
                       "Name" => "900a",
                       "RegionID" => 900,
                       "HostName" => "derp.test",
                       "DERPPort" => 443,
                       "STUNPort" => 3478
                     }
                   ]
                 }
               }
             }

      # And the document the node pulls, whose gateway is the same one.
      assert config["node_id"] == ctx.laptop.id
      assert config["gateway"]["address"] == gateway_address
      assert config["gateway"]["port"] == 443
      # The CA row, not a configured PEM: a node pins exactly what
      # `Sixnet.Overlay.CA` minted, and `root_pem/0` mints it on first ask
      # so the very first document carries it.
      assert config["gateway"]["ca_pem"] == CA.trust_pem()
      assert config["gateway"]["ca_pem"] =~ "BEGIN CERTIFICATE"
      assert config["egress"] == nil
    end

    test "a second render of unmoved facts writes nothing", ctx do
      assert :ok = render(ctx.laptop)
      assert :ok = render(ctx.laptop)

      assert [%{revision: 1}] = worlds(ctx.laptop)
      assert [%{revision: 1}] = configs(ctx.laptop)
      assert [%{seq: 1}] = changes(ctx.laptop)
    end

    test "a new reach grant moves the World and announces it", ctx do
      assert :ok = render(ctx.laptop)

      relay = relay(ctx)

      {:ok, _reach} =
        Overlay.grant_reach(ctx.scope, %{
          grantee_node_id: ctx.laptop.id,
          service_id: relay.id,
          basis: :explicit,
          basis_ref: nil,
          expires_at: @expires_at
        })

      assert :ok = render(ctx.laptop)

      assert [_first, %WorldRevision{revision: 2, rendered: world}] =
               Enum.sort_by(worlds(ctx.laptop), & &1.revision)

      assert [%Change{seq: 1}, %Change{seq: 2, world_revision: 2}] =
               Enum.sort_by(changes(ctx.laptop), & &1.seq)

      # The path it just opened, beside the one the grant earned.
      assert Enum.map(world["filters"], & &1["ports"]) == [[443], [8443]]

      # And the config document did not move: a filter is not something the
      # node is told about.
      assert [%{revision: 1}] = configs(ctx.laptop)
    end

    test "a config-only change writes a config revision and no change row", ctx do
      relay = relay(ctx)
      {:ok, egress} = Overlay.select_egress_service(ctx.scope, network_of(ctx.scope), relay.id)

      {:ok, _reach} =
        Overlay.grant_reach(ctx.scope, %{
          grantee_node_id: ctx.laptop.id,
          service_id: relay.id,
          basis: :org_egress_selection,
          basis_ref: egress.id,
          expires_at: @expires_at
        })

      assert :ok = render(ctx.laptop)
      assert [%{revision: 1, rendered: %{"egress" => egress}}] = configs(ctx.laptop)
      assert egress["preflight_allow"] == []

      # The allowlist is display and preflight only — it changes what the node
      # is told and nothing about which packets are allowed anywhere.
      {:ok, _egress} =
        Overlay.set_egress_allowlist(ctx.scope, network_of(ctx.scope), ["*.github.com"])

      assert :ok = render(ctx.laptop)

      assert [_first, %{revision: 2, rendered: %{"egress" => moved}}] =
               Enum.sort_by(configs(ctx.laptop), & &1.revision)

      assert moved["preflight_allow"] == ["*.github.com"]

      # The World is a cursor the head walks; the config is a document the node
      # pulls. Nothing was announced.
      assert [%{revision: 1}] = worlds(ctx.laptop)
      assert [%{seq: 1}] = changes(ctx.laptop)
    end

    test "approving a service makes it leasable by the gateway, at its address", ctx do
      assert :ok = render(ctx.gateway.node)

      assert [%NodeConfigRevision{revision: 1, rendered: before}] = configs(ctx.gateway.node)

      # Its own listener, and nothing to lease: the organization publishes
      # nothing yet, so there is nothing for the door to reach.
      assert Enum.map(before["services"], & &1["kind"]) == ["gateway"]
      assert before["leasable"] == []

      # An approval derives the platform-default path from the gateway to the
      # new listener, and that path is what puts it in this directory.
      relay = relay(ctx)

      assert :ok = render(ctx.gateway.node)

      assert [_first, %NodeConfigRevision{revision: 2, rendered: config}] =
               Enum.sort_by(configs(ctx.gateway.node), & &1.revision)

      grant = Repo.get_by!(NodeGrant, node_id: ctx.server.id)

      assert [%{"id" => id, "kind" => "egress", "state" => "approved", "port" => 8443} = leased] =
               config["leasable"]

      assert id == relay.id

      # The HOST's address, in the organization the listener was declared in —
      # what a lease dials, and never the gateway's own.
      assert leased["address"] == grant_address_string(grant)
      refute leased["address"] == hd(config["grants"])["address"]

      # And the gateway's own list did not move: `services` means what this
      # node hosts, in every document.
      assert Enum.map(config["services"], & &1["kind"]) == ["gateway"]
    end

    test "a path the gateway holds to a service on its own node leases nothing, and one on " <>
           "another node is still leased",
         ctx do
      relay = relay(ctx)
      own = relay(%{ctx | server: ctx.gateway.node}, 9443)

      {:ok, path} =
        Overlay.grant_reach(ctx.scope, %{
          grantee_node_id: ctx.gateway.node.id,
          service_id: own.id,
          basis: :explicit,
          expires_at: @expires_at
        })

      assert path.status == :active
      assert :ok = render(ctx.gateway.node)
      assert [%NodeConfigRevision{rendered: config}] = configs(ctx.gateway.node)

      # It hosts both, and leases neither of them.
      assert Enum.map(config["services"], & &1["port"]) == [443, 9443]
      assert Enum.map(config["leasable"], & &1["id"]) == [relay.id]
    end

    test "a revoked node renders nothing", ctx do
      {:ok, _node} =
        Overlay.revoke_node(ctx.scope, ctx.laptop, network_of(ctx.scope), "seized")

      assert [%Change{kind: "removed"} = removal] = changes(ctx.laptop)

      assert :ok = render(ctx.laptop)

      assert worlds(ctx.laptop) == []
      assert configs(ctx.laptop) == []
      assert changes(ctx.laptop) == [removal]
    end

    test "a node with no grant anywhere renders nothing", ctx do
      {:ok, ungranted} =
        Overlay.enroll_node(ctx.scope, %{
          name: "not-yet",
          head_node_id: "hn-not-yet",
          user_id: ctx.scope.id
        })

      assert :ok = render(ungranted)

      assert worlds(ungranted) == []
      assert configs(ungranted) == []
    end

    test "a node in an organization with no gateway renders nothing" do
      # No `gateway_fixture/2` here: this is the ordinary state of a worktree
      # before S4, and a node with no gateway has no name to resolve and no CA
      # to pin.
      scope = overlay_scope_fixture()
      {laptop, _grant} = user_node_fixture(scope)

      assert :ok = render(laptop)

      assert worlds(laptop) == []
      assert configs(laptop) == []
    end

    test "it reports what it wrote as telemetry", ctx do
      handler = "render-worker-test-#{System.unique_integer([:positive])}"
      test = self()

      :telemetry.attach(
        handler,
        [:sixnet, :overlay, :render],
        fn _event, measurements, metadata, _config ->
          send(test, {:render, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      assert :ok = render(ctx.laptop)

      assert_received {:render, measurements, metadata}
      assert metadata == %{node_id: ctx.laptop.id, outcome: :rendered}
      assert measurements.world_revisions == 1
      assert measurements.config_revisions == 1
      assert is_integer(measurements.duration_ms)

      assert :ok = render(ctx.laptop)

      assert_received {:render, unchanged, %{outcome: :unchanged}}
      assert unchanged.world_revisions == 0
      assert unchanged.config_revisions == 0
    end
  end

  describe "the render mark" do
    test "a render that wrote both documents marks itself rendered", ctx do
      assert :ok = render(ctx.laptop)
      assert %RenderMark{outcome: :rendered} = mark(ctx.laptop)
    end

    test "a render that moved nothing still marks itself", ctx do
      assert :ok = render(ctx.laptop)
      assert :ok = render(ctx.laptop)

      # The whole reason the mark exists: `world_revisions` says 1 here and
      # would say 1 for a node nobody had rendered again in a year, so the
      # reconciler could not tell the two apart.
      assert %RenderMark{outcome: :unchanged} = mark(ctx.laptop)
      assert [%{revision: 1}] = worlds(ctx.laptop)
    end

    test "a revoked node marks itself revoked", ctx do
      {:ok, _node} = Overlay.revoke_node(ctx.scope, ctx.laptop, network_of(ctx.scope), "seized")

      assert :ok = render(ctx.laptop)
      assert %RenderMark{outcome: :revoked} = mark(ctx.laptop)
    end

    test "a node with no grant anywhere marks itself ungranted", ctx do
      {:ok, ungranted} =
        Overlay.enroll_node(ctx.scope, %{
          name: "not-yet",
          head_node_id: "hn-not-yet",
          user_id: ctx.scope.id
        })

      assert :ok = render(ungranted)
      assert %RenderMark{outcome: :ungranted} = mark(ungranted)
    end

    test "a node whose organization has no gateway marks itself awaiting one" do
      scope = overlay_scope_fixture()
      {laptop, _grant} = user_node_fixture(scope)

      assert :ok = perform_job(RenderWorker, %{"node_id" => laptop.id})
      assert %RenderMark{outcome: :awaiting_gateway} = Repo.get!(RenderMark, laptop.id)
    end

    test "the watermark is a wall clock read inside the render", ctx do
      before = DateTime.utc_now()
      assert :ok = render(ctx.laptop)
      after_render = DateTime.utc_now()

      # `now()` would be the transaction's start — and under the test sandbox
      # that is before this test began, so a mark dated from it would fail the
      # first assertion. `clock_timestamp()` is the instant the render actually
      # took its lock and looked.
      %RenderMark{rendered_at: at} = mark(ctx.laptop)
      assert DateTime.compare(at, before) in [:gt, :eq]
      assert DateTime.compare(at, after_render) in [:lt, :eq]
    end

    test "a grant deleted under the renderer takes its service with it", ctx do
      # There is no test here for a mark written by a render that failed,
      # because there is no way to make one fail: `place!/3` raises on a
      # service whose node holds no grant, and `node_services_node_grants_fkey`
      # cascades, so deleting the grant deletes the service. The organization
      # is back to having no gateway rather than a broken one — which is what
      # makes that raise a claim about a database nobody can produce, and what
      # this asserts.
      Repo.delete_all(from(grant in NodeGrant, where: grant.node_id == ^ctx.gateway.node.id))

      assert :ok = render(ctx.laptop)
      assert %RenderMark{outcome: :awaiting_gateway} = mark(ctx.laptop)
    end
  end

  # `Sixnet.Overlay.RenderOutboxConcurrencyTest` proves the rule on real
  # connections, where one transaction can be open across another's commit.
  # What is here needs only one.
  describe "the job enqueue/1 answers with" do
    test "outside a transaction there is one waiting render per node, whatever asks", ctx do
      clear_renders()

      assert {:ok, [first]} = RenderWorker.enqueue([ctx.laptop.id])
      assert {:ok, [again, other]} = RenderWorker.enqueue([ctx.laptop.id, ctx.server.id])

      # The second call is given the job already waiting, not a new one — which
      # is what makes it safe for the reconciler to ask every minute.
      assert again.id == first.id
      assert again.conflict?
      refute other.conflict?
      refute other.id == first.id

      assert render_jobs() == 2
    end

    test "it answers one job per node, in the order asked", ctx do
      clear_renders()

      ids = [ctx.server.id, ctx.laptop.id, ctx.server.id, ctx.gateway.node.id]

      assert {:ok, jobs} = RenderWorker.enqueue(ids)
      assert Enum.map(jobs, & &1.args["node_id"]) == Enum.uniq(ids)
      assert render_jobs() == 3

      assert {:ok, []} = RenderWorker.enqueue([])
    end

    test "a render already executing is joined by nobody", ctx do
      clear_renders()

      assert {:ok, [executing]} = RenderWorker.enqueue([ctx.laptop.id])

      # No queue is running under `testing: :manual`, so the state a queue
      # would set is set here.
      {:ok, executing} =
        executing |> Ecto.Changeset.change(state: "executing") |> Repo.update()

      assert {:ok, [queued]} = RenderWorker.enqueue([ctx.laptop.id])

      # The executing job read its rows before this fact existed and can never
      # render it. Joining it would lose the fact until the reconciler's next
      # minute.
      refute queued.conflict?
      refute queued.id == executing.id
      assert render_jobs() == 2

      assert {:ok, [third]} = RenderWorker.enqueue([ctx.laptop.id])
      assert third.id == queued.id
      assert render_jobs() == 2
    end

    test "a job waiting to run later or to retry is joined from outside a transaction", ctx do
      for state <- ~w(scheduled retryable) do
        clear_renders()

        assert {:ok, [waiting]} = RenderWorker.enqueue([ctx.laptop.id])
        {:ok, _waiting} = waiting |> Ecto.Changeset.change(state: state) |> Repo.update()

        assert {:ok, [again]} = RenderWorker.enqueue([ctx.laptop.id])
        assert again.id == waiting.id
        assert render_jobs() == 1
      end
    end

    test "the job says which transaction queued it, and one queued outside says nothing", ctx do
      clear_renders()

      assert {:ok, [outside]} = RenderWorker.enqueue([ctx.laptop.id])
      refute Map.has_key?(outside.meta, "queued_in")

      {:ok, {inside, transaction}} =
        Repo.transaction(fn ->
          {:ok, [inside]} = RenderWorker.enqueue([ctx.server.id])
          %{rows: [[transaction]]} = Repo.query!("SELECT pg_current_xact_id()::text")
          {inside, transaction}
        end)

      assert Repo.get!(Oban.Job, inside.id).meta == %{"queued_in" => transaction}
    end

    # Postgres takes 65,535 parameters in a statement and an insert sends nine
    # a job, so 7,282 jobs in one statement is an error. A fleet is queued in
    # one call by a root change, inside its transaction, and by the operator's
    # re-render, outside one.
    test "more nodes than one statement can carry are queued, and joined when asked again" do
      clear_renders()

      outside = for _ <- 1..8_000, do: Ecto.UUID.generate()
      assert {:ok, jobs} = RenderWorker.enqueue(outside)
      assert Enum.map(jobs, & &1.args["node_id"]) == outside
      refute Enum.any?(jobs, & &1.conflict?)

      assert {:ok, again} = RenderWorker.enqueue(outside)
      assert Enum.map(again, & &1.id) == Enum.map(jobs, & &1.id)
      assert Enum.all?(again, & &1.conflict?)

      inside = for _ <- 1..8_000, do: Ecto.UUID.generate()

      {:ok, {jobs, again}} =
        Repo.transaction(fn ->
          {:ok, jobs} = RenderWorker.enqueue(inside)
          {:ok, again} = RenderWorker.enqueue(inside)
          {jobs, again}
        end)

      assert Enum.map(jobs, & &1.args["node_id"]) == inside
      refute Enum.any?(jobs, & &1.conflict?)
      assert Enum.map(again, & &1.id) == Enum.map(jobs, & &1.id)
      assert Enum.all?(again, & &1.conflict?)

      assert render_jobs() == 16_000
    end

    # `Oban.insert_all/2` ignores a worker's unique key, so one put back would
    # be inert here and fail nothing else. It would not be inert for a caller
    # that inserted a render with `Oban.insert/1`: that insert would answer
    # with a job it did not write, which is the defect.
    test "the worker has no unique key" do
      refute Keyword.has_key?(RenderWorker.__opts__(), :unique)
    end

    # What the sandbox hides. Every transaction of a sandboxed test is inside
    # the one the sandbox opened, so they all carry its id, and a job the
    # first left waiting is this transaction's own as far as `enqueue/1` can
    # tell. `Sixnet.Overlay.RenderOutboxConcurrencyTest` commits on
    # connections of its own, and is where "a job another transaction left
    # waiting is not joined" is proved. Nothing in this file can prove it.
    test "in the sandbox two transactions carry one id, so the second joins the first's job",
         ctx do
      clear_renders()

      queue = fn ->
        Repo.transaction(fn ->
          {:ok, [job]} = RenderWorker.enqueue([ctx.laptop.id])
          %{rows: [[transaction]]} = Repo.query!("SELECT pg_current_xact_id()::text")
          {job, transaction}
        end)
      end

      assert {:ok, {first, transaction}} = queue.()
      assert {:ok, {second, ^transaction}} = queue.()

      assert second.id == first.id
      assert second.conflict?
    end
  end

  describe "what a render absorbs" do
    # A job as a queue hands it over: marked executing, and read back from
    # the table.
    defp started(job) do
      {:ok, job} =
        job
        |> Ecto.Changeset.change(state: "executing", attempt: 1, attempted_at: DateTime.utc_now())
        |> Repo.update()

      Repo.get!(Oban.Job, job.id)
    end

    defp queued(node, state \\ "available") do
      {:ok, job} = Oban.insert(RenderWorker.new(%{node_id: node.id}))
      {:ok, job} = job |> Ecto.Changeset.change(state: state) |> Repo.update()
      job
    end

    defp state(job), do: Repo.get!(Oban.Job, job.id).state

    test "the first render that succeeds cancels every other waiting job for its node", ctx do
      clear_renders()

      running = started(queued(ctx.laptop))
      available = queued(ctx.laptop)
      scheduled = queued(ctx.laptop, "scheduled")
      retryable = queued(ctx.laptop, "retryable")

      assert :ok = RenderWorker.perform(running)

      for absorbed <- [available, scheduled, retryable] do
        assert %Oban.Job{state: "cancelled", cancelled_at: %DateTime{}, meta: meta} =
                 Repo.get!(Oban.Job, absorbed.id)

        assert meta["absorbed_by"] == running.id
      end

      # Nothing is left to render the node again, and the one render did it.
      assert {:ok, [next]} = RenderWorker.enqueue([ctx.laptop.id])
      refute next.conflict?
      assert [%WorldRevision{revision: 1}] = worlds(ctx.laptop)
    end

    test "it leaves alone itself, a render already executing, and every other node's", ctx do
      clear_renders()

      running = started(queued(ctx.laptop))
      beside = started(queued(ctx.laptop))
      elsewhere = queued(ctx.server)

      assert :ok = RenderWorker.perform(running)

      # Still executing: Oban completes it when `perform/1` answers.
      assert state(running) == "executing"
      assert state(beside) == "executing"
      assert state(elsewhere) == "available"
    end

    test "a render that fails cancels nothing", ctx do
      clear_renders()

      nobody = %{id: Ecto.UUID.generate()}
      running = started(queued(nobody))
      behind = queued(nobody)
      beside = queued(ctx.laptop)

      # There is no such node, so the load raises and the transaction with it.
      assert_raise Ecto.NoResultsError, fn -> RenderWorker.perform(running) end

      assert state(behind) == "available"
      assert state(beside) == "available"
    end

    test "a render nothing queued, called by hand, absorbs what is waiting", ctx do
      clear_renders()

      waiting = queued(ctx.laptop)

      assert :ok = RenderWorker.perform(%Oban.Job{args: %{"node_id" => ctx.laptop.id}})

      assert %Oban.Job{state: "cancelled", meta: %{"absorbed_by" => nil}} =
               Repo.get!(Oban.Job, waiting.id)
    end
  end

  # A fact is rendered because it queues its renders in its own transaction. A
  # caller outside one is a sweep of facts that have committed. Source does not
  # say which a caller is, so each says it here.
  describe "who queues renders" do
    @in_the_facts_transaction [
      "ca_rotation.ex enqueue_fleet",
      "egress_selection.ex append",
      "grants.ex deactivate_link_guest",
      "grants.ex enqueue_after_grant_change",
      "nodes.ex append",
      "nodes.ex render_tenant_places",
      "org_links.ex close",
      "org_links.ex enqueue_consumers",
      "org_links.ex reconcile",
      "policies.ex clear",
      "policies.ex write",
      "reach_grants.ex append",
      "roster.ex close_network",
      "roster.ex reopen_network",
      "services.ex append_projected"
    ]

    @outside_any [
      # `rerender/0`; `stage/0` and `retire/1` are in theirs.
      "ca_rotation.ex enqueue_fleet",
      "derp_convergence.ex rerender",
      # Both of its steps.
      "far_ends_worker.ex steps",
      "node_update/reconciler.ex perform",
      "org_links.ex enqueue_consumers",
      "origin_backfill.ex run",
      "reconcile_worker.ex perform"
    ]

    test "is one of these, in its fact's transaction or outside any" do
      listed = Enum.uniq(@in_the_facts_transaction ++ @outside_any)

      assert {[], []} == {callers() -- listed, listed -- callers()}, """
      Not listed: #{inspect(callers() -- listed)}
      Listed and not there: #{inspect(listed -- callers())}

      Put each function that queues renders in the list it belongs to. One that
      a fact calls queues them in the transaction that writes the fact
      (`Sixnet.Overlay.RenderWorker.enqueue/3`).
      """
    end

    @doors [
      RenderWorker: :enqueue,
      RenderWorker: :enqueue_organization,
      Overlay: :enqueue_network_render,
      Overlay: :enqueue_organization_render
    ]

    defp callers do
      for path <- Path.wildcard("lib/**/*.ex"),
          {name, body} <- functions(path),
          calls?(body),
          uniq: true do
        "#{Path.relative_to(path, "lib/sixnet/overlay")} #{name}"
      end
    end

    defp functions(path) do
      {_ast, found} =
        path
        |> File.read!()
        |> Code.string_to_quoted!()
        |> Macro.prewalk([], fn
          {kind, _, [head | body]} = node, found when kind in [:def, :defp] ->
            {node, [{named(head), body} | found]}

          node, found ->
            {node, found}
        end)

      found
    end

    defp named({:when, _, [head | _]}), do: named(head)
    defp named({name, _, _}), do: name

    defp calls?(body) do
      {_ast, calls?} =
        Macro.prewalk(body, false, fn
          {{:., _, [{:__aliases__, _, module}, name]}, _, _} = node, calls? ->
            {node, calls? or {List.last(module), name} in @doors}

          node, calls? ->
            {node, calls?}
        end)

      calls?
    end
  end

  describe "the index on waiting renders" do
    # Every `SELECT` the worker makes on `oban_jobs` while `fun` runs, with
    # the values it was given.
    defp lookups(fun) do
      handler = {__MODULE__, make_ref()}
      test = self()

      :ok =
        :telemetry.attach(
          handler,
          [:sixnet, :repo, :query],
          fn _event, _measurements, %{query: query, params: params}, _config ->
            if self() == test and query =~ ~r/^(SELECT|UPDATE) .*FROM "oban_jobs"/ do
              send(test, {:lookup, query, params})
            end
          end,
          nil
        )

      try do
        fun.()
      after
        :telemetry.detach(handler)
      end

      Stream.repeatedly(fn ->
        receive do
          {:lookup, query, params} -> {query, params}
        after
          0 -> nil
        end
      end)
      |> Enum.take_while(& &1)
    end

    test "is what each of the worker's three lookups reads", ctx do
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

      running = started(queued(ctx.laptop))

      statements =
        lookups(fn ->
          {:ok, [_joined]} = RenderWorker.enqueue([ctx.laptop.id])
          {:ok, _queued} = Repo.transaction(fn -> RenderWorker.enqueue([ctx.laptop.id]) end)
          :ok = RenderWorker.perform(running)
        end)

      # Outside a transaction, inside one, and the cancel as a render starts.
      assert [{outside, _}, {inside, _}, {cancel, _}] = statements
      refute outside =~ "queued_in"
      assert inside =~ "queued_in"
      assert cancel =~ "FOR UPDATE SKIP LOCKED"

      # Outside a transaction the lookup passes over a job a render holds, and
      # inside one it has no need to: its own jobs are held by nobody.
      # It writes the job it joins, which a transaction does not to its own.
      assert outside =~ "FOR UPDATE SKIP LOCKED"
      assert outside =~ ~s(UPDATE "oban_jobs")
      refute inside =~ "FOR UPDATE"
      refute inside =~ "UPDATE"

      # The index is partial: the planner reads it only for a query that says,
      # in so many words, what its predicate says. A worker renamed, or a state
      # added to one side and not the other, and none of these plans names it.
      #
      # Each is planned as a prepared statement is once its plan is cached,
      # without the values. A worker or a state that was bound and not written
      # into the query would be unknown then, and the index unusable.
      Repo.query!("SET LOCAL plan_cache_mode = force_generic_plan")

      for {{query, params}, n} <- Enum.with_index(statements) do
        Repo.query!("PREPARE render_lookup_#{n} AS " <> query)

        %{rows: plan} =
          Repo.query!(
            "EXPLAIN EXECUTE render_lookup_#{n}(#{Enum.map_join(params, ", ", &literal/1)})"
          )

        Repo.query!("DEALLOCATE render_lookup_#{n}")

        assert Enum.join(plan, "\n") =~ "oban_jobs_overlay_render_waiting_index",
               "this lookup does not read the index:\n#{query}\n#{Enum.join(plan, "\n")}"
      end
    end

    # Which waiting jobs are free is read by a subquery that locks them, inside
    # the statement that writes them. A plan may run a subquery again for every
    # row beside it, and with thousands of renders waiting that is past the
    # 15 s a statement has.
    test "is read once by a join from outside a transaction, whatever its plan" do
      Repo.delete_all(Oban.Job)
      [first | _] = node_ids = for _ <- 1..50, do: Ecto.UUID.generate()
      {:ok, [_queued]} = RenderWorker.enqueue([first])

      # The statement the worker sends, and not a copy of it.
      assert [{query, [[^first]]}] = lookups(fn -> RenderWorker.enqueue([first]) end)

      # The plan is made while the table holds one job, and every way to join
      # that reads each side once is off: the plan a connection can be left
      # holding when the table was last counted nearly empty.
      Repo.query!("ANALYZE oban_jobs")
      Repo.query!("SET LOCAL plan_cache_mode = force_generic_plan")

      for off <- ~w(hashjoin mergejoin indexscan indexonlyscan bitmapscan material) do
        Repo.query!("SET LOCAL enable_#{off} = off")
      end

      Repo.query!("PREPARE render_join AS " <> query)
      Repo.query!("EXPLAIN EXECUTE render_join(#{literal([first])})")

      {:ok, _jobs} = RenderWorker.enqueue(node_ids)

      %{rows: [[[%{"Plan" => plan}]]]} =
        Repo.query!("EXPLAIN (ANALYZE, FORMAT JSON) EXECUTE render_join(#{literal(node_ids)})")

      Repo.query!("DEALLOCATE render_join")

      # The counts `ANALYZE` writes outlive the test's rollback, and "one job"
      # is not a count to leave to the tests that follow.
      Repo.query!("ANALYZE oban_jobs")

      assert [locked] = plan |> steps() |> Enum.filter(&(&1["Node Type"] == "LockRows"))
      assert locked["Actual Loops"] == 1
      assert locked["Actual Rows"] == 50
      assert plan["Actual Rows"] == 50
    end

    defp steps(plan), do: [plan | Enum.flat_map(plan["Plans"] || [], &steps/1)]

    # A value as SQL text. Only node ids and transaction ids pass through here.
    defp literal(values) when is_list(values),
      do: "ARRAY[#{Enum.map_join(values, ", ", &literal/1)}]::text[]"

    defp literal(value) when is_binary(value) do
      true = value =~ ~r/^[0-9a-f-]+$/
      "'#{value}'"
    end
  end

  describe "a render already executing" do
    test "a fact that commits mid-render reaches the World on the next one", ctx do
      relay = relay(ctx)
      clear_renders()

      # The World as it stands: one revision, one change.
      assert :ok = render(ctx.laptop)
      assert [%WorldRevision{revision: 1}] = worlds(ctx.laptop)
      assert Enum.map(changes(ctx.laptop), & &1.seq) == [1]

      # A render in flight, which is the one incomplete state the unique key
      # leaves out — see the moduledoc.
      assert {:ok, executing} = Oban.insert(RenderWorker.new(%{node_id: ctx.laptop.id}))

      {:ok, _executing} =
        executing |> Ecto.Changeset.change(state: "executing") |> Repo.update()

      {:ok, _reach} =
        Overlay.grant_reach(ctx.scope, %{
          grantee_node_id: ctx.laptop.id,
          service_id: relay.id,
          basis: :explicit,
          basis_ref: nil,
          expires_at: @expires_at
        })

      # The append did not join the job in flight — that one loaded its rows
      # before this path existed — so a second render is waiting.
      assert render_jobs() == 3

      # Both run. The first carries the new path; the second finds nothing
      # moved and spends no change seq, which is what keeps the head from being
      # woken for a document it already holds.
      assert :ok = render(ctx.laptop)
      assert :ok = render(ctx.laptop)

      assert [1, 2] = Enum.sort(Enum.map(worlds(ctx.laptop), & &1.revision))
      assert Enum.sort(Enum.map(changes(ctx.laptop), & &1.seq)) == [1, 2]

      assert [%WorldRevision{rendered: latest}] =
               Enum.filter(worlds(ctx.laptop), &(&1.revision == 2))

      assert 8443 in Enum.flat_map(latest["filters"], & &1["ports"])
    end
  end

  describe "the gateway's approval" do
    test "renders every node that was waiting for one" do
      scope = overlay_scope_fixture()
      {laptop, _grant} = user_node_fixture(scope)
      {server, _grant} = machine_node_fixture(scope)

      for node <- [laptop, server] do
        {:ok, api} =
          Overlay.declare_service(scope, node, %{
            organization_id: scope.network_id,
            kind: :api,
            port: 8080,
            destination: nil
          })

        {:ok, _api} = Overlay.approve_service(scope, api, "the node's own listener")
      end

      # Nothing to render while the tenant has no mothership, for either of
      # them: both documents name the gateway.
      assert :ok = perform_job(RenderWorker, %{"node_id" => laptop.id})
      assert Repo.all(from(w in WorldRevision, where: w.node_id == ^laptop.id)) == []

      clear_renders()
      gateway = gateway_fixture(scope)

      # Every node holding a live grant here, not just the gateway's own: until
      # this moment nothing in the tenant had a mothership to derive a path to.
      for node <- [laptop, server, gateway.node] do
        assert_enqueued(worker: RenderWorker, args: %{"node_id" => node.id})
      end

      for node <- [laptop, server] do
        assert :ok = perform_job(RenderWorker, %{"node_id" => node.id})

        assert [%WorldRevision{rendered: world}] =
                 Repo.all(from(w in WorldRevision, where: w.node_id == ^node.id))

        # The path to the mothership, and the mothership's path back to what
        # this node publishes. Both are design §8 platform defaults, and both
        # were underivable an instant ago.
        assert Enum.map(world["filters"], & &1["ports"]) == [[443], [8080]]
      end
    end
  end

  describe "enqueue/1, from the ledger appends" do
    test "a node event queues that node", ctx do
      clear_renders()

      {:ok, _node} = Overlay.rename_node(ctx.scope, ctx.laptop, "renamed")

      # This node and no other. A node's own stream carries nothing any other
      # node's document reads.
      assert queued_node_ids() == [ctx.laptop.id]
    end

    test "a node event rolled back queues nothing", ctx do
      clear_renders()

      assert {:error, :abandoned} =
               Repo.transact(fn ->
                 {:ok, _node} = Overlay.rename_node(ctx.scope, ctx.laptop, "renamed")
                 {:error, :abandoned}
               end)

      refute_enqueued(worker: RenderWorker)
    end

    test "a grant queues the node it placed and the gateway it reached", ctx do
      node = enrolled(ctx)
      clear_renders()

      {:ok, _grant} = Overlay.grant_address(ctx.scope, node, network_of(ctx.scope))

      # The node, because it now has an address, a name and a DNS answer; and
      # the gateway, because the grant earned a path to it and a path told to
      # one end only is a connection that opens and is then dropped.
      assert queued_node_ids() == Enum.sort([node.id, ctx.gateway.node.id])
    end

    test "a grant rolled back queues nothing", ctx do
      node = enrolled(ctx)
      clear_renders()

      assert {:error, :abandoned} =
               Repo.transact(fn ->
                 {:ok, _grant} = Overlay.grant_address(ctx.scope, node, network_of(ctx.scope))
                 {:error, :abandoned}
               end)

      refute_enqueued(worker: RenderWorker)
    end

    test "declaring a service queues its host", ctx do
      clear_renders()

      {:ok, _service} =
        Overlay.declare_service(ctx.scope, ctx.server, %{
          organization_id: ctx.scope.network_id,
          kind: :egress,
          port: 8443,
          destination: nil
        })

      # Nothing reaches a declared service yet, and the host's own config
      # document lists what it publishes whether or not it is approved.
      assert queued_node_ids() == [ctx.server.id]
    end

    test "approving a service queues its host and the gateway that may now reach it", ctx do
      {:ok, service} =
        Overlay.declare_service(ctx.scope, ctx.server, %{
          organization_id: ctx.scope.network_id,
          kind: :egress,
          port: 8443,
          destination: nil
        })

      clear_renders()

      {:ok, _approved} = Overlay.approve_service(ctx.scope, service, "the relay we run")

      # The host, whose own document lists what it publishes; and the gateway,
      # because the approval opened its platform-default path to the listener
      # and its document is the directory that path is resolved through.
      assert queued_node_ids() == Enum.sort([ctx.server.id, ctx.gateway.node.id])
    end

    test "declaring a service rolled back queues nothing", ctx do
      clear_renders()

      assert {:error, :abandoned} =
               Repo.transact(fn ->
                 {:ok, _service} =
                   Overlay.declare_service(ctx.scope, ctx.server, %{
                     organization_id: ctx.scope.network_id,
                     kind: :egress,
                     port: 8443,
                     destination: nil
                   })

                 {:error, :abandoned}
               end)

      refute_enqueued(worker: RenderWorker)
    end

    test "withdrawing a service queues its host and everything that reached it", ctx do
      relay = relay(ctx)

      {:ok, _reach} =
        Overlay.grant_reach(ctx.scope, %{
          grantee_node_id: ctx.laptop.id,
          service_id: relay.id,
          basis: :explicit,
          basis_ref: nil,
          expires_at: @expires_at
        })

      clear_renders()

      {:ok, _service} = Overlay.remove_service(ctx.scope, relay, "stopped listening")

      # The host, because its own config document lists what it publishes; and
      # every grantee, because a filter to a listener that is gone is a filter
      # nobody may keep enforcing. The gateway is among them: the relay's
      # approval earned it a path in.
      assert queued_node_ids() ==
               Enum.sort([ctx.server.id, ctx.laptop.id, ctx.gateway.node.id])
    end

    test "a reach grant queues both ends of the path", ctx do
      relay = relay(ctx)
      clear_renders()

      {:ok, _reach} =
        Overlay.grant_reach(ctx.scope, %{
          grantee_node_id: ctx.laptop.id,
          service_id: relay.id,
          basis: :explicit,
          basis_ref: nil,
          expires_at: @expires_at
        })

      # The grantee learns which packets it may send; the host learns which it
      # must admit.
      assert queued_node_ids() == Enum.sort([ctx.laptop.id, ctx.server.id])
    end

    test "a reach grant rolled back queues nothing", ctx do
      relay = relay(ctx)
      clear_renders()

      assert {:error, :abandoned} =
               Repo.transact(fn ->
                 {:ok, _reach} =
                   Overlay.grant_reach(ctx.scope, %{
                     grantee_node_id: ctx.laptop.id,
                     service_id: relay.id,
                     basis: :explicit,
                     basis_ref: nil,
                     expires_at: @expires_at
                   })

                 {:error, :abandoned}
               end)

      # The job is in the transaction, so it goes back with the fact. A render
      # owed by a path that never existed is a render nobody wants.
      refute_enqueued(worker: RenderWorker)
    end

    test "an egress decision queues the nodes that leave through the relay", ctx do
      _laptop_reach = egress_path(ctx, ctx.laptop)
      clear_renders()

      {:ok, _egress} =
        Overlay.set_egress_allowlist(ctx.scope, network_of(ctx.scope), ["*.github.com"])

      # The laptop's config document names the relay and the preflight list it
      # just changed. The server's and the gateway's do not mention egress at
      # all — `Sixnet.Overlay.Render.config_for/6` renders that block only
      # where the node holds a live `org_egress_selection` path — so a render
      # of either could only conclude `:unchanged`.
      assert queued_node_ids() == [ctx.laptop.id]
    end

    test "an egress decision rolled back queues nothing", ctx do
      _laptop_reach = egress_path(ctx, ctx.laptop)
      clear_renders()

      assert {:error, :abandoned} =
               Repo.transact(fn ->
                 {:ok, _egress} =
                   Overlay.set_egress_allowlist(ctx.scope, network_of(ctx.scope), [
                     "*.github.com"
                   ])

                 {:error, :abandoned}
               end)

      refute_enqueued(worker: RenderWorker)
    end

    test "revoking a node queues everything its removal reaches", ctx do
      relay = relay(ctx)
      {other, _grant} = machine_node_fixture(ctx.scope)

      for grantee <- [ctx.laptop, other] do
        {:ok, _reach} =
          Overlay.grant_reach(ctx.scope, %{
            grantee_node_id: grantee.id,
            service_id: relay.id,
            basis: :explicit,
            basis_ref: nil,
            expires_at: @expires_at
          })
      end

      clear_renders()

      {:ok, _node} = Overlay.revoke_node(ctx.scope, ctx.server, network_of(ctx.scope), "seized")

      # Four, and every one of them is owed a document that no longer says what
      # it said: the revoked host itself, both grantees whose filters to its
      # relay are gone, and the gateway at the far end of the platform paths
      # the host held. No writer here knows all four — each queues the far ends
      # of the stream its own append landed on.
      assert queued_node_ids() ==
               Enum.sort([ctx.server.id, ctx.laptop.id, other.id, ctx.gateway.node.id])
    end
  end
end
