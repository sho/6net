defmodule SixnetWeb.GatewayMoveTest do
  @moduledoc """
  The gateway moved from one node to another by the operator's commands alone
  (`Sixnet.Release.gateway_move_key/1`, `gateway_move_begin/1`,
  `gateway_move_out_of/2` and `gateway_move_end/2`), as `docs/gateway-move.md` has them: the head
  reports the node that joins with the key, each network is moved in one
  transaction, and a tenant enrols over HTTP before, during and after.
  """

  # Not async, for the reason `SixnetWeb.GatewayBootstrapTest` is not.
  use SixnetWeb.ConnCase, async: false
  use Oban.Testing, repo: Sixnet.Repo

  # A render of the platform's own node says each time that the platform has
  # no login origin.
  @moduletag capture_log: true
  @moduletag :tmp_dir

  import Bitwise
  import Ecto.Query
  import ExUnit.CaptureIO
  import ExUnit.CaptureLog
  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Change
  alias Sixnet.Overlay.ComputerRunners
  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Overlay.GatewayBootstrap
  alias Sixnet.Overlay.GatewayMove
  alias Sixnet.Overlay.GatewayPlacementWorker
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.HeadRemovalWorker
  alias Sixnet.Overlay.Inspection
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeEvent
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeGrantEvent
  alias Sixnet.Overlay.Nodes
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.NodeServiceEvent
  alias Sixnet.Overlay.Platform
  alias Sixnet.Overlay.Policies
  alias Sixnet.Overlay.ReachGrant
  alias Sixnet.Overlay.ReachGrantEvent
  alias Sixnet.Overlay.ReachGrants
  alias Sixnet.Overlay.Render.Store
  alias Sixnet.Overlay.RenderMark
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Overlay.Services
  alias Sixnet.Release
  alias Sixnet.Repo
  alias Sixnet.Subjects

  # The ledgers a move writes.
  @ledgers [NodeGrantEvent, NodeServiceEvent, ReachGrantEvent]

  # An installation with its gateway, and a tenant with two networks, a device
  # in each.
  setup %{tmp_dir: dir} = context do
    path = Path.join(dir, "gateway.env")

    if context[:gateway] in [:another_machine, :none] do
      if context[:gateway] == :none,
        do: %{path: path},
        else: %{path: path, old: platform!().node.id}
    else
      platform_head!()
      first = Path.join(dir, "first.env")
      capture_io(fn -> Release.bootstrap_gateway(first) end)
      old = join!(first)
      capture_io(fn -> Release.bootstrap_gateway(first) end)

      credential = credential!()
      [one, two] = for _network <- 1..2, do: network!(credential)
      devices = for network <- [one, two], into: %{}, do: {network, device!(credential, network)}
      run_jobs()

      %{path: path, old: old.id, credential: credential, one: one, two: two, devices: devices}
    end
  end

  defp run_jobs, do: Oban.drain_queue(queue: :overlay, with_recursion: true, with_safety: false)

  defp key(path), do: capture_io(fn -> Release.gateway_move_key(path) end)
  defp begin(opts \\ []), do: capture_io(fn -> Release.gateway_move_begin(opts) end)

  defp out_of(target, opts \\ []),
    do: capture_io(fn -> Release.gateway_move_out_of(target, opts) end)

  defp discard(node), do: capture_io(fn -> Release.gateway_move_discard(node) end)

  defp finish(node, opts \\ []),
    do: capture_io(fn -> Release.gateway_move_end(node, opts) end)

  # The file as `docker run --env-file` reads it.
  defp env(path) do
    for line <- path |> File.read!() |> String.split("\n", trim: true),
        not String.starts_with?(line, "#"),
        into: %{} do
      [name, value] = String.split(line, "=", parts: 2)
      {name, value}
    end
  end

  # The new gateway starts with the file and the head reports it.
  defp join!(path), do: register!(%{"preauth_key" => env(path)["OVERLAY_PREAUTH_KEY"]})

  # A new node joins the move: the key, and the gateway that starts with it.
  defp joined!(path) do
    key(path)
    new = join!(path)
    run_jobs()
    new.id
  end

  # The head reports a node that joined with this key, and is answered.
  defp head_register("hskey-auth-" <> ordinal) do
    secret = Application.get_env(:sixnet, Sixnet.Overlay)[:head_shared_secret]

    registration = %{
      preauth_key_id: "pak-" <> ordinal,
      node_key: "nodekey:again-#{ordinal}",
      machine_key: "mkey:again-#{ordinal}",
      head_node_id: "hn-again-#{ordinal}"
    }

    build_conn()
    |> put_req_header("authorization", "Bearer " <> secret)
    |> put_req_header("content-type", "application/json")
    |> post("/overlay/head/register", Jason.encode!(registration))
  end

  defp enrol(credential, network) do
    machine = machine!(credential, network)
    conn = call(credential, :post, "/networks/#{network}/subjects/#{machine}/enrollments")
    {conn.status, Jason.decode!(conn.resp_body)}
  end

  defp device!(credential, network) do
    {201, %{"enrollment" => material}} = enrol(credential, network)
    register!(material).id
  end

  # The minute's job, and the renders it queues.
  defp minute! do
    assert :ok = perform_job(GatewayPlacementWorker, %{})
    run_jobs()
  end

  defp gateway_of(network) do
    case Grants.gateway_service(network) do
      %NodeService{node_id: node} -> node
      nil -> nil
    end
  end

  defp placed?(node, network) do
    Repo.exists?(
      from(grant in NodeGrant,
        where: grant.node_id == ^node and grant.organization_id == ^network,
        where: grant.status == :active
      )
    )
  end

  # A node's World, rendered now.
  defp world(node) do
    assert :ok = perform_job(RenderWorker, %{"node_id" => node})
    Store.latest_world(node)
  end

  defp ledgers,
    do: for(event <- @ledgers, do: Repo.aggregate(event, :count))

  defp live_keys do
    Repo.all(from(e in Enrollment, where: e.state in [:minting, :issued], select: e.id))
  end

  defp remove!(network, node) do
    listener =
      Repo.one!(
        from(service in NodeService,
          where: service.organization_id == ^network and service.node_id == ^node,
          where: service.kind == :gateway and service.status != :removed
        )
      )

    {:ok, _removed} = Services.remove(Actor.system(:test, network_id: network), listener, "test")
    :ok
  end

  # The node's gateway listener in the network again, after its removal.
  defp stands!(node, network) do
    actor = Actor.system(:test, network_id: network)
    node = Repo.get!(Node, node)
    attrs = %{organization_id: network, kind: :gateway, port: 443}
    {:ok, _declared} = Services.declare_or_reenter(actor, node, attrs)
    {:ok, _placed} = Platform.place_gateway(actor, node, Repo.get!(Network, network))
  end

  # The facts the ledgers a move writes hold for one network.
  defp facts(network) do
    for ledger <- @ledgers do
      Repo.aggregate(from(event in ledger, where: event.organization_id == ^network), :count)
    end
  end

  # The node of the network's approved gateway listener, whatever else is so.
  defp approved_in(network) do
    Repo.one(
      from(service in NodeService,
        where: service.organization_id == ^network,
        where: service.kind == :gateway and service.status == :approved,
        select: service.node_id
      )
    )
  end

  # Who holds the platform's own path to a service, by the rows.
  defp holders(service) do
    Repo.all(
      from(path in ReachGrant,
        where: path.service_id == ^service,
        where: path.basis == :platform_default and path.status == :active,
        select: path.grantee_node_id
      )
    )
  end

  # What a tenant has in its network: its nodes' places, its services and the
  # paths it opened. The gateway's place, listener and paths are the platform's.
  defp held(network) do
    gateways =
      from(service in NodeService, where: service.kind == :gateway, select: service.node_id)

    [
      from(place in NodeGrant, where: place.node_id not in subquery(gateways)),
      from(service in NodeService, where: service.kind != :gateway),
      from(path in ReachGrant, where: path.basis != :platform_default)
    ]
    |> Enum.map(fn rows ->
      Repo.all(
        from(row in rows,
          where: row.organization_id == ^network,
          order_by: row.id,
          select: {row.id, row.status}
        )
      )
    end)
  end

  defp revoke!(node) do
    actor = Actor.system(:test, network_id: Network.platform_id())
    platform = Repo.get!(Network, Network.platform_id())
    {:ok, revoked} = Overlay.revoke_node(actor, Repo.get!(Node, node), platform, "test")
    revoked
  end

  defp platform_machine! do
    id = UUIDv7.generate()
    attrs = %{id: id, kind: "machine", label: "other", organization_id: Network.platform_id()}
    {:ok, machine} = Subjects.put(attrs)
    machine.id
  end

  # What a command printed, and what it raised when it had.
  defp failed(command) do
    printed = capture_io(fn -> send(self(), {:raised, assert_raise(RuntimeError, command)}) end)
    assert_received {:raised, error}
    {printed, Exception.message(error)}
  end

  # Runs `run` with `step` after each query it makes: a step between any two
  # of the run's own, in its process and so in its transaction where it has
  # one. Not after the beginning or the end of a transaction, where the
  # connection is the transaction's still and the process is no longer in
  # one, so a step that asked anything would wait for its own connection.
  # The step's own queries are not stepped. One that raises is dropped by
  # `:telemetry`, which is what the last line is for.
  defp stepped(run, step) do
    test = self()
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:sixnet, :repo, :query],
        fn _event, _measurements, metadata, _config ->
          if self() == test and Process.get(:stepping) != true and
               metadata.query not in ["begin", "commit", "rollback"] do
            Process.put(:stepping, true)
            step.(metadata)
            Process.put(:stepping, false)
          end
        end,
        nil
      )

    result = run.()
    assert :telemetry.detach(handler) == :ok
    result
  end

  defp seen do
    Stream.repeatedly(fn -> receive(do: ({:seen, seen} -> seen), after: (0 -> :none)) end)
    |> Enum.take_while(&(&1 != :none))
  end

  # A third network with a device, and the new node named the gateway. The
  # three networks in the order a run takes them.
  defp begun!(%{path: path, credential: credential, one: one, two: two}) do
    three = network!(credential)
    _device = device!(credential, three)
    new = joined!(path)
    begin()
    run_jobs()
    {new, Enum.sort([one, two, three])}
  end

  describe "a move, by its three commands" do
    test "takes the gateway to the node that joined, one network at a time, and each " <>
           "command run again or out of order removes nothing",
         %{path: path, old: old, credential: credential, one: one, two: two, devices: devices} do
      platform = Network.platform_id()
      slug = fn network -> Repo.get!(Network, network).slug end
      {:ok, %{address: was}} = Grants.gateway_endpoint(one)

      # Out of order, before any node has joined: nothing is removed.
      before = ledgers()
      assert begin() =~ "the gateway is node #{old} (gateway), and no node has joined after it."
      assert out_of(:all) =~ "0 listeners removed, 0 would be. There is no other node's listener"
      assert ledgers() == before

      # The key, and the node that joins with it. Joining gives it its place
      # in the platform's own network and nothing else: no listener, no place
      # in a tenant's network, and the gateway is the old node still.
      assert key(path) =~ "wrote #{path}"
      new = join!(path).id
      run_jobs()

      assert [^platform] =
               Repo.all(
                 from(grant in NodeGrant,
                   where: grant.node_id == ^new,
                   select: grant.organization_id
                 )
               )

      refute Repo.exists?(from(service in NodeService, where: service.node_id == ^new))
      assert Overlay.platform_gateway_node().id == old

      assert Policies.platform_machines([one, two]) == %{
               one => MapSet.new([old]),
               two => MapSet.new([old])
             }

      # Before it is named, there is still no other node's listener to remove.
      assert out_of(:all) =~ "0 listeners removed"

      # What naming it would do, and then naming it.
      before = ledgers()
      would = begin(dry_run: true)

      assert would =~
               "would remove the gateway listener of node #{old} (gateway) in the platform's"

      assert would =~ "would place node #{new} (gateway, head node "
      assert would =~ "Nothing was changed."
      assert ledgers() == before
      assert Overlay.platform_gateway_node().id == old

      did = begin()
      assert did =~ "removed the gateway listener of node #{old} (gateway) in the platform's"
      assert did =~ "placed node #{new} (gateway, head node "
      refute did =~ "Nothing was changed."
      assert %Node{id: ^new} = Overlay.platform_gateway_node()
      assert gateway_of(platform) == new

      # Every network keeps the old node's listener, and goes on as it was.
      run_jobs()
      assert gateway_of(one) == old and gateway_of(two) == old
      assert {201, %{"enrollment" => %{"gateway_addr" => ^was}}} = enrol(credential, one)

      # Run again, it does not go back to the old node, and removes nothing.
      before = ledgers()
      assert begin() =~ "the gateway is node #{new} (gateway), and no node has joined after it."
      assert ledgers() == before

      # What the removals would be, and then one network's.
      would = out_of(:all, dry_run: true)

      assert would =~
               "network #{one} (#{slug.(one)}): would remove the gateway listener of node #{old}"

      assert would =~
               "network #{two} (#{slug.(two)}): would remove the gateway listener of node #{old}"

      assert would =~ "the gateway is node #{new} (gateway): 0 listeners removed, 2 would be"
      assert ledgers() == before

      device = Map.fetch!(devices, one)
      held = world(device)
      old_held = world(old)

      did = out_of(one)

      assert did =~
               "network #{one} (#{slug.(one)}): removed the gateway listener of node #{old}, " <>
                 "and placed the gateway here"

      refute did =~ two
      assert did =~ "1 listeners removed, 0 would be"

      # The network has the new node for its gateway at once, and an enrolment
      # there is given it. The old node keeps its place. The other network
      # is as it was.
      assert gateway_of(one) == new and gateway_of(two) == old
      {:ok, %{address: now}} = Grants.gateway_endpoint(one)
      assert now != was
      assert {201, %{"enrollment" => %{"gateway_addr" => ^now}}} = enrol(credential, one)
      assert {201, _enrolled} = enrol(credential, two)
      assert placed?(old, one)
      assert Policies.platform_machines_of(one) == MapSet.new([old, new])

      # The device's World names the new gateway.
      run_jobs()
      assert world(device).revision > held.revision
      assert Jason.encode!(world(device).rendered) =~ now

      # The job's minute finds nothing to place.
      before = ledgers()
      minute!()
      assert ledgers() == before

      # The rest.
      did = out_of(:all)
      assert did =~ "network #{two} (#{slug.(two)}): removed the gateway listener of node #{old}"
      refute did =~ one
      assert did =~ "1 listeners removed"
      assert gateway_of(two) == new
      {:ok, %{address: in_two}} = Grants.gateway_endpoint(two)
      assert {201, %{"enrollment" => %{"gateway_addr" => ^in_two}}} = enrol(credential, two)
      run_jobs()
      assert world(old).revision > old_held.revision

      # And then nothing more to remove.
      before = ledgers()
      assert out_of(:all) =~ "0 listeners removed, 0 would be. There is no other node's listener"
      assert out_of(one) =~ "0 listeners removed"
      assert ledgers() == before
    end
  end

  describe "a second move" do
    # The way back from a move is another: a node that joins with a new key,
    # on whatever host. The node a move came from is not gone back to.
    test "goes on to a third node, and takes the listeners of both earlier nodes",
         %{path: path, old: old, one: one, two: two} do
      slug = fn network -> Repo.get!(Network, network).slug end

      second = joined!(path)
      begin()
      out_of(one)
      assert gateway_of(one) == second and gateway_of(two) == old

      File.rm!(path)
      third = joined!(path)
      did = begin()
      assert did =~ "removed the gateway listener of node #{second} (gateway) in the platform's"
      assert did =~ "placed node #{third}"
      assert Overlay.platform_gateway_node().id == third

      did = out_of(:all)

      assert did =~
               "network #{one} (#{slug.(one)}): removed the gateway listener of node #{second}"

      assert did =~ "network #{two} (#{slug.(two)}): removed the gateway listener of node #{old}"
      assert did =~ "2 listeners removed"
      assert gateway_of(one) == third and gateway_of(two) == third

      before = ledgers()
      assert begin() =~ "the gateway is node #{third} (gateway), and no node has joined after it."
      assert out_of(:all) =~ "0 listeners removed, 0 would be. There is no other node's listener"
      assert ledgers() == before
    end
  end

  describe "the key" do
    test "goes to a file only its owner can read, is neither printed nor logged, and is " <>
           "good once",
         %{path: path, old: old} do
      test = self()

      # The head of `platform_head!/0`, which also says what it was asked.
      Req.Test.stub(Sixnet.Overlay.Head.Client, fn
        %{request_path: "/api/v1/preauthkey", method: "POST"} = conn ->
          ordinal = System.unique_integer([:positive, :monotonic])
          key = %{"id" => "pak-#{ordinal}", "key" => "hskey-auth-#{ordinal}"}
          Req.Test.json(conn, %{"preAuthKey" => key})

        conn ->
          send(test, {:head, conn.method, conn.request_path, conn.query_string})
          Plug.Conn.send_resp(conn, 200, "{}")
      end)

      logged = capture_log(fn -> send(self(), {:printed, key(path)}) end)
      assert_received {:printed, output}
      material = env(path)

      assert mode(path) == 0o600
      enrollment = Repo.get!(Enrollment, material["OVERLAY_ENROLLMENT_ID"])
      expires = DateTime.to_iso8601(enrollment.preauth_expires_at)
      assert output =~ "Its key joins one node as the gateway's machine, once, before #{expires}."
      assert DateTime.diff(enrollment.preauth_expires_at, DateTime.utc_now()) in 590..600

      for secret <- [material["OVERLAY_PREAUTH_KEY"], material["OVERLAY_NONCE"]] do
        assert byte_size(secret) > 8
        refute output <> logged =~ secret
      end

      # The file is there: nothing is written over it, and no key is minted.
      [first] = live_keys()

      refused =
        capture_log(fn ->
          assert_raise RuntimeError, ~r/#{Regex.escape(path)} exists/, fn -> key(path) end
        end)

      refute refused =~ material["OVERLAY_PREAUTH_KEY"]
      assert File.read!(path) |> String.contains?(material["OVERLAY_PREAUTH_KEY"])
      assert live_keys() == [first]

      # A file that was lost: the key in it is ended by the one that replaces
      # it, at the head too, so one key is good at a time. Nothing joins with
      # the first after that.
      File.rm!(path)
      refute_received {:head, "DELETE", "/api/v1/preauthkey", _key}
      assert key(path) =~ "wrote #{path}"
      assert [second] = live_keys()
      assert second != first
      assert Repo.get!(Enrollment, first).state == :expired
      "hskey-auth-" <> ordinal = material["OVERLAY_PREAUTH_KEY"]
      withdrawn = "id=pak-" <> ordinal
      assert_received {:head, "DELETE", "/api/v1/preauthkey", ^withdrawn}

      nodes = Repo.aggregate(Node, :count)
      assert head_register(material["OVERLAY_PREAUTH_KEY"]).status != 200
      assert Repo.aggregate(Node, :count) == nodes

      # A node has joined with it: no second key, which would leave two nodes
      # to choose from.
      new = join!(path).id
      File.rm!(path)

      assert_raise RuntimeError,
                   ~r/Node #{new} \(gateway, head node hn-\d+\) has joined to take/,
                   fn ->
                     key(path)
                   end

      refute File.exists?(path)
      assert live_keys() == []
      assert Overlay.platform_gateway_node().id == old
    end

    # Each ends the keys it finds before it mints, and its own where it finds
    # another beside it afterwards. Two runs at once may so leave no key.
    test "is never one of two, whatever two runs at once do", %{tmp_dir: dir} do
      for round <- 1..8 do
        paths = for run <- 1..2, do: Path.join(dir, "round-#{round}-#{run}.env")

        results =
          paths
          |> Enum.map(&Task.async(fn -> GatewayBootstrap.another(&1) end))
          |> Task.await_many(30_000)

        live = live_keys()
        assert length(live) <= 1

        minted = for {:ok, {:minted, %{enrollment_id: id}}} <- results, do: id
        refused = for {:error, reason} <- results, do: reason
        assert Enum.all?(refused, &(&1 == :minted_beside))
        assert live -- minted == []
      end
    end

    @tag gateway: :none
    test "is not minted where there has been no gateway", %{path: path} do
      assert_raise RuntimeError, ~r/There is no gateway to move/, fn -> key(path) end
      refute File.exists?(path)
      assert live_keys() == []
    end

    # The old node's listener is not put back, so another node is the only way
    # to a gateway.
    test "is minted where the gateway's listener was removed, and the old node is not " <>
           "taken for one that joined",
         %{path: path, old: old} do
      :ok = remove!(Network.platform_id(), old)

      new = joined!(path)
      assert begin() =~ "placed node #{new}"
      assert Overlay.platform_gateway_node().id == new
    end

    # The gateway last is the one whose listener went last from the platform's
    # own network, and not the first a move came from, nor one whose listener
    # was removed in some other network since.
    test "is minted for a node after the last gateway where that one is still a node",
         %{path: path, old: old, one: one} do
      second = joined!(path)
      begin()
      :ok = remove!(Network.platform_id(), second)
      :ok = remove!(one, old)

      File.rm!(path)
      third = joined!(path)
      assert begin() =~ "placed node #{third}"
      assert Overlay.platform_gateway_node().id == third
    end
  end

  describe "a node that joined and is not the one that was meant" do
    # The head tells the control plane nothing of a node deleted there, so the
    # node is a member here still and the key is refused, with the command that
    # ends it.
    test "is ended by the command the refusal of a second key names, and a key is then " <>
           "minted",
         %{path: path, old: old, one: one, two: two} do
      wrong = joined!(path)
      File.rm!(path)
      before = for network <- [one, two], do: {facts(network), held(network)}

      {"", refused} = failed(fn -> Release.gateway_move_key(path) end)
      assert refused =~ "Node #{wrong} (gateway, head node hn-"
      assert refused =~ "To delete it at the head changes nothing here."
      [command] = Regex.run(~r/gateway_move_discard\("[0-9a-f-]+"\)/, refused)

      did = capture_io(fn -> Code.eval_string("Sixnet.Release." <> command) end)
      assert did =~ "revoked node #{wrong} (gateway, head node hn-"
      assert Repo.get!(Node, wrong).status == :revoked
      assert_enqueued(worker: HeadRemovalWorker, args: %{node_id: wrong})
      run_jobs()

      # No move goes to it: there is nothing to name until another has joined.
      assert begin() =~ "the gateway is node #{old} (gateway), and no node has joined after it."

      new = joined!(path)
      would = begin(dry_run: true)
      assert would =~ "would place node #{new}"
      refute would =~ wrong
      assert for(network <- [one, two], do: {facts(network), held(network)}) == before

      begin()
      out_of(:all)
      assert approved_in(one) == new and approved_in(two) == new
    end

    test "is ended once, and said to be when it is asked again", %{path: path} do
      wrong = joined!(path)
      discard(wrong)
      before = ledgers() ++ [Repo.aggregate(NodeEvent, :count)]

      assert discard(wrong) =~ "node #{wrong} (gateway) is revoked already. Nothing was changed."
      assert ledgers() ++ [Repo.aggregate(NodeEvent, :count)] == before
    end

    test "is the only node that can be: a gateway anywhere, a node a move came from, a " <>
           "tenant's device and another machine of the platform's are refused, and why is said",
         %{path: path, old: old, credential: credential, one: one, two: two} = context do
      device = Map.fetch!(context.devices, one)
      other = node!(Network.platform_id(), %{machine_id: platform_machine!()})
      statuses = fn -> Repo.all(from(n in Node, order_by: n.id, select: {n.id, n.status})) end

      refused = fn node, why ->
        before = {ledgers(), Repo.aggregate(NodeEvent, :count), statuses.()}
        {"", said} = failed(fn -> Release.gateway_move_discard(node) end)
        assert said =~ "Node #{node} was not discarded, and nothing was changed: "
        assert said =~ why
        assert {ledgers(), Repo.aggregate(NodeEvent, :count), statuses.()} == before
      end

      refused.(old, "it is the installation's gateway")
      refused.(device, "it did not join as the gateway's machine")
      refused.(other, "it did not join as the gateway's machine")
      refused.(UUIDv7.generate(), "there is no such node")
      refused.("hn-1", "there is no such node")

      new = joined!(path)
      begin()
      refused.(new, "it is the installation's gateway")
      refused.(old, "it is the gateway of 2 network(s), #{Enum.min([one, two])} (")
      out_of(one)
      refused.(old, "it is the gateway of 1 network(s), #{two} (")
      out_of(two)
      refused.(old, "it was the gateway before, and a move came from it. gateway_move_end/2")

      # A device the gateway was never on is a tenant's still.
      assert {201, _material} = enrol(credential, one)
    end

    # `begin/1` takes the same lock first, so of the two run at once one finds
    # what the other did.
    test "is asked about under the placement's lock, and then the ledgers' in their one order",
         %{path: path} do
      wrong = joined!(path)

      stepped(fn -> discard(wrong) end, fn %{query: query, params: params} ->
        cond do
          query =~ "advisory_xact_lock" -> send(self(), {:seen, params})
          query =~ ~s(FROM "node_services") -> send(self(), {:seen, :listeners})
          true -> :ok
        end
      end)

      platform = Network.platform_id()
      {locks, [:listeners | _rest]} = Enum.split_while(seen(), &(&1 != :listeners))
      assert [[_class, ^platform], [first] | _ledgers] = locks
      assert first =~ "node_grant_events:org:"
    end
  end

  describe "a new node that is revoked" do
    # Its listeners go with it, so the installation has no gateway and neither
    # has a network that was moved. One not yet moved keeps the old node.
    for {moved, left} <- [{"part way through the move", 1}, {"after the whole of it", 0}] do
      test "#{moved} is followed by another, from the key on: every network has one gateway, " <>
             "and nothing a tenant holds is ended",
           %{path: path, old: old, credential: credential} = context do
        %{one: one, two: two, devices: devices} = context

        services =
          for network <- [one, two], into: %{} do
            device = Map.fetch!(devices, network)
            other = device!(credential, network)
            run_jobs()
            service = service!(credential, network, device, 8443)
            reach = %{node_id: other, service_id: service, expires_at: in_an_hour()}
            call!(credential, :post, "/networks/#{network}/reach", 201, reach)
            {network, service}
          end

        second = joined!(path)
        begin()
        moved = if unquote(left) == 1, do: [one], else: [one, two]
        Enum.each(moved, &out_of/1)
        run_jobs()
        before = for network <- [one, two], do: held(network)

        revoke!(second)
        run_jobs()
        minute!()
        assert Overlay.platform_gateway_node() == nil

        for network <- [one, two],
            do: assert(approved_in(network) == if(network in moved, do: nil, else: old))

        # A network that kept the old node takes a device, and one with no
        # gateway does not.
        for network <- [one, two] do
          {status, _answer} = enrol(credential, network)
          assert status == if(network in moved, do: 409, else: 201)
        end

        # The old node is not gone back to, by any command.
        assert_raise RuntimeError, ~r/no node that joined after it is there/, fn -> begin() end
        assert Overlay.platform_gateway_node() == nil

        File.rm!(path)
        third = joined!(path)
        assert begin(dry_run: true) =~ "would place node #{third}"
        assert begin() =~ "placed node #{third}"
        assert Overlay.platform_gateway_node().id == third

        assert out_of(:all) =~ "#{unquote(left)} listeners removed"
        minute!()

        for network <- [one, two] do
          assert approved_in(network) == third
          assert holders(services[network]) == [third]
        end

        assert for(network <- [one, two], do: held(network)) == before
        assert Grants.default_paths_beside_the_gateway() == []
        assert GatewayMove.begin() == {:ok, {:nothing, Overlay.platform_gateway_node()}}
      end
    end
  end

  describe "naming the new node" do
    # As one network's move is read, below.
    test "leaves the installation with a gateway in every state that is not inside its " <>
           "transaction",
         %{path: path, old: old} do
      new = joined!(path)
      look = fn -> {Repo.in_transaction?(), gateway_of(Network.platform_id())} end

      stepped(fn -> begin() end, fn _query -> send(self(), {:seen, look.()}) end)
      seen = seen() ++ [look.()]

      assert {true, nil} in seen
      assert Enum.dedup(for {false, gateway} <- seen, do: gateway) == [old, new]
    end

    test "leaves the old node the gateway when it ends between the two steps",
         %{path: path, old: old} do
      _new = joined!(path)
      before = ledgers()

      stop = fn _query ->
        if Process.get(:stopped) != true and Repo.in_transaction?() and
             gateway_of(Network.platform_id()) == nil do
          Process.put(:stopped, true)
          {:error, %Postgrex.Error{}} = Repo.query("SELECT 1/0")
        end
      end

      stepped(fn -> assert_raise Postgrex.Error, fn -> begin() end end, stop)
      assert Process.get(:stopped)
      assert Overlay.platform_gateway_node().id == old
      assert ledgers() == before
    end

    test "finishes a run that removed the old listener and did not place the new node",
         %{path: path, old: old} do
      new = joined!(path)
      :ok = remove!(Network.platform_id(), old)
      assert Overlay.platform_gateway_node() == nil

      would = begin(dry_run: true)
      assert would =~ "the old node's listener was removed from the platform's own network before"
      assert would =~ "would place node #{new}"
      assert Overlay.platform_gateway_node() == nil

      assert begin() =~ "placed node #{new}"
      assert Overlay.platform_gateway_node().id == new
    end

    # The gateway `bootstrap_gateway/1` stood up is a node of the machine it
    # made. One an import brought is another machine's, and the node that
    # joins with the key is then the first of the gateway's machine.
    @tag gateway: :another_machine
    test "takes the gateway from a node that is another machine's", %{path: path, old: old} do
      assert Overlay.platform_gateway_node().id == old
      new = joined!(path)

      assert begin(dry_run: true) =~ "would place node #{new}"
      assert Overlay.platform_gateway_node().id == old
      did = begin()
      assert did =~ "removed the gateway listener of node #{old}"
      assert did =~ "placed node #{new}"
      assert Overlay.platform_gateway_node().id == new

      before = ledgers()
      assert begin() =~ "the gateway is node #{new} (gateway), and no node has joined after it."
      assert ledgers() == before
    end

    test "refuses where the old listener is removed and no node has joined after it",
         %{old: old} do
      :ok = remove!(Network.platform_id(), old)

      before = ledgers()

      assert_raise RuntimeError, ~r/no node that joined after it is there to place/, fn ->
        begin()
      end

      assert ledgers() == before
    end
  end

  describe "the removals" do
    test "refuse an installation with no gateway, and a network there is none of",
         %{path: path, old: old, one: one} do
      _new = joined!(path)
      assert_raise RuntimeError, ~r/There is no network/, fn -> out_of(UUIDv7.generate()) end
      assert_raise RuntimeError, ~r/There is no network/, fn -> out_of("all") end

      :ok = remove!(Network.platform_id(), old)
      before = ledgers()

      assert_raise RuntimeError,
                   ~r/The installation has no gateway, so nothing was removed/,
                   fn -> out_of(:all) end

      assert_raise RuntimeError, ~r/The installation has no gateway/, fn -> out_of(one) end
      assert ledgers() == before
      assert gateway_of(one) == old
    end

    # Every network is asked for by the word, and a network by its id.
    test "have no network they are for when none is named" do
      for {module, function} <- [{Release, :gateway_move_out_of}, {GatewayMove, :out_of}] do
        assert Code.ensure_loaded?(module)
        assert function_exported?(module, function, 1)
        refute function_exported?(module, function, 0)
      end
    end

    # The way back in one network is an operator's: the new node's listener
    # removed there, and the old node's put back. The job does not place a
    # node whose own listener was removed, so the old node's is kept: removing
    # it would leave the network with no gateway and none to come.
    test "keep the old node's listener where the gateway's own was removed before",
         %{path: path, old: old, one: one, two: two} do
      new = joined!(path)
      begin()
      out_of(one)
      assert gateway_of(one) == new

      :ok = remove!(one, new)
      stands!(old, one)
      run_jobs()
      assert gateway_of(one) == old

      before = ledgers()
      did = out_of(:all, dry_run: true)

      assert did =~
               "network #{one} (#{Repo.get!(Network, one).slug}): kept the gateway listener of node #{old}"

      assert did =~ "network #{two} (#{Repo.get!(Network, two).slug}): would remove"
      assert did =~ "0 listeners removed, 1 would be, 1 kept"
      assert out_of(one) =~ "0 listeners removed, 0 would be, 1 kept"
      assert ledgers() == before
      assert gateway_of(one) == old
    end
  end

  describe "one network's move" do
    # A placement that stopped half way leaves a listener that is declared and
    # not approved. It is the old node's all the same, and while it stands the
    # new node is not placed.
    test "takes an old listener that was declared and never approved",
         %{path: path, old: old, credential: credential} do
      three = network!(credential)
      actor = Actor.system(:test, network_id: three)
      old_node = Repo.get!(Node, old)
      {:ok, _place} = Grants.grant(actor, old_node, Repo.get!(Network, three))
      attrs = %{organization_id: three, kind: :gateway, port: 443}
      {:ok, %{status: :declared}} = Services.declare_or_reenter(actor, old_node, attrs)

      new = joined!(path)
      begin()
      assert out_of(three) =~ "removed the gateway listener of node #{old}"
      assert approved_in(three) == new
    end

    # The paths a move ends are the ones the platform gave its gateway. One
    # that somebody decided on is another's to end: the old node keeps its
    # place, and that path with it.
    test "leaves a path the old node was given by a decision, and not as the gateway",
         %{path: path, old: old, credential: credential, one: one} = context do
      device = Map.fetch!(context.devices, one)

      # Declared alone, so the platform gives its gateway no path to it.
      %{"id" => service} =
        call!(credential, :put, "/networks/#{one}/nodes/#{device}/services/8443", 200, %{
          kind: "api"
        })

      {:ok, %{id: given}} =
        ReachGrants.grant(Actor.system(:test, network_id: one), %{
          grantee_node_id: old,
          service_id: service,
          basis: :explicit,
          expires_at: DateTime.add(DateTime.utc_now(), 3600)
        })

      new = joined!(path)
      begin()
      out_of(one)

      assert approved_in(one) == new
      assert %{status: :active, basis: :explicit} = Repo.get!(ReachGrant, given)
    end

    # What another session would find is what is there outside a transaction.
    # The read is after every query of the move, so one of them is between
    # the removal and the placement.
    test "leaves the network with a gateway in every state that is not inside its transaction",
         %{path: path, old: old, one: one, two: two} do
      new = joined!(path)
      begin()
      run_jobs()
      look = fn -> {Repo.in_transaction?(), gateway_of(one)} end

      stepped(fn -> out_of(one) end, fn _query -> send(self(), {:seen, look.()}) end)
      seen = seen() ++ [look.()]

      assert {true, nil} in seen
      assert Enum.dedup(for {false, gateway} <- seen, do: gateway) == [old, new]
      assert gateway_of(two) == old
    end

    # The order `Sixnet.Overlay` gives, read as `SixnetWeb.Api.LockOrderTest`
    # reads it. The removal by itself would take the services' ledger first
    # and the placement after it the grants', which comes before.
    test "takes the placement's lock, and then the ledgers' in their one order",
         %{path: path, one: one} do
      _new = joined!(path)
      begin()
      run_jobs()

      stepped(fn -> out_of(one) end, fn %{query: query, params: params} ->
        if query =~ "advisory_xact_lock", do: send(self(), {:seen, params})
      end)

      order = ~w(node_grant_events:org: node_service_events:org: reach_grant_events:org:
                 org_egress_events:org: node_events:)

      assert [[_class, ^one] | ledgers] = seen()

      ranks =
        for [key] <- ledgers,
            is_binary(key),
            rank = Enum.find_index(order, &String.starts_with?(key, &1)),
            uniq: true,
            do: rank

      assert [0, 1, 2 | _later] = ranks
      assert ranks == Enum.sort(ranks)
    end

    test "renders a device there once, with the old gateway's rule out and the new one's " <>
           "in, and leaves no node waiting for a gateway",
         %{path: path, credential: credential, one: one, devices: devices} do
      device = Map.fetch!(devices, one)
      peer = device!(credential, one)
      service!(credential, one, device, 8443)
      _new = joined!(path)
      begin()
      run_jobs()
      {:ok, %{address: was}} = Grants.gateway_endpoint(one)
      held = for node <- [device, peer], into: %{}, do: {node, Store.latest_world(node)}
      for {_node, world} <- held, do: assert(Jason.encode!(world.rendered) =~ was)

      out_of(one)
      queued = for job <- all_enqueued(worker: RenderWorker), do: job.args["node_id"]
      for {node, _world} <- held, do: assert(Enum.count(queued, &(&1 == node)) == 1)
      run_jobs()

      {:ok, %{address: now}} = Grants.gateway_endpoint(one)

      for {node, before} <- held do
        world = Store.latest_world(node)
        assert world.revision == before.revision + 1
        assert Jason.encode!(world.rendered) =~ now
        refute Jason.encode!(world.rendered) =~ was
      end

      refute Repo.exists?(from(mark in RenderMark, where: mark.outcome == :awaiting_gateway))
    end

    # The database refusing what is asked between the two steps stands for
    # whatever ends a run there.
    test "is whole or not at all in each network when a run ends between the two steps",
         %{old: old} = context do
      {new, [first, second, third] = networks} = begun!(context)
      before = Map.new(networks, &{&1, facts(&1)})

      stop = fn _query ->
        if Process.get(:stopped) != true and Repo.in_transaction?() and gateway_of(second) == nil do
          Process.put(:stopped, true)
          {:error, %Postgrex.Error{}} = Repo.query("SELECT 1/0")
        end
      end

      stepped(fn -> assert_raise Postgrex.Error, fn -> out_of(:all) end end, stop)
      assert Process.get(:stopped)

      assert Enum.map(networks, &gateway_of/1) == [new, old, old]
      assert facts(first) != before[first]
      assert facts(second) == before[second]
      assert facts(third) == before[third]

      # Run again, it moves the two that are left.
      assert out_of(:all) =~ "2 listeners removed, 0 would be"
      assert Enum.map(networks, &gateway_of/1) == [new, new, new]
    end

    # A place is not given twice, so a network where the new node's place has
    # ended refuses its placement.
    test "is taken back where the gateway is refused, which is said, and the other " <>
           "networks are moved",
         %{old: old} = context do
      {new, [first, second, third] = networks} = begun!(context)
      slug = fn network -> Repo.get!(Network, network).slug end
      actor = Actor.system(:test, network_id: Network.platform_id())
      {:ok, place} = Grants.grant(actor, Repo.get!(Node, new), Repo.get!(Network, second))
      {:ok, _ended} = Grants.deactivate(actor, place, "test")
      run_jobs()
      before = facts(second)

      would = out_of(:all, dry_run: true)
      assert would =~ "0 listeners removed, 3 would be"

      {printed, raised} = failed(fn -> Release.gateway_move_out_of(:all) end)

      for moved <- [first, third] do
        assert printed =~
                 "network #{moved} (#{slug.(moved)}): removed the gateway listener of node #{old}, " <>
                   "and placed the gateway here"
      end

      assert printed =~
               "network #{second} (#{slug.(second)}): FAILED: the gateway listener of node " <>
                 "#{old} stands as it did, and the gateway was not placed here: "

      assert printed =~ "2 listeners removed, 0 would be, 1 FAILED"
      assert raised =~ "1 networks were not moved, and are as they were."
      assert Enum.map(networks, &gateway_of/1) == [new, old, new]
      assert facts(second) == before

      # Run again, it is refused again and nothing else is left to move. What
      # the function returns names the network, for a caller that is not a
      # person reading.
      assert {:ok, %{steps: [%{network: %{id: ^second}, node_id: ^old, result: {:error, _}}]}} =
               GatewayMove.out_of(:all)

      {printed, _raised} = failed(fn -> Release.gateway_move_out_of(:all) end)
      assert printed =~ "0 listeners removed, 0 would be, 1 FAILED"
      assert facts(second) == before
    end

    # The revocation is between the read that finds the gateway and the first
    # network's move.
    test "is refused in every network when the new node is revoked while the command runs",
         %{path: path, old: old, one: one, two: two} do
      new = joined!(path)
      begin()
      run_jobs()
      before = for network <- [one, two], do: facts(network)
      actor = Actor.system(:test, network_id: Network.platform_id())
      platform = Repo.get!(Network, Network.platform_id())

      revoke = fn _query ->
        if Process.get(:revoked) != true do
          Process.put(:revoked, true)
          {:ok, _revoked} = Overlay.revoke_node(actor, Repo.get!(Node, new), platform, "test")
        end
      end

      assert {:ok, %{steps: steps}} = stepped(fn -> GatewayMove.out_of(:all) end, revoke)
      assert Repo.get!(Node, new).status == :revoked

      assert [{:error, :node_not_active}, {:error, :node_not_active}] =
               Enum.map(steps, & &1.result)

      assert gateway_of(one) == old and gateway_of(two) == old
      assert for(network <- [one, two], do: facts(network)) == before
    end

    # Closing a network ends nothing in it, and it is opened again as it was:
    # with the gateway it would then have had.
    test "is made in a closed network as in any other",
         %{path: path, old: old, credential: credential, one: one, two: two} do
      new = joined!(path)
      begin()
      call!(credential, :put, "/networks/#{two}/closure", 200)
      run_jobs()
      assert approved_in(two) == old

      assert out_of(:all) =~ "2 listeners removed, 0 would be"
      assert approved_in(one) == new and approved_in(two) == new
    end

    test "gives the new node the old one's ways to services, and the old node keeps none " <>
           "of them there",
         %{path: path, old: old, credential: credential} = context do
      %{one: one, two: two, devices: devices} = context

      [in_one, in_two] =
        for network <- [one, two],
            do: service!(credential, network, Map.fetch!(devices, network), 8443)

      new = joined!(path)
      begin()
      run_jobs()
      assert holders(in_one) == [old] and holders(in_two) == [old]

      out_of(one)
      assert holders(in_one) == [new] and holders(in_two) == [old]
      assert Grants.default_paths_beside_the_gateway() == []

      # The old node's own way to the new gateway is a node's, and it has it.
      assert old in holders(Grants.gateway_service(one).id)

      # The gateway's node in a later move is given them again, on the row it
      # had: here the old one, put back in one network by an operator.
      :ok = remove!(one, new)
      actor = Actor.system(:test, network_id: one)
      attrs = %{organization_id: one, kind: :gateway, port: 443}
      {:ok, _declared} = Services.declare_or_reenter(actor, Repo.get!(Node, old), attrs)
      {:ok, _} = Platform.place_gateway(actor, Repo.get!(Node, old), Repo.get!(Network, one))
      assert old in holders(in_one)
    end

    # The control plane gives what a lease is asked for with while the gateway
    # of the network has a path to the service, whichever node that is.
    test "goes on giving a lease's request while the old node is the network's gateway, " <>
           "and once the new one is",
         %{path: path, credential: credential, one: one, devices: devices} do
      service = service!(credential, one, Map.fetch!(devices, one), 8443)
      asked = "/networks/#{one}/services/#{service}/lease-request"
      call!(credential, :get, asked, 200)

      new = joined!(path)
      begin()
      run_jobs()
      call!(credential, :get, asked, 200)

      out_of(one)
      call!(credential, :get, asked, 200)

      # With no gateway in the network there is none to ask.
      :ok = remove!(one, new)
      assert call!(credential, :get, asked, 409) == %{"error" => "not_leasable"}
    end

    # What a run of `:all` after the new node is named leaves of the old one:
    # its places. In a closed network too.
    test "of every network leaves no listener of the old node's, no path it held as the " <>
           "gateway, and nothing for the job or another run",
         %{old: old, credential: credential} = context do
      {new, [first, second, third] = networks} = begun!(context)

      device = fn network ->
        Repo.one!(
          from(grant in NodeGrant,
            where: grant.organization_id == ^network and grant.node_id not in ^[old, new],
            select: grant.node_id
          )
        )
      end

      services =
        for network <- networks, do: service!(credential, network, device.(network), 8443)

      call!(credential, :put, "/networks/#{second}/closure", 200)
      run_jobs()

      assert out_of(:all) =~ "3 listeners removed, 0 would be"
      run_jobs()

      assert Enum.map([first, second, third], &approved_in/1) == [new, new, new]
      assert Enum.map(services, &holders/1) == [[new], [new], [new]]

      refute Repo.exists?(
               from(service in NodeService,
                 where: service.node_id == ^old and service.status != :removed
               )
             )

      for network <- networks, do: assert(placed?(old, network))

      before = ledgers()
      minute!()
      assert out_of(:all) =~ "0 listeners removed, 0 would be. There is no other node's listener"
      assert begin() =~ "no node has joined after it. Nothing was removed."
      assert ledgers() == before
    end

    # Two runs at once: the second has the lock when the first is done.
    test "removes nothing where another run removed the listener first, and the job " <>
           "places the gateway in a network left with none",
         %{path: path, old: old, one: one, two: two} do
      new = joined!(path)
      begin()
      run_jobs()
      before = facts(one)

      beaten = fn
        %{query: "SELECT pg_try_advisory_xact_lock" <> _rest, params: [_class, ^one]} ->
          if Process.get(:beaten) != true do
            Process.put(:beaten, true)
            :ok = remove!(one, old)
            send(self(), {:seen, facts(one)})
          end

        _query ->
          :ok
      end

      did = stepped(fn -> out_of(one) end, beaten)
      assert [removed] = seen()
      assert removed != before

      assert did =~ "nothing removed: the gateway listener of node #{old} was removed while"
      assert did =~ "0 listeners removed, 0 would be, 1 removed by another run"
      assert facts(one) == removed
      assert gateway_of(one) == nil and gateway_of(two) == old

      minute!()
      assert gateway_of(one) == new and gateway_of(two) == old
    end
  end

  describe "the end of a move" do
    test "revokes the old node and ends its place in every network, a closed one among " <>
           "them, and leaves each its gateway and what its tenant has",
         %{old: old, credential: credential, devices: devices, one: one} = context do
      {new, networks} = begun!(context)
      closed = Enum.max(networks -- [one])
      {:ok, %{address: address}} = Grants.gateway_endpoint(one)
      %{dns_label: name} = Repo.get_by!(NodeGrant, node_id: old, organization_id: one)

      policy = %{
        policy:
          Jason.encode!(%{
            hosts: %{was: address},
            acls: [%{action: "accept", src: ["*"], dst: ["was:443", "#{name}:443"]}]
          })
      }

      call!(credential, :put, "/networks/#{one}/policy", 200, policy)
      call!(credential, :put, "/networks/#{closed}/closure", 200)
      out_of(:all)
      run_jobs()
      held = world(Map.fetch!(devices, one))

      every = Enum.sort([Network.platform_id() | networks])
      before = everything()
      kept = for network <- networks, do: {approved_in(network), held(network)}

      would = finish(old, dry_run: true)
      joined = DateTime.to_iso8601(Repo.get!(Node, old).inserted_at)
      assert would =~ "would end the place of node #{old} (gateway, head node "
      assert would =~ "joined #{joined}) in 4 network(s), and revoke it:"

      assert Regex.scan(~r/^  network (\S+) \(/m, would, capture: :all_but_first) ==
               Enum.map(every, &[&1])

      assert would =~ "Nothing was changed."
      assert everything() == before

      did = finish(old)
      assert did =~ "ended the place of node #{old} (gateway, head node "
      assert did =~ ") in 4 network(s), and revoked it. The move is over."
      assert Repo.get!(Node, old).status == :revoked
      assert_enqueued(worker: HeadRemovalWorker, args: %{node_id: old})
      for network <- every, do: refute(placed?(old, network))
      run_jobs()

      assert Overlay.platform_gateway_node().id == new
      assert for(network <- networks, do: {approved_in(network), held(network)}) == kept
      assert world(Map.fetch!(devices, one)).rendered == held.rendered

      # A policy that names the old node is good still, and opens nothing.
      call!(credential, :put, "/networks/#{one}/policy", 200, policy)
      run_jobs()
      assert world(Map.fetch!(devices, one)).rendered == held.rendered

      # Nothing is left for a second run, nor for the commands before it.
      before = everything()

      for opts <- [[], [dry_run: true]] do
        assert finish(old, opts) =~
                 "node #{old} (gateway) is revoked already. Nothing was changed."
      end

      assert begin() =~ "no node has joined after it. Nothing was removed."
      assert out_of(:all) =~ "0 listeners removed, 0 would be."
      assert everything() == before
    end

    test "is refused for a node that is a gateway anywhere and for one that never was, and " <>
           "why is said",
         %{path: path, old: old, one: one, two: two, devices: devices} do
      refused = fn node, why ->
        for opts <- [[], [dry_run: true]] do
          before = everything()
          {"", said} = failed(fn -> Release.gateway_move_end(node, opts) end)
          assert said =~ "Node #{node} was not revoked, and nothing was changed: "
          for line <- List.wrap(why), do: assert(said =~ line)
          assert everything() == before
        end
      end

      refused.(old, "it is the installation's gateway")
      refused.(Map.fetch!(devices, one), "it never was a gateway")
      refused.(UUIDv7.generate(), "there is no such node")
      refused.("hn-1", "there is no such node")

      new = joined!(path)
      refused.(new, "it never was a gateway")
      begin()
      refused.(new, "it is the installation's gateway")
      refused.(old, ["of 2 network(s) still", "network #{one} (", "network #{two} ("])

      # A network that keeps the old node's listener is one of these.
      out_of(:all)
      assert gateway_of(two) == new
      :ok = remove!(two, new)
      stands!(old, two)
      assert out_of(:all) =~ "0 listeners removed, 0 would be, 1 kept"
      refused.(old, ["of 1 network(s) still", "network #{two} ("])
    end

    test "leaves what one revocation of the whole leaves", %{old: old} = context do
      {_new, networks} = begun!(context)
      out_of(:all)
      run_jobs()
      assert world(old)
      every = [Network.platform_id() | networks]

      {:error, whole} =
        Repo.transaction(fn ->
          actor = Actor.system(:test, network_id: Network.platform_id())
          seeded = MapSet.new(Nodes.revocation_org_ids(old))
          :ok = Grants.lock_organizations(every)
          {:ok, _revoked} = Nodes.release(actor, Repo.get!(Node, old), nil, "test", seeded)
          Repo.rollback(outcome(old, every))
        end)

      assert Repo.get!(Node, old).status == :active
      finish(old)
      mine = outcome(old, every)
      for {part, left} <- whole, do: assert({part, mine[part]} == {part, left})
      assert %{head_told: ["removed"], removals: [^old], places: [_, _, _, _]} = whole
      assert Enum.all?(whole.told, &({:node_events, "revoked"} in &1))
    end

    # The database refusing what is asked in the second network, once, stands for
    # whatever ends a run. The network after it would not be refused.
    test "stops at the first place that fails, and the next run ends the others",
         %{old: old} = context do
      {_new, [first, second, third]} = begun!(context)
      out_of(:all)
      run_jobs()

      platform = Network.platform_id()

      # Once the place in `network` is ended, and before that is committed.
      stopped = fn network ->
        fails = fn _query ->
          if Process.get(:failed) != network and Repo.in_transaction?() and
               not placed?(old, network) do
            Process.put(:failed, network)
            {:error, %Postgrex.Error{}} = Repo.query("SELECT 1/0")
          end
        end

        {"", said} = stepped(fn -> failed(fn -> Release.gateway_move_end(old) end) end, fails)
        assert said =~ "The database failed while node #{old} was being ended. "
        assert said =~ "The error: ERROR "
        assert Repo.get!(Node, old).status == :active

        places = for place <- [first, second, third, platform], do: placed?(old, place)
        {said, places}
      end

      {said, places} = stopped.(second)
      assert said =~ "Its place was ended in 1 network(s), which stays so"
      assert places == [false, true, true, true]

      assert finish(old, dry_run: true) =~
               "in 3 network(s), beside 1 where it had ended before, and revoke it:"

      # The same inside the last step.
      {said, places} = stopped.(platform)
      assert said =~ "in 2 network(s), beside 1 where it had ended before, which stays so"
      assert places == [false, false, false, true]

      assert finish(old) =~
               "in 1 network(s), beside 3 where it had ended before, and revoked it."

      refute placed?(old, platform)
      assert Repo.get!(Node, old).status == :revoked
    end

    test "is refused while the installation has no gateway, which a revocation would not " <>
           "give back",
         %{path: path, old: old, one: one, two: two} do
      platform = Network.platform_id()

      refused = fn node ->
        for opts <- [[], [dry_run: true]] do
          before = everything()
          {"", said} = failed(fn -> Release.gateway_move_end(node, opts) end)
          assert said =~ "Node #{node} was not revoked, and nothing was changed: "
          assert said =~ "the installation has no gateway."
          assert everything() == before
        end
      end

      # A new node that is named, and the old one that serves still.
      new = joined!(path)
      begin()
      :ok = remove!(platform, new)
      refused.(new)
      refused.(old)

      # The only gateway, whose listeners are all removed.
      for network <- [one, two], do: :ok = remove!(network, old)
      refused.(old)
      stands!(new, platform)
      assert finish(old) =~ "and revoked it. The move is over."
    end

    for {inside, places} <- [{"a place", 1}, {"the last step", 3}] do
      test "stops in #{inside} when the installation's gateway is gone by then",
           %{old: old} = context do
        {new, networks} = begun!(context)
        out_of(:all)
        run_jobs()
        platform = Network.platform_id()
        last? = unquote(inside) == "the last step"
        from = if last?, do: platform, else: Enum.at(networks, 1)

        gone = fn
          %{query: "SELECT pg_try_advisory_xact_lock" <> _rest, params: [_class, ^from]} ->
            :ok = remove!(platform, new)

          _query ->
            :ok
        end

        {"", said} = stepped(fn -> failed(fn -> Release.gateway_move_end(old) end) end, gone)
        assert said =~ "Its place was ended in #{unquote(places)} network(s), which stays so"
        assert said =~ "the installation has no gateway."
        assert Repo.get!(Node, old).status == :active
        assert Enum.count(networks, &placed?(old, &1)) == 3 - unquote(places)
        assert placed?(old, platform)
      end
    end

    test "names the computer runner whose door goes with the node, before it goes",
         %{old: old} = context do
      previous = Application.get_env(:sixnet, ComputerRunners)
      on_exit(fn -> Application.put_env(:sixnet, ComputerRunners, previous) end)
      {new, _networks} = begun!(context)
      out_of(:all)
      listed = Jason.encode!([%{id: "here", node_id: old}, %{id: "elsewhere", node_id: new}])
      Application.put_env(:sixnet, ComputerRunners, runners: listed)

      would = finish(old, dry_run: true)
      assert would =~ "It is the host of the computer runner here too, whose door ends with it."
      refute would =~ "elsewhere"
    end

    test "stops at a node that is made a gateway part way, and says what it ended",
         %{old: old} = context do
      {new, [first, second, third]} = begun!(context)
      out_of(:all)
      run_jobs()

      # In the first place's own transaction, once the place is ended.
      made = fn _query ->
        if Process.get(:made) != true and Repo.in_transaction?() and not placed?(old, first) do
          Process.put(:made, true)
          :ok = remove!(third, new)
          stands!(old, third)
        end
      end

      {"", said} = stepped(fn -> failed(fn -> Release.gateway_move_end(old) end) end, made)

      assert said =~
               "Node #{old} was not revoked. Its place was ended in 1 network(s), which stays"

      assert said =~ "it is the gateway of 1 network(s) still."
      assert said =~ "network #{third} ("
      assert Repo.get!(Node, old).status == :active
      assert Enum.map([first, second, third], &placed?(old, &1)) == [false, true, true]
      assert gateway_of(third) == old
    end

    test "says what it ended itself where another run revoked the node meanwhile",
         %{old: old} = context do
      {_new, [first | _] = networks} = begun!(context)
      out_of(:all)
      run_jobs()

      # The whole of the other run, as this one comes to its second place.
      other = fn %{query: query} ->
        if Process.get(:other) == nil and query =~ "pg_try_advisory_xact_lock" and
             not placed?(old, first),
           do: Process.put(:other, finish(old))
      end

      mine = stepped(fn -> finish(old) end, other)
      assert Process.get(:other) =~ "in 3 network(s), beside 1 where it had ended before, and rev"
      assert mine =~ "ended the place of node #{old} (gateway) in 1 network(s). It was revoked"
      refute mine =~ "Nothing was changed."

      for network <- [Network.platform_id() | networks] do
        place = Repo.get_by!(NodeGrant, node_id: old, organization_id: network)
        ends = from(e in NodeGrantEvent, where: e.node_grant_id == ^place.id)
        [ended] = Repo.all(where(ends, [e], e.kind == "deactivated"))
        assert ended.payload["reason"] =~ "the node was revoked: "
      end
    end

    # The listener is a gateway's again inside the last step, before it asks.
    test "asks again under the revocation's locks", %{old: old, one: one} = context do
      {new, networks} = begun!(context)
      out_of(:all)
      run_jobs()
      platform = Network.platform_id()
      listeners = from(s in NodeService, where: s.kind == :gateway and s.organization_id == ^one)

      again = fn
        %{query: "SELECT pg_try_advisory_xact_lock" <> _rest, params: [_class, ^platform]} ->
          {1, _} = Repo.update_all(where(listeners, node_id: ^new), set: [status: :removed])
          {1, _} = Repo.update_all(where(listeners, node_id: ^old), set: [status: :approved])

        _query ->
          :ok
      end

      {"", said} = stepped(fn -> failed(fn -> Release.gateway_move_end(old) end) end, again)
      assert said =~ "Its place was ended in 3 network(s), which stays so"
      assert said =~ "network #{one} ("
      assert Repo.get!(Node, old).status == :active
      assert placed?(old, platform)
      for network <- networks, do: refute(placed?(old, network))

      assert finish(old) =~ "in 1 network(s), beside 3 where it had ended before, and revoked it."
    end

    @tag gateway: :another_machine
    test "is for a gateway that was another machine's too", %{path: path, old: old} do
      joined!(path)
      begin()
      out_of(:all)
      assert finish(old) =~ "ended the place of node #{old} ("
      assert Repo.get!(Node, old).status == :revoked
    end

    test "is asked about under the placement's lock, and then the ledgers' in their one order",
         %{path: path, old: old, one: one, two: two} do
      joined!(path)
      begin()
      out_of(:all)
      run_jobs()

      stepped(fn -> finish(old) end, fn %{query: query, params: params} ->
        cond do
          query =~ "advisory_xact_lock" -> send(self(), {:seen, params})
          query =~ ~s(FROM "node_services") -> send(self(), {:seen, :listeners})
          true -> :ok
        end
      end)

      platform = Network.platform_id()
      {places, last} = Enum.split_while(seen(), &(not match?([_class, ^platform], &1)))

      # Each place's, after the questions asked before the first.
      for network <- [one, two] do
        from = Enum.drop_while(places, &(not match?([_class, ^network], &1)))
        {locks, [:listeners | _rest]} = Enum.split_while(from, &(&1 != :listeners))
        assert [[_class, ^network], ["node_grant_events:org:" <> ^network] | _ledgers] = locks
      end

      # The last step's, after those of each place.
      {locks, [:listeners | _rest]} = Enum.split_while(last, &(&1 != :listeners))
      assert [[_class, ^platform], [first] | _ledgers] = locks
      assert first =~ "node_grant_events:org:"
    end
  end

  # What the end of a node leaves: the rows, what is queued, and what each
  # network is told of it.
  defp outcome(node, networks) do
    rows = fn schema, fields ->
      Repo.all(from(row in schema, order_by: row.id, select: map(row, ^fields)))
    end

    jobs = fn worker ->
      for(job <- all_enqueued(worker: worker), do: job.args["node_id"])
      |> Enum.uniq()
      |> Enum.sort()
    end

    %{
      nodes: rows.(Node, [:id, :status]),
      places:
        Enum.filter(
          rows.(NodeGrant, [:node_id, :organization_id, :status]),
          &(&1.node_id == node)
        ),
      everybodys: rows.(NodeGrant, [:id, :status]),
      services: rows.(NodeService, [:id, :status]),
      paths: rows.(ReachGrant, [:id, :status]),
      world: Store.latest_world(node),
      head_told:
        Repo.all(
          from(c in Change, where: c.node_id == ^node and c.kind == "removed", select: c.kind)
        ),
      removals: jobs.(HeadRemovalWorker),
      renders: jobs.(RenderWorker),
      told:
        for network <- networks do
          Network
          |> Repo.get!(network)
          |> Inspection.timeline(node_id: node)
          |> Enum.map(&{&1.ledger, &1.type})
          |> Enum.sort()
        end
    }
  end

  # What a command that changes nothing leaves as it was.
  defp everything do
    {ledgers(), Repo.aggregate(NodeEvent, :count),
     Repo.all(from(node in Node, order_by: node.id, select: {node.id, node.status}))}
  end

  defp mode(path), do: File.lstat!(path).mode &&& 0o777
end
