defmodule SixnetWeb.GatewayMoveTest do
  @moduledoc """
  The gateway moved from one node to another by the operator's commands alone
  (`Sixnet.Release.gateway_move_key/1`, `gateway_move_begin/1` and
  `gateway_move_out_of/2`), as `docs/gateway-move.md` has them: the head
  reports the node that joins with the key, the minute's job places it, and a
  tenant enrols over HTTP before, during and after.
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
  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Overlay.GatewayBootstrap
  alias Sixnet.Overlay.GatewayMove
  alias Sixnet.Overlay.GatewayPlacementWorker
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeGrantEvent
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.NodeServiceEvent
  alias Sixnet.Overlay.Platform
  alias Sixnet.Overlay.Policies
  alias Sixnet.Overlay.Render.Store
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Overlay.Services
  alias Sixnet.Release
  alias Sixnet.Repo

  # An installation with its gateway, and a tenant with two networks, a device
  # in each.
  setup %{tmp_dir: dir} = context do
    path = Path.join(dir, "gateway.env")

    if context[:gateway] == :another_machine do
      %{node: node} = platform!()
      %{path: path, old: node.id}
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
    do: for(event <- [NodeGrantEvent, NodeServiceEvent], do: Repo.aggregate(event, :count))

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
      assert did =~ "network #{one} (#{slug.(one)}): removed the gateway listener of node #{old}"
      refute did =~ two
      assert did =~ "1 listeners removed, 0 would be"

      # Until the job's minute the network has no gateway. Its device keeps
      # the World it had, the old gateway in it, and so does the old node,
      # for every network: it is rendered for all its networks or for none.
      run_jobs()
      assert gateway_of(one) == nil and gateway_of(two) == old
      assert placed?(old, one)
      assert world(device).revision == held.revision
      assert world(old).revision == old_held.revision
      assert {201, _enrolled} = enrol(credential, two)

      # The minute's job places the new node there. The device's World names
      # it, and the old node keeps its place.
      minute!()
      assert gateway_of(one) == new and gateway_of(two) == old
      {:ok, %{address: now}} = Grants.gateway_endpoint(one)
      assert now != was
      assert {201, %{"enrollment" => %{"gateway_addr" => ^now}}} = enrol(credential, one)
      assert world(device).revision > held.revision
      assert Jason.encode!(world(device).rendered) =~ now
      assert placed?(old, one)
      assert Policies.platform_machines_of(one) == MapSet.new([old, new])

      # The rest. An enrolment does not wait for the job's minute: it places
      # the gateway in a network that has none, as it does in a new network.
      did = out_of(:all)
      assert did =~ "network #{two} (#{slug.(two)}): removed the gateway listener of node #{old}"
      refute did =~ one
      assert did =~ "1 listeners removed"
      run_jobs()
      assert gateway_of(two) == nil
      assert {201, %{"enrollment" => %{"gateway_addr" => in_two}}} = enrol(credential, two)
      assert gateway_of(two) == new
      assert {:ok, %{address: ^in_two}} = Grants.gateway_endpoint(two)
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
      minute!()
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
      minute!()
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

    test "is not minted where there is no gateway to move", %{path: path, old: old} do
      :ok = remove!(Network.platform_id(), old)

      assert_raise RuntimeError, ~r/There is no gateway to move/, fn -> key(path) end
      refute File.exists?(path)
      assert live_keys() == []
    end
  end

  describe "naming the new node" do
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
      minute!()
      assert gateway_of(one) == new

      :ok = remove!(one, new)
      actor = Actor.system(:test, network_id: one)
      old_node = Repo.get!(Node, old)
      attrs = %{organization_id: one, kind: :gateway, port: 443}
      {:ok, _declared} = Services.declare_or_reenter(actor, old_node, attrs)
      {:ok, _placed} = Platform.place_gateway(actor, old_node, Repo.get!(Network, one))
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

  defp mode(path), do: File.lstat!(path).mode &&& 0o777
end
