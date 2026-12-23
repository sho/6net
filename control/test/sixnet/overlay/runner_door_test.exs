defmodule Sixnet.Overlay.RunnerDoorTest do
  @moduledoc """
  T23 (T-642 D3, X5, Z2): a computer runner's `vmrunner` door.

  A beat never declares the kind, whoever sends it. `RunnerDoorWorker` declares
  it from configuration, on a configured runner's node whose machine is the
  platform's, approves only what it first declares, and never removes it.
  Approved, only the platform's gateway holds a path to it. That it is the one
  kind the config document marks forwardable is `Sixnet.Overlay.RenderTest`'s.
  """

  # Configures the runner list in the application env, so not async.
  use Sixnet.DataCase, async: false
  use Oban.Testing, repo: Sixnet.Repo

  @moduletag :capture_log

  import ExUnit.CaptureLog
  import Plug.Conn
  import Plug.Test
  import Sixnet.OverlayFixtures

  alias Sixnet.Overlay.Network
  alias Sixnet.Actor
  alias Sixnet.Overlay
  alias Sixnet.Overlay.ComputerRunners
  alias Sixnet.Overlay.Inspection
  alias Sixnet.Overlay.NodeConfigRevision
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.NodeServiceEvent
  alias Sixnet.Overlay.ReachGrant
  alias Sixnet.Overlay.ReachGrantEvent
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Overlay.RunnerDoorWorker
  alias Sixnet.Overlay.Services
  alias SixnetWeb.OverlayRouter

  @opts OverlayRouter.init([])

  setup do
    previous = Application.get_env(:sixnet, ComputerRunners)
    :persistent_term.erase({RunnerDoorWorker, :causes})
    # What is no longer so is info, below the test env's level.
    Logger.put_module_level(RunnerDoorWorker, :info)

    on_exit(fn ->
      Application.put_env(:sixnet, ComputerRunners, previous)
      :persistent_term.erase({RunnerDoorWorker, :causes})
      Logger.delete_module_level(RunnerDoorWorker)
    end)

    configure([])

    scope = overlay_scope_fixture()
    platform = platform_scope(scope)
    gateway = gateway_fixture(platform)
    {runner, runner_grant, credential} = credentialled_machine_node_fixture(platform)

    %{
      scope: scope,
      platform: platform,
      gateway: gateway,
      runner: runner,
      runner_grant: runner_grant,
      runner_beat: [peer: grant_address_string(runner_grant), credential: credential]
    }
  end

  defp configure(node_ids) do
    runners = for {node_id, i} <- Enum.with_index(node_ids), do: %{id: "r#{i}", node_id: node_id}
    Application.put_env(:sixnet, ComputerRunners, runners: Jason.encode!(runners), retired: "")
  end

  # What one pass logged.
  defp pass, do: capture_log(fn -> assert :ok = perform_job(RunnerDoorWorker, %{}) end) |> ours()

  defp ours(log) do
    log |> String.split("\n") |> Enum.filter(&(&1 =~ ~r/vmrunner/)) |> Enum.join("\n")
  end

  defp actor, do: Actor.system(:test)

  defp beat(who, body) do
    conn(:post, "/overlay/self/presence", Jason.encode!(body))
    |> put_req_header("content-type", "application/json")
    |> put_req_header("x-overlay-peer", who[:peer])
    |> put_req_header("x-node-capver", "2")
    |> put_req_header("authorization", "Bearer " <> who[:credential])
    |> OverlayRouter.call(@opts)
  end

  defp doors(node) do
    Repo.all(from(s in NodeService, where: s.node_id == ^node.id and s.kind == :vmrunner))
  end

  defp live_grantees(service) do
    Repo.all(
      from(r in ReachGrant,
        where: r.service_id == ^service.id and r.status == :active,
        select: r.grantee_node_id
      )
    )
  end

  defp configs(nodes) do
    ids = Enum.map(nodes, & &1.id)

    Repo.all(
      from(c in NodeConfigRevision, where: c.node_id in ^ids, order_by: [c.node_id, c.revision])
    )
  end

  defp latest(revisions), do: Enum.take(revisions, -1)

  defp kinds(door) do
    Repo.all(
      from(e in NodeServiceEvent,
        where: e.node_service_id == ^door.id,
        order_by: e.seq,
        select: e.kind
      )
    )
  end

  # The `forwardable` values the node's document carries, rendered now.
  defp marks(node) do
    assert :ok = perform_job(RenderWorker, %{"node_id" => node.id})
    [%{rendered: rendered}] = latest(configs([node]))
    for %{"forwardable" => mark} <- rendered["services"], do: mark
  end

  defp written do
    {Repo.aggregate(NodeServiceEvent, :count), Repo.aggregate(ReachGrantEvent, :count)}
  end

  test "a pass declares and approves a configured runner's door, and only the platform's " <>
         "gateway holds a path to it",
       ctx do
    configure([ctx.runner.id])
    # Another platform machine's node, in the same organization.
    {_other, _grant} = machine_node_fixture(ctx.platform)

    assert pass() == ""

    assert [door] = doors(ctx.runner)
    assert door.status == :approved
    assert door.port == 7470
    assert door.organization_id == Network.platform_id()
    assert live_grantees(door) == [ctx.gateway.node.id]

    events = Repo.all(from(e in NodeServiceEvent, where: e.node_service_id == ^door.id))
    assert Enum.map(Enum.sort_by(events, & &1.seq), & &1.kind) == ["declared", "approved"]

    for event <- events do
      assert event.actor_kind == "system"
      assert event.actor_principal["detail"]["source"] == "computer_runner_config"
    end
  end

  test "a steady pass writes nothing", ctx do
    configure([ctx.runner.id])
    pass()

    before = written()
    assert pass() == ""
    assert written() == before
  end

  test "a pass with no runner configured writes nothing", ctx do
    before = written()
    assert pass() == ""
    assert written() == before
    assert doors(ctx.runner) == []
  end

  test "a person's Remove holds over two passes, and their Approve is the way back", ctx do
    configure([ctx.runner.id])
    pass()
    [door] = doors(ctx.runner)
    {:ok, _removed} = Overlay.remove_service(ctx.platform, door, "by hand")
    assert kinds(door) == ~w(declared approved removed)

    log = pass()
    assert log =~ "[error] Computer runner r0's vmrunner door is declared and waits for a person"
    assert log =~ door.id
    assert kinds(door) == ~w(declared approved removed declared)
    assert [%NodeService{status: :declared}] = doors(ctx.runner)
    assert live_grantees(door) == []
    assert marks(ctx.runner) == []

    before = written()
    assert pass() == ""
    assert written() == before

    {:ok, _approved} = Overlay.approve_service(ctx.platform, hd(doors(ctx.runner)), "back on")
    assert live_grantees(door) == [ctx.gateway.node.id]
    assert marks(ctx.runner) == [true]

    before = written()
    assert pass() =~ "[info] No longer so: Computer runner r0's vmrunner door is declared"
    assert pass() == ""
    assert written() == before

    # A Remove is a cause of its own, of a door that already waits as well.
    for _again <- 1..2 do
      {:ok, _removed} = Overlay.remove_service(ctx.platform, hd(doors(ctx.runner)), "again")
      assert pass() =~ "[error] Computer runner r0's vmrunner door is declared and waits"
    end
  end

  test "a door its grant's end removed gets no fact while the grant is inactive", ctx do
    configure([ctx.runner.id])
    pass()
    [door] = doors(ctx.runner)
    {:ok, _ended} = Overlay.deactivate_address(ctx.platform, ctx.runner_grant, "moved")
    assert kinds(door) == ~w(declared approved removed)

    before = written()
    assert pass() =~ ":node_not_granted"
    assert written() == before
    assert kinds(door) == ~w(declared approved removed)
  end

  test "a door no runner is configured for is kept, and reported once", ctx do
    configure([ctx.runner.id])
    pass()
    [door] = doors(ctx.runner)
    before = written()

    configure([])
    log = pass()
    assert log =~ "[error] vmrunner service #{door.id} stands on node #{ctx.runner.id}"
    assert pass() == ""

    assert [%NodeService{status: :approved}] = doors(ctx.runner)
    assert live_grantees(door) == [ctx.gateway.node.id]
    assert written() == before

    configure([ctx.runner.id])
    assert pass() =~ "[info] No longer so: vmrunner service #{door.id}"
    assert pass() == ""
  end

  test "approve/3 refuses a door no configured runner names, and a person may remove it", ctx do
    configure([ctx.runner.id])
    pass()
    [door] = doors(ctx.runner)
    {:ok, _removed} = Overlay.remove_service(ctx.platform, door, "by hand")
    pass()
    [waiting] = doors(ctx.runner)
    before = written()

    configure([])
    refusal = {:error, :runner_not_registered}
    assert Overlay.approve_service(ctx.platform, waiting, "back on") == refusal

    # Asked of the row, whatever the struct in hand says it is.
    assert Services.approve(actor(), %{waiting | kind: :ssh}, "back on") == refusal
    assert written() == before
    assert live_grantees(door) == []

    {:ok, _removed} = Overlay.remove_service(ctx.platform, waiting, "gone")
    assert [%NodeService{status: :removed}] = doors(ctx.runner)
    pass()
    assert [%NodeService{status: :removed}] = doors(ctx.runner)
  end

  test "an approved door whose runner is gone is not approved again, and stands", ctx do
    configure([ctx.runner.id])
    pass()
    [door] = doors(ctx.runner)
    configure([])

    assert Overlay.approve_service(ctx.platform, door, "again") ==
             {:error, :runner_not_registered}

    assert pass() =~ "[error] vmrunner service #{door.id} stands on node #{ctx.runner.id}"
    assert [%NodeService{status: :approved}] = doors(ctx.runner)
  end

  test "a runner that cannot be given its door is an error once per cause, and holds no other " <>
         "runner back",
       ctx do
    {customer, _grant} = machine_node_fixture(ctx.scope)
    # An address in the platform organization too, so only the machine's tenancy
    # stands between this node and a door.
    {:ok, _platform_grant} =
      Overlay.grant_address(ctx.platform, customer, network_of(ctx.platform))

    {ungranted, grant} = machine_node_fixture(ctx.platform)
    {:ok, _ended} = Overlay.deactivate_address(ctx.platform, grant, "moved")
    unknown = UUIDv7.generate()
    configure([unknown, customer.id, ungranted.id, ctx.runner.id])

    log = pass()
    assert log =~ "[error] Computer runner r0 has no vmrunner door: node #{unknown}"
    assert log =~ ":unknown_node"
    assert log =~ "[error] Computer runner r1 has no vmrunner door: node #{customer.id}"
    assert log =~ ":runner_not_registered"
    assert log =~ "[error] Computer runner r2 has no vmrunner door: node #{ungranted.id}"
    assert log =~ ":node_not_granted"

    assert doors(customer) == [] and doors(ungranted) == []
    assert [%NodeService{status: :approved}] = doors(ctx.runner)
    assert pass() == ""

    # The same runner, failing for another cause, says so.
    configure([ctx.gateway.node.id, customer.id, ungranted.id, ctx.runner.id])
    log = pass()
    assert log =~ "[info] No longer so: Computer runner r0 has no vmrunner door: node #{unknown}"
    refute log =~ "r1"
    refute log =~ "r2"
  end

  test "another kind on the port is an error, and left alone", ctx do
    configure([ctx.runner.id])

    {:ok, held} =
      Services.declare(actor(), ctx.runner, %{
        organization_id: Network.platform_id(),
        kind: :db,
        port: 7470,
        destination: "10.0.0.4:5432"
      })

    assert pass() =~ "{:port_taken, %{kind: :db}}"
    assert Repo.reload!(held).kind == :db
    assert doors(ctx.runner) == []
  end

  test "a revoked node is an error, and gets no door", ctx do
    stub_head!()
    configure([ctx.runner.id])

    {:ok, _revoked} =
      Overlay.revoke_node(ctx.platform, ctx.runner, network_of(ctx.platform), "gone")

    assert pass() =~ "[error] Computer runner r0 has no vmrunner door"
    assert doors(ctx.runner) == []
  end

  test "it runs every minute" do
    crontab =
      Application.fetch_env!(:sixnet, Oban)
      |> Keyword.fetch!(:plugins)
      |> Enum.find_value(fn
        {Oban.Plugins.Cron, opts} -> opts[:crontab]
        _plugin -> nil
      end)

    assert {"* * * * *", RunnerDoorWorker} in crontab
  end

  test "every server reader of the config document takes the mark: the renderer's compare, the " <>
         "node's own route and the admin's inspection; no other node's document carries it",
       ctx do
    configure([ctx.runner.id])
    {other, _grant} = machine_node_fixture(ctx.platform)
    pass()

    nodes = [ctx.runner, ctx.gateway.node, other]
    for node <- nodes, do: assert(:ok = perform_job(RenderWorker, %{"node_id" => node.id}))
    written = configs(nodes)

    # Rendered again, nothing moved: the stored document equals the fresh one.
    for node <- nodes, do: assert(:ok = perform_job(RenderWorker, %{"node_id" => node.id}))
    assert configs(nodes) == written

    route =
      conn(:get, "/overlay/self/config")
      |> put_req_header("x-overlay-peer", ctx.runner_beat[:peer])
      |> put_req_header("x-node-capver", "2")
      |> put_req_header("authorization", "Bearer " <> ctx.runner_beat[:credential])
      |> OverlayRouter.call(@opts)

    assert route.status == 200

    assert [%{"kind" => "vmrunner", "state" => "approved", "forwardable" => true}] =
             Jason.decode!(route.resp_body)["services"]

    {:ok, %{config: %{rendered: inspected}}} =
      Inspection.world(network_of(ctx.platform), ctx.runner.id, :current)

    assert [%{"forwardable" => true}] = inspected["services"]

    for node <- [ctx.gateway.node, other], %{rendered: rendered} <- configs([node]) do
      refute Enum.any?(rendered["services"], &Map.has_key?(&1, "forwardable"))
    end

    [%{rendered: gateway}] = latest(configs([ctx.gateway.node]))
    assert [door] = Enum.filter(gateway["leasable"], &(&1["kind"] == "vmrunner"))
    assert Enum.sort(Map.keys(door)) == ~w(address id kind org port state)
  end

  test "a beat naming the kind is refused kind_refused from a node no runner is configured on",
       ctx do
    conn = beat(ctx.runner_beat, %{version: "0.1.0", services: [%{kind: "vmrunner", port: 7470}]})

    assert conn.status == 422

    assert %{"error" => "kind_refused", "detail" => %{"kind" => "vmrunner"}} =
             Jason.decode!(conn.resp_body)

    assert doors(ctx.runner) == []
  end

  test "a configured runner's beat naming the kind is taken and declares nothing", ctx do
    configure([ctx.runner.id])

    conn = beat(ctx.runner_beat, %{version: "0.1.0", services: [%{kind: "vmrunner", port: 7470}]})

    assert conn.status == 204
    assert doors(ctx.runner) == []
  end

  test "declare/3 refuses the kind anywhere but a configured runner's node in the platform " <>
         "organization",
       ctx do
    {customer, _grant} = machine_node_fixture(ctx.scope)
    configure([ctx.runner.id, customer.id])

    door = fn node, org_id ->
      Services.declare(actor(), node, %{
        organization_id: org_id,
        kind: :vmrunner,
        port: 7470,
        destination: nil
      })
    end

    # A configured node whose machine is a customer's, in either organization.
    assert door.(customer, ctx.scope.network_id) == {:error, :runner_not_registered}
    assert door.(customer, Network.platform_id()) == {:error, :runner_not_registered}
    # The runner's own node, in a customer's organization.
    assert door.(ctx.runner, ctx.scope.network_id) == {:error, :runner_not_registered}

    # A platform machine's node that is no configured runner.
    configure([customer.id])
    assert door.(ctx.runner, Network.platform_id()) == {:error, :runner_not_registered}

    configure([ctx.runner.id])
    assert {:ok, %NodeService{kind: :vmrunner}} = door.(ctx.runner, Network.platform_id())
  end
end
