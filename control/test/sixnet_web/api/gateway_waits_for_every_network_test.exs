defmodule SixnetWeb.Api.GatewayWaitsForEveryNetworkTest do
  @moduledoc """
  The platform's gateway is one node with a place in every network it serves,
  and a node is rendered all or nothing across its networks
  (`Sixnet.Overlay.RenderWorker`, `:awaiting_gateway`). So one network left
  with the gateway placed and no approved listener makes the gateway's own
  node wait, and while it waits nothing is put in its World: a device enrolled
  meanwhile in any network, another tenant's among them, is told of the
  gateway and is not named there.

  Three things are held here. No call a tenant can make with its own
  credential leaves a network that way. What the state is, made as a failed
  approval or a removed listener leaves it: what it costs, that the tenant
  cannot end it, and what does and does not. And what a move of the gateway to
  another node goes through, step by step.

  What ends it here is a placement asked for by an enrolment or a membership.
  `Sixnet.Overlay.GatewayPlacementWorker` asks for the same placement each
  minute, and its own tests (`SixnetWeb.Api.GatewayPlacementTest`) hold what a
  pass finishes and what it leaves. No test here runs a pass, so each shows
  the state as it stands until the next one.

  These are the facts as they stand, not a ruling that they should stay: a
  change that renders the gateway network by network changes the tests of the
  second and third.
  """

  # Not async, for the reason `Sixnet.Overlay.NodeLedgerTest` is not.
  use SixnetWeb.ConnCase, async: false
  use Oban.Testing, repo: Sixnet.Repo

  # A render of the platform's own node says each time that the platform has
  # no login origin.
  @moduletag capture_log: true

  import Ecto.Query
  import ExUnit.CaptureIO
  import ExUnit.CaptureLog
  import Sixnet.AccountsFixtures, only: [machine_fixture: 1, system_org_fixture: 0]
  import Sixnet.OverlayFixtures, only: [overlay_scope_fixture: 0, platform_scope: 1]
  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.Platform
  alias Sixnet.Overlay.Render.Store
  alias Sixnet.Overlay.RenderMark
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Overlay.Services
  alias Sixnet.Release
  alias Sixnet.Repo
  alias Sixnet.Tenants

  @past "2020-01-01T00:00:00.000000Z"

  # A tenant with one network the gateway is placed in, a person in it and a
  # server with a listener.
  defp tenant!(origin) do
    name = "tenant-#{System.unique_integer([:positive])}"
    {:ok, _tenant, credential} = Tenants.create(name, login_origin: origin)
    network = network!(credential)
    :ok = place_gateway!(credential, network)

    %{
      credential: credential,
      network: network,
      person: member!(credential, network),
      server: machine_node!(credential, network)
    }
  end

  defp two_tenants(_context) do
    platform!()
    tenants = %{one: tenant!("https://one.example"), two: tenant!("https://two.example")}
    run_jobs()
    Map.put(tenants, :gateway, Platform.gateway_node())
  end

  defp run_jobs,
    do: Oban.drain_queue(queue: :overlay, with_recursion: true, with_safety: false)

  defp actor(network), do: Actor.system(:test, network_id: network)

  # The network's gateway listener that is not removed, in whatever status.
  defp listener(network) do
    Repo.one!(
      from(service in NodeService,
        where: service.organization_id == ^network,
        where: service.kind == :gateway and service.status != :removed
      )
    )
  end

  # What the first half of a placement leaves when the second fails: the
  # listener declared and not approved.
  defp declared!(network) do
    Repo.update_all(from(s in NodeService, where: s.id == ^listener(network).id),
      set: [status: :declared]
    )

    :ok
  end

  # The first step of a move, which only the platform can take.
  defp remove!(network) do
    {:ok, _removed} = Services.remove(actor(network), listener(network), "moving the gateway")
    run_jobs()
    :ok
  end

  # How a gateway's own node is rendered now, and how many of the networks it
  # has a place in have no approved listener.
  defp state(gateway) do
    {:ok, _jobs} = RenderWorker.enqueue([gateway.id])
    run_jobs()

    waiting =
      NodeGrant
      |> where([grant], grant.node_id == ^gateway.id and grant.status == :active)
      |> select([grant], grant.organization_id)
      |> Repo.all()
      |> Enum.count(&is_nil(Grants.gateway_service(&1)))

    {Repo.get!(RenderMark, gateway.id).outcome, waiting}
  end

  defp rendered?(gateway) do
    case state(gateway) do
      {outcome, 0} when outcome in [:rendered, :unchanged] -> true
      _waiting -> false
    end
  end

  defp head_world(node), do: as_head(:get, "/world/#{Repo.get!(Node, node.id).head_node_id}")

  defp outcome(node), do: Repo.get!(RenderMark, node.id).outcome

  defp enrolments(tenant), do: "/networks/#{tenant.network}/members/#{tenant.person}/enrollments"

  # A device of the tenant's person, joined now, with its address.
  defp join!(tenant) do
    %{"enrollment" => material} =
      call!(tenant.credential, :post, enrolments(tenant), 201, %{label: "laptop"})

    device = register!(material)
    run_jobs()
    Map.put(device, :address, address!(tenant.network, device.id))
  end

  # Whether a World says anything of the node at this address: its name, a
  # rule from it or to it.
  defp names?(world, address), do: Jason.encode!(world) =~ hd(String.split(address, "/"))

  # Another of the platform's machines, joined, with no place yet.
  defp second_gateway! do
    platform = platform_scope(overlay_scope_fixture())
    machine = machine_fixture(%{organization: system_org_fixture()})
    node = %{name: "gateway-two", machine_id: machine.id, head_node_id: "hn-gateway-two"}
    {:ok, new} = Overlay.enroll_node(platform, node)
    {platform, new}
  end

  describe "a tenant, with its own credential," do
    setup :two_tenants

    # Every door that changes a service or a node asks for a claim of the
    # tenant's own on that node, and the gateway's claim is the platform's.
    # The gateway is shown to the tenant and is not the tenant's to change.
    test "cannot leave a network with the gateway placed and no approved listener", ctx do
      %{one: one, two: two, gateway: gateway} = ctx
      assert rendered?(gateway)

      [mine, theirs] = [listener(one.network).id, listener(two.network).id]
      [n, m, g] = ["/networks/#{one.network}", "/networks/#{two.network}", gateway.id]
      [person, network] = [UUIDv7.generate(), UUIDv7.generate()]
      door = %{kind: "gateway"}

      calls = [
        # The gateway's listener in the tenant's own network.
        {:get, "#{n}/services/#{mine}", %{}, 200},
        {:delete, "#{n}/services/#{mine}", %{}, 404},
        {:put, "#{n}/services/#{mine}/approval", %{}, 404},
        # Its listener in another tenant's, named through either network.
        {:delete, "#{n}/services/#{theirs}", %{}, 404},
        {:put, "#{n}/services/#{theirs}/approval", %{}, 404},
        {:delete, "#{m}/services/#{theirs}", %{}, 404},
        {:put, "#{m}/services/#{theirs}/approval", %{}, 404},
        # The gateway's node.
        {:put, "#{n}/nodes/#{g}/services/443", %{kind: "api"}, 404},
        {:put, "#{n}/nodes/#{g}/services/8443", door, 404},
        {:put, "#{n}/nodes/#{g}/tags", %{tags: ["tag:db"]}, 404},
        {:delete, "#{n}/nodes/#{g}", %{}, 404},
        {:get, "/nodes/#{g}", %{}, 404},
        {:delete, "/nodes/#{g}", %{}, 404},
        {:put, "/nodes/#{g}/claim-expiry", %{expires_at: @past, shorten: true}, 404},
        # It is shown, with its listener.
        {:get, "#{n}/nodes/#{g}", %{}, 200},
        {:get, "#{n}/services", %{}, 200},
        {:get, "#{n}/nodes", %{}, 200},
        # A gateway of the tenant's own.
        {:put, "#{n}/nodes/#{one.server}/services/9443", door, 422},
        {:put, "#{n}/nodes/#{one.server}/services/8080", %{kind: "api"}, 200},
        {:put, "#{n}/nodes/#{one.server}/services/8080", door, 409},
        {:put, "#{n}/site-runtime", %{}, 409},
        # The network and who is in it.
        {:put, "#{n}/closure", %{}, 200},
        {:delete, "#{n}/closure", %{}, 200},
        {:put, "/networks/#{network}", %{name: "New", slug: "new-#{g}"}, 201},
        {:put, "/people/#{person}", %{label: "Bob"}, 200},
        {:put, "#{n}/members/#{person}", %{}, 200},
        {:post, enrolments(one), %{label: "laptop"}, 201},
        {:delete, "#{n}/members/#{one.person}", %{}, 200},
        {:delete, "/people/#{one.person}", %{}, 200},
        {:delete, "#{n}/nodes/#{one.server}", %{}, 200}
      ]

      for {method, path, body, status} <- calls do
        conn = call(one.credential, method, path, body)
        said = "#{method} #{path} answered #{conn.status}: #{conn.resp_body}"
        assert conn.status == status, said
        assert rendered?(gateway), "the gateway waits after #{said}"
      end

      assert length(calls) == 30
    end
  end

  describe "a network whose gateway listener is not approved" do
    setup :two_tenants

    # Another tenant's new device is told of the gateway and is not in the
    # gateway's World.
    test "makes the gateway wait for every network, until it is placed there again: here " <>
           "by the next enrolment minted there",
         %{one: one, two: two, gateway: gateway} do
      before = join!(two)
      assert names?(head_world(gateway), before.address)

      :ok = declared!(one.network)
      assert state(gateway) == {:awaiting_gateway, 1}

      # The other tenant's network has its gateway, so its device is rendered
      # whole and is told where the gateway is. The gateway is told nothing.
      device = join!(two)
      assert outcome(device) == :rendered
      assert names?(head_world(device), address!(two.network, gateway.id))
      refute names?(head_world(gateway), device.address)

      # The tenant whose network it is cannot end it.
      approval = "/networks/#{one.network}/services/#{listener(one.network).id}/approval"
      assert call!(one.credential, :put, approval, 404) == %{"error" => "not_found"}
      assert state(gateway) == {:awaiting_gateway, 1}

      # An enrolment minted in that network places the gateway again, which
      # approves the listener the first placement left.
      call!(one.credential, :post, enrolments(one), 201, %{label: "laptop"})
      assert listener(one.network).status == :approved
      assert rendered?(gateway)
      assert names?(head_world(gateway), device.address)
    end

    test "is ended as well by a membership of a person who has a device there", ctx do
      %{one: one, gateway: gateway} = ctx
      join!(one)
      :ok = declared!(one.network)
      assert state(gateway) == {:awaiting_gateway, 1}

      second = network!(one.credential)
      call!(one.credential, :put, "/networks/#{second}/members/#{one.person}", 200)
      run_jobs()

      assert listener(one.network).status == :approved
      assert rendered?(gateway)
    end

    # A removal is not a declaration that failed: it is somebody's act, and a
    # placement of the same node does not undo it. It is refused by name with
    # nothing written, so the network's enrolments are refused and the gateway
    # goes on waiting. Ending the node's place there is what stops the wait.
    test "and was removed from the node that is still the gateway: placement does not put " <>
           "it back",
         %{one: one, two: two, gateway: gateway} do
      :ok = remove!(one.network)
      assert state(gateway) == {:awaiting_gateway, 1}

      device = join!(two)
      refute names?(head_world(gateway), device.address)

      log =
        capture_log(fn ->
          assert call!(one.credential, :post, enrolments(one), 409, %{label: "laptop"}) ==
                   %{"error" => "no_gateway"}
        end)

      assert log =~ "could not place the platform gateway #{gateway.id}"
      assert log =~ ":gateway_removed"
      assert state(gateway) == {:awaiting_gateway, 1}

      # The gateway has no place in the network it left, so it waits for none.
      grant = Repo.get_by!(NodeGrant, node_id: gateway.id, organization_id: one.network)
      {:ok, _ended} = Grants.deactivate(actor(one.network), grant, "moved")
      run_jobs()
      assert rendered?(gateway)
      assert names?(head_world(gateway), device.address)

      # And cannot be given one again: a place that ended is not given twice.
      log =
        capture_log(fn ->
          call!(one.credential, :post, enrolments(one), 409, %{label: "laptop"})
        end)

      assert log =~ "node_grants_node_id_organization_id_index"
    end
  end

  describe "a move of the gateway to another node" do
    setup :two_tenants

    # Until the new one is placed in the platform's network, and then in each
    # network from its listener's removal there until that network is given
    # the new one.
    test "has the old node wait for every network, twice", ctx do
      %{one: one, two: two, gateway: old} = ctx
      mine = join!(one)

      # The platform's own network first, which is what says which node the
      # gateway is. Until the new node is placed there the installation has
      # no gateway to give a network, and the old one waits.
      :ok = remove!(Network.platform_id())
      assert state(old) == {:awaiting_gateway, 1}
      assert is_nil(Platform.gateway_node())

      first = join!(two)
      refute names?(head_world(old), first.address)

      fresh = network!(two.credential)
      enrolment = "/networks/#{fresh}/subjects/#{machine!(two.credential, fresh)}/enrollments"
      assert call!(two.credential, :post, enrolment, 409) == %{"error" => "no_gateway"}

      {platform, new} = second_gateway!()
      home = Repo.get!(Network, Network.platform_id())
      {:ok, _placed} = Overlay.place_gateway(platform, new, home)
      run_jobs()
      assert Platform.gateway_node().id == new.id

      # The old node still has its place in the platform's network, which has
      # a gateway again, so it waits no longer and is told of what it missed.
      assert rendered?(old)
      assert names?(head_world(old), first.address)

      # Each network keeps the old node until its listener there is removed.
      # From then every node in that network waits, and so does the old
      # gateway, for the networks it still serves too.
      :ok = remove!(one.network)
      assert state(old) == {:awaiting_gateway, 1}
      assert outcome(mine) == :awaiting_gateway

      second = join!(two)
      refute names?(head_world(old), second.address)

      # The network's next enrolment gives it the new node.
      call!(one.credential, :post, enrolments(one), 201, %{label: "laptop"})
      run_jobs()
      assert Grants.gateway_service(one.network).node_id == new.id
      assert rendered?(old)
      assert rendered?(new)
      assert names?(head_world(old), second.address)

      assert outcome(mine) == :rendered
      assert names?(head_world(mine), address!(one.network, new.id))
      refute names?(head_world(mine), address!(one.network, old.id))

      # The old node keeps its place in the network it left.
      assert Repo.get_by!(NodeGrant, node_id: old.id, organization_id: one.network).status ==
               :active
    end
  end

  # A move leaves the old node with its place in the network and no listener
  # there. A policy gives such a machine nothing, at either end
  # (`SixnetWeb.Api.PolicyPlatformMachineTest` holds that rule case by case).
  # Here it is held along the way a move goes, under a policy that opens
  # everything to everything, with what ends the place, and that a refused
  # placement leaves no such machine.
  describe "a machine of the platform's with a place in a network and no gateway listener there" do
    setup :two_tenants

    @door 9999

    setup %{one: one} do
      call!(one.credential, :put, "/networks/#{one.network}/policy", 200, %{
        policy: ~s({ "acls": [ { "action": "accept", "src": ["*"], "dst": ["*:*"] } ] })
      })

      run_jobs()
      %{mine: join!(one)}
    end

    # What the tenant is answered when it asks whether its device reaches a
    # node on a port no service is on.
    defp asked(tenant, from, to) do
      path =
        "/networks/#{tenant.network}/check?from=#{from.id}&to=#{to.id}&port=#{@door}&proto=tcp"

      case call!(tenant.credential, :get, path, 200) do
        %{"allowed" => true, "basis" => basis} -> "allowed, #{basis}"
        %{"allowed" => false, "reason" => reason} -> "refused, #{reason}"
      end
    end

    # The ports the World stored for `reader` opens from `from` to `to` in
    # the tenant's network, rendered now.
    defp open(tenant, reader, from, to) do
      [src, dst] = for node <- [from, to], do: address!(tenant.network, node.id) <> "/128"
      {:ok, _jobs} = RenderWorker.enqueue([reader.id])
      run_jobs()

      for %{"src" => ^src, "dst" => ^dst, "port_ranges" => ranges} <-
            Store.latest_world(reader.id).rendered["filters"],
          range <- ranges,
          do: range
    end

    test "is given nothing by the tenant's policy once a move has taken its listener and " <>
           "left its place",
         %{one: one, gateway: old, mine: mine} do
      # While it is the gateway: its own listener's port and no more.
      assert asked(one, mine, old) == "refused, port_not_declared"
      assert open(one, mine, mine, old) == [[443, 443]]
      assert open(one, old, mine, old) == [[443, 443]]

      # The move, as far as this network: the platform's own network first,
      # then this one's listener removed and the new node placed here.
      :ok = remove!(Network.platform_id())
      {platform, new} = second_gateway!()

      {:ok, _placed} =
        Overlay.place_gateway(platform, new, Repo.get!(Network, Network.platform_id()))

      :ok = remove!(one.network)
      {:ok, _placed} = Overlay.place_gateway(platform, new, Repo.get!(Network, one.network))
      run_jobs()

      assert Grants.gateway_service(one.network).node_id == new.id

      assert Repo.get_by!(NodeGrant, node_id: old.id, organization_id: one.network).status ==
               :active

      # The old node is the platform's machine still, and the policy that
      # opens everything opens nothing at it, at either end. The device is
      # told that the platform's path to its listener ended.
      assert asked(one, mine, old) == "refused, grant_expired"
      assert open(one, mine, mine, old) == []
      assert open(one, old, mine, old) == []

      # The new one is the gateway.
      assert asked(one, mine, new) == "refused, port_not_declared"
      assert open(one, mine, mine, new) == [[443, 443]]

      # The end of its place there, which no step of the move takes, is what
      # takes it off the network: the device's World says nothing of it
      # before that or after.
      held = address!(one.network, old.id)
      grant = Repo.get_by!(NodeGrant, node_id: old.id, organization_id: one.network)
      {:ok, _ended} = Grants.deactivate(actor(one.network), grant, "moved")
      run_jobs()

      {:ok, _jobs} = RenderWorker.enqueue([mine.id])
      run_jobs()
      refute names?(Store.latest_world(mine.id).rendered, held)

      assert asked(one, mine, old) == "refused, grant_expired"
    end

    # A placement is three writes, and the address is the first. Asked for a
    # network whose gateway is another node, it is refused before the address
    # is given, so the node asked for has no place there for a policy to open.
    test "is not what a refused placement leaves: the node asked for is given no address",
         %{one: one, gateway: old, mine: mine} do
      {platform, new} = second_gateway!()

      assert {:error, :gateway_already_placed} =
               Overlay.place_gateway(platform, new, Repo.get!(Network, one.network))

      run_jobs()

      refute Repo.get_by(NodeGrant, node_id: new.id, organization_id: one.network)
      assert Grants.gateway_service(one.network).node_id == old.id

      {:ok, _jobs} = RenderWorker.enqueue([mine.id])
      run_jobs()
      refute Jason.encode!(Store.latest_world(mine.id).rendered) =~ new.id
      assert open(one, mine, mine, old) == [[443, 443]]
    end
  end

  describe "the command that bootstraps the gateway" do
    @describetag :tmp_dir

    setup %{tmp_dir: dir} do
      platform_head!()
      %{path: Path.join(dir, "gateway.env")}
    end

    defp bootstrap(path), do: capture_io(fn -> Release.bootstrap_gateway(path) end)

    defp key(path) do
      [line] =
        for line <- path |> File.read!() |> String.split("\n", trim: true),
            String.starts_with?(line, "OVERLAY_PREAUTH_KEY="),
            do: line

      String.replace_prefix(line, "OVERLAY_PREAUTH_KEY=", "")
    end

    # It is for an installation's first gateway. With the first node still
    # joined it mints no key for a second: it tries to place the first again,
    # which is refused where that node's listener was removed.
    test "mints no key for another node once the first has lost its listener", %{path: path} do
      assert bootstrap(path) =~ "wrote #{path}"
      gateway = register!(%{"preauth_key" => key(path)})
      run_jobs()
      assert bootstrap(path) =~ "gateway placed: node #{gateway.id}"
      File.rm!(path)

      :ok = remove!(Network.platform_id())
      assert is_nil(Platform.gateway_node())

      error = assert_raise RuntimeError, fn -> bootstrap(path) end
      assert error.message =~ "The gateway was not bootstrapped"
      assert error.message =~ ":gateway_removed"
      refute File.exists?(path)
      assert is_nil(Platform.gateway_node())
    end
  end
end
