defmodule SixnetWeb.Api.ClaimExpiryTest do
  @moduledoc """
  A tenant's claim on a person's device with an expiry
  (`Sixnet.Overlay.ClaimExpiry`): over HTTP as each tenant, as the device
  and as the head, with the jobs run by hand.

  A lapse is made here by sending a time that has passed, which is what the
  render's clock, the database's, reads as lapsed. The sweep is tried against
  that clock once, with a claim one second long.
  """

  # Not async, for the reason `Sixnet.Overlay.NodeLedgerTest` is not.
  use SixnetWeb.ConnCase, async: false
  use Oban.Testing, repo: Sixnet.Repo

  import Ecto.Query
  import ExUnit.CaptureIO
  import ExUnit.CaptureLog
  import SixnetWeb.ApiHelpers

  alias Sixnet.Ledger
  alias Sixnet.Overlay.CAKey
  alias Sixnet.Overlay.ClaimExpiry
  alias Sixnet.Overlay.ClaimExpirySweeper
  alias Sixnet.Overlay.ClaimLapseWorker
  alias Sixnet.Overlay.EgressSelection
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaim
  alias Sixnet.Overlay.NodeClaims
  alias Sixnet.Overlay.NodeConfigRevision
  alias Sixnet.Overlay.NodeEvent
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeKey
  alias Sixnet.Overlay.NodePresence
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.Platform
  alias Sixnet.Overlay.ReachGrant
  alias Sixnet.Overlay.ReachGrants
  alias Sixnet.Overlay.Render.Store
  alias Sixnet.Overlay.RenderMark
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Overlay.TenantRevision
  alias Sixnet.Overlay.TenantRevisionMark
  alias Sixnet.Overlay.TenantRevisions
  alias Sixnet.Overlay.TenantView
  alias Sixnet.Overlay.WorldRevision
  alias Sixnet.Release
  alias Sixnet.Repo
  alias Sixnet.Tenants
  alias SixnetWeb.OverlayRouter

  @day 86_400
  @past "2020-01-01T00:00:00.000000Z"

  setup do
    %{node: gateway} = platform!()
    %{one: tenant!("https://one.example"), gateway: gateway.id}
  end

  ## A tenant, its networks and what is in them

  # Two networks and a person in both, who has a handle a policy can name. A
  # server in each: the first's listens on 22 and 8080, the second's is the
  # one the second network's policy lets the person reach.
  defp tenant!(origin) do
    {:ok, tenant, credential} =
      Tenants.create("tenant-#{System.unique_integer([:positive])}", login_origin: origin)

    [first, second] = [network!(credential), network!(credential)]
    person = UUIDv7.generate()
    handle = "ada-#{System.unique_integer([:positive])}@example.com"
    call!(credential, :put, "/people/#{person}", 200, %{label: "Ada", handle: handle})
    for network <- [first, second], do: call!(credential, :put, members(network, person), 200)
    server = machine_node!(credential, first)

    %{
      id: tenant.id,
      origin: origin,
      credential: credential,
      networks: [first, second],
      person: person,
      handle: handle,
      server: server,
      web: service!(credential, first, server, 8080),
      ssh: service!(credential, first, server, 22, "ssh"),
      other_server: machine_node!(credential, second)
    }
  end

  defp members(network, person), do: "/networks/#{network}/members/#{person}"

  defp mint!(tenant, body) do
    path = members(hd(tenant.networks), tenant.person) <> "/enrollments"
    %{"enrollment" => material} = call!(tenant.credential, :post, path, 201, body)
    material
  end

  # A person's device, joined with this enrolment body.
  defp join!(tenant, body \\ %{label: "laptop"}) do
    material = mint!(tenant, body)
    laptop = Map.put(register!(material), :credential, nil)
    run_jobs()
    exchange = Map.take(material, ~w(enrollment_id nonce))

    assert {200, %{"node_credential" => credential}} =
             as_device(laptop, hd(tenant.networks), :post, "/overlay/enroll/exchange", exchange)

    %{laptop | credential: credential}
  end

  defp attach!(tenant, laptop, from, body \\ %{label: "work laptop"}) do
    material = Map.take(mint!(tenant, body), ~w(enrollment_id nonce))
    assert {200, _attached} = as_device(laptop, from, :post, "/overlay/enroll/attach", material)
    run_jobs()
  end

  defp run_jobs, do: Oban.drain_queue(queue: :overlay, with_recursion: true, with_safety: false)

  # One call from the device at its address in this network, as the gateway
  # forwards it.
  defp as_device(laptop, network, method, path, body \\ %{}) do
    conn =
      Plug.Test.conn(method, path, Jason.encode!(body))
      |> put_req_header("content-type", "application/json")
      |> put_req_header("x-overlay-peer", address!(network, laptop.id))
      |> put_req_header("x-node-capver", "2")

    conn =
      if laptop.credential,
        do: put_req_header(conn, "authorization", "Bearer " <> laptop.credential),
        else: conn

    conn = OverlayRouter.call(conn, OverlayRouter.init([]))
    {conn.status, if(conn.resp_body != "", do: Jason.decode!(conn.resp_body))}
  end

  defp config(laptop, network) do
    assert {200, config} = as_device(laptop, network, :get, "/overlay/self/config")
    config
  end

  ## The claim, as its tenant reads and sets it

  defp set(tenant, laptop, body, status \\ 200),
    do: call!(tenant.credential, :put, "/nodes/#{laptop.id}/claim-expiry", status, body)

  defp lapse!(tenant, laptop) do
    assert %{"claim_lapsed" => true} = set(tenant, laptop, %{expires_at: @past, shorten: true})
    run_jobs()
  end

  defp renew!(tenant, laptop, at \\ in_days(180)) do
    assert %{"claim_lapsed" => false} = set(tenant, laptop, %{expires_at: at})
    run_jobs()
  end

  defp in_days(days),
    do: DateTime.utc_now() |> DateTime.add(days * @day) |> DateTime.to_iso8601()

  defp node(tenant, laptop, status \\ 200),
    do: call!(tenant.credential, :get, "/nodes/#{laptop.id}", status)

  # The tenant's claim as its row says it. Every fold writes the row again.
  defp claim(tenant, laptop) do
    from(c in NodeClaim, where: c.node_id == ^laptop.id and c.tenant_id == ^tenant.id)
    |> Repo.one!()
    |> Map.from_struct()
    |> Map.drop([:__meta__, :updated_at])
  end

  # When the tenant came to have the device, as the network's list says.
  defp registered_at(tenant, network, laptop) do
    %{"nodes" => nodes} = call!(tenant.credential, :get, "/networks/#{network}/nodes", 200)
    Enum.find(nodes, &(&1["node_id"] == laptop.id))["registered_at"]
  end

  # A device whose claim is due in a second. It joins with a long one, which
  # is then cut short: a join takes several calls, and a second may pass
  # before the last of them on a busy machine.
  defp soon_due!(tenant) do
    laptop = join!(tenant, %{label: "laptop", claim_expires_in: 180 * @day})
    soon = DateTime.utc_now() |> DateTime.add(1, :second) |> DateTime.to_iso8601()
    assert %{"claim_lapsed" => false} = set(tenant, laptop, %{expires_at: soon, shorten: true})
    laptop
  end

  defp kinds(laptop) do
    Repo.all(
      from(e in NodeEvent, where: e.node_id == ^laptop.id, order_by: e.seq, select: e.kind)
    )
  end

  defp said(laptop, kind), do: Enum.count(kinds(laptop), &(&1 == kind))

  defp seconds_from_now(iso) do
    {:ok, at, 0} = DateTime.from_iso8601(iso)
    DateTime.diff(at, DateTime.utc_now())
  end

  ## What the network carries

  defp addresses(tenant, laptop) do
    for network <- tenant.networks,
        %{"nodes" => nodes} = call!(tenant.credential, :get, "/networks/#{network}/nodes", 200),
        %{"node_id" => id, "address" => "fd06:" <> _ = address} <- nodes,
        id == laptop.id,
        do: address
  end

  defp head_world(%{head_node_id: head_node_id}), do: as_head(:get, "/world/#{head_node_id}")
  defp head_world(node_id), do: head_world(Repo.get!(Node, node_id))

  # A document as it stands, whatever revision it is.
  defp standing(document), do: Map.delete(document, "revision")

  # Whether a document names one of these addresses anywhere in it.
  defp names?(document, addresses) do
    text = Jason.encode!(document)
    Enum.any?(addresses, &(text =~ ~r/#{Regex.escape(&1)}(?![0-9a-f])/))
  end

  defp check(tenant, network, from, to, port) do
    query = URI.encode_query(%{from: from, to: to, port: port})
    call!(tenant.credential, :get, "/networks/#{network}/check?#{query}", 200)
  end

  defp allowed?(tenant, network, from, to, port),
    do: check(tenant, network, from, to, port)["allowed"]

  defp reach!(tenant, body) do
    path = "/networks/#{hd(tenant.networks)}/reach"
    %{"id" => id} = call!(tenant.credential, :post, path, 201, body)
    id
  end

  # Every way a device is an end of a path, in the tenant's two networks: a
  # path it was given to a service, one it holds as the operator of a machine,
  # one to a service of its own, and one a network's policy draws.
  defp paths!(tenant, laptop) do
    [first, _second] = tenant.networks
    web = reach!(tenant, %{node_id: laptop.id, service_id: tenant.web, expires_at: in_an_hour()})

    operator =
      reach!(tenant, %{
        node_id: laptop.id,
        service_id: tenant.ssh,
        basis: "machine_operator",
        basis_ref: UUIDv7.generate(),
        expires_at: nil
      })

    own = service!(tenant.credential, first, laptop.id, 3000)
    inward = reach!(tenant, %{node_id: tenant.server, service_id: own, expires_at: in_an_hour()})

    policy!(tenant)
    %{web: web, operator: operator, inward: inward, own: own}
  end

  # A policy in the tenant's second network, which lets its person reach the
  # server there.
  defp policy!(tenant) do
    second = List.last(tenant.networks)

    %{"address" => box} =
      call!(tenant.credential, :get, "/networks/#{second}/nodes/#{tenant.other_server}", 200)

    policy = """
    {
      "groups": {"group:eng": ["#{tenant.handle}"]},
      "hosts": {"box": "#{box}"},
      "acls": [{"action": "accept", "proto": "tcp", "src": ["group:eng"], "dst": ["box:9000"]}]
    }
    """

    call!(tenant.credential, :put, "/networks/#{second}/policy", 200, %{policy: policy})
    run_jobs()
  end

  # Each path as `check` answers it: the device's three outward, and the one
  # to it.
  defp reach(tenant, laptop) do
    [first, second] = tenant.networks

    %{
      web: allowed?(tenant, first, laptop.id, tenant.server, 8080),
      operator: allowed?(tenant, first, laptop.id, tenant.server, 22),
      inward: allowed?(tenant, first, tenant.server, laptop.id, 3000),
      policy: allowed?(tenant, second, laptop.id, tenant.other_server, 9000)
    }
  end

  # The rows a lapse must not touch.
  defp rows(laptop) do
    drop = &Map.drop(Map.from_struct(&1), [:__meta__, :organization, :node, :updated_at])

    grants = Repo.all(from(g in NodeGrant, where: g.node_id == ^laptop.id, order_by: g.id))
    services = Repo.all(from(s in NodeService, where: s.node_id == ^laptop.id, order_by: s.id))
    # A key's row is written again by every fold, so it is told by what it says.
    keys =
      Repo.all(
        from(k in NodeKey,
          where: k.node_id == ^laptop.id,
          order_by: k.node_key,
          select: {k.node_key, k.active_from, k.active_until}
        )
      )

    paths =
      Repo.all(
        from(r in ReachGrant,
          left_join: s in NodeService,
          on: s.id == r.service_id,
          where: r.grantee_node_id == ^laptop.id or s.node_id == ^laptop.id,
          order_by: r.id
        )
      )

    node = Repo.get!(Node, laptop.id)

    %{
      grants: Enum.map(grants, drop),
      services: Enum.map(services, drop),
      keys: keys,
      paths: Enum.map(paths, &Map.take(&1, [:id, :status, :expires_at, :basis, :basis_ref])),
      node: {node.status, node.head_node_id, node.node_credential_hash}
    }
  end

  describe "a device joins with an expiry" do
    test "which is its claim's, and is told to the tenant and to the device", ctx do
      %{one: one} = ctx
      laptop = join!(one, %{label: "laptop", claim_expires_in: 180 * @day})

      assert %{"claim_expires_at" => at, "claim_lapsed" => false} = node(one, laptop)
      assert_in_delta seconds_from_now(at), 180 * @day, 60
      assert "claimed" in kinds(laptop)
      assert said(laptop, "claim_expiry_set") == 0

      for network <- one.networks do
        %{"nodes" => nodes} = call!(one.credential, :get, "/networks/#{network}/nodes", 200)

        assert %{"claim_expires_at" => ^at, "claim_lapsed" => false} =
                 Enum.find(nodes, &(&1["node_id"] == laptop.id))

        # A machine's node has no expiry to tell.
        assert Enum.all?(nodes -- [Enum.find(nodes, &(&1["node_id"] == laptop.id))], fn node ->
                 {node["claim_expires_at"], node["claim_lapsed"]} == {nil, false}
               end)
      end

      config = config(laptop, hd(one.networks))
      assert [^at, ^at] = Enum.map(config["grants"], & &1["expires_at"])
      refute Map.has_key?(config, "lapsed")
    end

    test "and a second tenant's attach carries that tenant's own", ctx do
      %{one: one} = ctx
      two = tenant!("https://two.example")
      laptop = join!(one)
      attach!(two, laptop, hd(one.networks), %{label: "work", claim_expires_in: 30 * @day})

      assert %{"claim_expires_at" => nil, "claim_lapsed" => false} = node(one, laptop)
      assert %{"claim_expires_at" => at} = node(two, laptop)
      assert_in_delta seconds_from_now(at), 30 * @day, 60

      by_network =
        Map.new(config(laptop, hd(one.networks))["grants"], &{&1["org_id"], &1["expires_at"]})

      assert by_network ==
               Map.new(
                 for({tenant, at} <- [{one, nil}, {two, at}], id <- tenant.networks, do: {id, at})
               )
    end

    test "only as a person's, and only for a time that could be meant", ctx do
      %{one: one} = ctx
      [network, _other] = one.networks
      enrollments = members(network, one.person) <> "/enrollments"

      # Ten years is the most, and what a 32-bit column cannot hold is refused
      # as any other: it used to reach the database.
      for bad <- [0, -1, "180", 1.5, 10 * 365 * @day + 1, 3_162_240_000] do
        assert %{"error" => "invalid"} =
                 call!(one.credential, :post, enrollments, 422, %{
                   label: "laptop",
                   claim_expires_in: bad
                 })
      end

      assert %{"enrollment" => %{"enrollment_id" => _minted}} =
               call!(one.credential, :post, enrollments, 201, %{
                 label: "ten years",
                 claim_expires_in: 10 * 365 * @day
               })

      machine = machine!(one.credential, network)
      computer = site_computer!(one.credential, network)

      for path <- [
            "/networks/#{network}/subjects/#{machine}/enrollments",
            "/networks/#{network}/computers/#{computer.computer}/enrollments"
          ] do
        assert %{"error" => "claim_expiry_not_allowed"} =
                 call!(one.credential, :post, path, 422, %{
                   claim_expires_in: @day,
                   machine_id: computer.machine
                 })
      end
    end
  end

  describe "a network nobody gave an expiry" do
    test "is told nothing new, and is never swept", ctx do
      %{one: one} = ctx
      laptop = join!(one)
      [first, _second] = one.networks

      config = config(laptop, first)

      assert config |> Map.keys() |> Enum.sort() ==
               ~w(capver_floor egress gateway grants leasable node_id origin renderer_version
                  revision services update)

      for place <- config["grants"] do
        assert place |> Map.keys() |> Enum.sort() == ~w(address gateway_address label org org_id)
      end

      assert %{"claim_expires_at" => nil, "claim_lapsed" => false} = node(one, laptop)
      worlds = for node <- [laptop, one.server, ctx.gateway], do: head_world(node)
      events = kinds(laptop)

      assert {:ok, %{lapsed: 0}} = ClaimExpirySweeper.sweep(~U[2999-01-01 00:00:00.000000Z])
      run_jobs()

      assert kinds(laptop) == events
      assert config(laptop, first) == config
      assert for(node <- [laptop, one.server, ctx.gateway], do: head_world(node)) == worlds
    end
  end

  describe "a lapsed device" do
    setup ctx do
      laptop = join!(ctx.one, %{label: "laptop", claim_expires_in: 180 * @day})
      paths = paths!(ctx.one, laptop)
      %{laptop: laptop, paths: paths}
    end

    test "is an end of no path, has no address to call from, and loses no row", ctx do
      %{one: one, laptop: laptop} = ctx
      [first, second] = one.networks
      mine = addresses(one, laptop)
      assert length(mine) == 2

      # Every path stands, and every node that is an end of one is told it.
      assert reach(one, laptop) == %{web: true, operator: true, inward: true, policy: true}
      others = [one.server, one.other_server, ctx.gateway]
      for node <- others, do: assert(names?(head_world(node), mine))
      assert Enum.sort(head_world(laptop)["addresses"]) == Enum.sort(mine)
      assert head_world(laptop)["filters"] != []
      rows = rows(laptop)

      lapse!(one, laptop)

      # The device's own World is empty, and it is still the head's node.
      world = head_world(laptop)

      assert {world["addresses"], world["names"], world["dns"], world["filters"]} ==
               {[], [], [], []}

      assert Repo.get!(Node, laptop.id).status == :active

      # No other node is told an address, a name or a path of it: neither the
      # paths that were granted nor the one the second network's policy drew.
      for node <- others, do: refute(names?(head_world(node), mine))

      # `check` says why, for each path and in each direction.
      for {network, from, to, port} <- [
            {first, laptop.id, one.server, 8080},
            {first, laptop.id, one.server, 22},
            {first, one.server, laptop.id, 3000},
            {second, laptop.id, one.other_server, 9000}
          ] do
        assert %{"allowed" => false, "reason" => "claim_expired"} =
                 check(one, network, from, to, port)
      end

      # It is refused at the door from each of its addresses, in words a
      # device retries.
      for network <- one.networks do
        assert {401, %{"error" => "claim_expired"}} =
                 as_device(laptop, network, :get, "/overlay/self/config")

        assert {401, %{"error" => "claim_expired"}} =
                 as_device(laptop, network, :post, "/overlay/self/presence", %{version: "1.0.0"})
      end

      # It is not on the map, and the tenant is still told where it was.
      for network <- one.networks do
        map = call!(one.credential, :get, "/networks/#{network}/map", 200)
        refute names?(map, mine)
      end

      assert addresses(one, laptop) == mine
      assert %{"claim_lapsed" => true, "status" => "active"} = node(one, laptop)

      # Nothing ended: every grant, service, path and key is the row it was.
      assert rows(laptop) == rows
    end

    test "is back as it was once the claim is renewed", ctx do
      %{one: one, laptop: laptop, paths: paths} = ctx
      [first, _second] = one.networks
      nodes = [laptop.id, one.server, one.other_server, ctx.gateway]
      worlds = for node <- nodes, do: standing(head_world(node))
      config = config(laptop, first)
      mine = addresses(one, laptop)
      rows = rows(laptop)
      reach = reach(one, laptop)
      registered = registered_at(one, first, laptop)
      assert is_binary(registered)

      lapse!(one, laptop)
      refute for(node <- nodes, do: standing(head_world(node))) == worlds
      assert registered_at(one, first, laptop) == registered

      renew!(one, laptop)

      # A renewal is not a new claim: the tenant has had the device since then.
      assert registered_at(one, first, laptop) == registered

      # The same addresses, names and paths, to it and from it, on every node.
      assert for(node <- nodes, do: standing(head_world(node))) == worlds
      assert addresses(one, laptop) == mine
      assert reach(one, laptop) == reach

      # Each path is the row it was, with the expiry of its own it had: the
      # operator's still has none, and the others still end within the hour.
      assert rows(laptop) == rows
      assert %ReachGrant{expires_at: nil, status: :active} = Repo.get!(ReachGrant, paths.operator)
      assert %ReachGrant{expires_at: %DateTime{}} = Repo.get!(ReachGrant, paths.web)

      # And the device is told the same, but for when its claim now lapses.
      renewed = config(laptop, first)
      place = &Map.delete(&1, "expires_at")
      assert Enum.map(renewed["grants"], place) == Enum.map(config["grants"], place)
      assert Map.drop(renewed, ["grants", "revision"]) == Map.drop(config, ["grants", "revision"])
      assert [at, at] = Enum.map(renewed["grants"], & &1["expires_at"])
      assert at == node(one, laptop)["claim_expires_at"]
    end

    test "is not let back by a path of its own running out and being granted again", ctx do
      %{one: one, laptop: laptop} = ctx
      lapse!(one, laptop)

      # A new path to the device, and from it, while it is lapsed.
      own = service!(one.credential, hd(one.networks), laptop.id, 4000)
      reach!(one, %{node_id: one.server, service_id: own, expires_at: in_an_hour()})
      run_jobs()

      refute names?(head_world(one.server), addresses(one, laptop))
      assert head_world(laptop)["filters"] == []
    end
  end

  describe "the sweep" do
    test "records a lapse when the clock passes the expiry, once", ctx do
      %{one: one} = ctx
      laptop = soon_due!(one)
      mine = addresses(one, laptop)
      claimed_at = claim(one, laptop).claimed_at

      # Not yet due by the clock it is asked at.
      assert {:ok, %{lapsed: 0}} = ClaimExpirySweeper.sweep(claimed_at)
      assert said(laptop, "claim_lapsed") == 0

      Process.sleep(1_100)
      assert {:ok, %{lapsed: 1}} = ClaimExpirySweeper.sweep()
      assert %{lapsed_at: %DateTime{}, ended_at: nil} = claim(one, laptop)
      assert said(laptop, "claim_lapsed") == 1

      # The sweep is what has the documents rendered again.
      run_jobs()
      assert head_world(laptop)["addresses"] == []
      refute names?(head_world(one.server), mine)
      refute names?(head_world(ctx.gateway), mine)

      assert {:ok, %{lapsed: 0}} = ClaimExpirySweeper.sweep()
      assert said(laptop, "claim_lapsed") == 1
    end

    # The app's clock may run ahead of the database's, which is the one a
    # render is judged by. The lapse it records must still be one to the
    # render that follows, because no later sweep looks at the claim again.
    test "by a clock ahead of the renderer's still takes the device out", ctx do
      %{one: one} = ctx
      laptop = join!(one, %{label: "laptop", claim_expires_in: 180 * @day})
      run_jobs()
      mine = addresses(one, laptop)

      later = DateTime.add(DateTime.utc_now(), 300, :second)
      set(one, laptop, %{expires_at: DateTime.to_iso8601(later), shorten: true})
      run_jobs()
      assert Enum.sort(head_world(laptop)["addresses"]) == Enum.sort(mine)

      assert {:ok, %{lapsed: 1}} = ClaimExpirySweeper.sweep(DateTime.add(later, 1, :second))
      run_jobs()

      assert head_world(laptop)["addresses"] == []
      refute names?(head_world(one.server), mine)
      assert %{"claim_lapsed" => true} = node(one, laptop)

      assert {401, %{"error" => "claim_expired"}} =
               as_device(laptop, hd(one.networks), :get, "/overlay/self/config")

      # And nothing is left for a later sweep to find.
      assert {:ok, %{lapsed: 0}} = ClaimExpirySweeper.sweep(DateTime.add(later, 600, :second))

      # A renewal clears the record, and the device is back.
      renew!(one, laptop)
      assert Enum.sort(head_world(laptop)["addresses"]) == Enum.sort(mine)
    end

    test "goes on past the first batch while there is more due", ctx do
      %{one: one} = ctx
      laptops = for _n <- 1..3, do: join!(one, %{label: "laptop", claim_expires_in: 180 * @day})
      for laptop <- laptops, do: set(one, laptop, %{expires_at: @past, shorten: true})

      assert {:ok, %{lapsed: 3}} = ClaimExpirySweeper.sweep(DateTime.utc_now(), 1)
      for laptop <- laptops, do: assert(said(laptop, "claim_lapsed") == 1)
    end

    test "reads the database's clock when it is not given one" do
      at = ClaimExpiry.clock()
      assert %DateTime{} = at
      assert abs(DateTime.diff(at, DateTime.utc_now())) < 60
    end

    test "run as the job it is scheduled as", ctx do
      laptop = soon_due!(ctx.one)
      Process.sleep(1_100)

      assert :ok = perform_job(ClaimExpirySweeper, %{})
      assert said(laptop, "claim_lapsed") == 1
    end

    test "leaves a claim that was renewed, ended or already recorded", ctx do
      %{one: one} = ctx
      renewed = join!(one, %{label: "renewed", claim_expires_in: @day})
      ended = join!(one, %{label: "ended", claim_expires_in: @day})
      lapsed = join!(one, %{label: "lapsed", claim_expires_in: @day})

      lapse!(one, lapsed)
      assert {:ok, %{lapsed: 1}} = ClaimExpirySweeper.sweep()
      renew!(one, renewed, in_days(400))
      call!(one.credential, :delete, "/nodes/#{ended.id}", 200, %{reason: "sold"})
      run_jobs()

      # A year on, the first two are not due and the third is recorded.
      later = DateTime.add(DateTime.utc_now(), 365 * @day)
      assert {:ok, %{lapsed: 0}} = ClaimExpirySweeper.sweep(later)
      assert {said(renewed, "claim_lapsed"), said(ended, "claim_lapsed")} == {0, 0}
      assert said(lapsed, "claim_lapsed") == 1
    end
  end

  describe "a lapse at its deadline" do
    # The jobs waiting to record a lapse, as `{claim, deadline}`.
    defp lapse_jobs do
      for %Oban.Job{args: args, scheduled_at: at} <- all_enqueued(worker: ClaimLapseWorker) do
        {:ok, deadline, 0} = DateTime.from_iso8601(args["expires_at"])
        assert DateTime.compare(at, deadline) == :eq
        {args["claim_id"], deadline}
      end
      |> Enum.sort()
    end

    # The job for the claim as it stands, as the queue would run it.
    defp lapse_job(tenant, laptop) do
      %{id: id, expires_at: at} = claim(tenant, laptop)
      %{claim_id: id, expires_at: DateTime.to_iso8601(at)}
    end

    defp in_seconds(seconds),
      do: DateTime.utc_now() |> DateTime.add(seconds, :second) |> DateTime.to_iso8601()

    # Every statement `fun` sends to the database, in order.
    defp sent(fun) do
      test = self()
      handler = {__MODULE__, :sent, System.unique_integer([:positive])}

      :telemetry.attach(
        handler,
        [:sixnet, :repo, :query],
        fn _event, _measurements, %{query: query}, _config ->
          if self() == test, do: send(test, {handler, query})
        end,
        nil
      )

      result = fun.()
      :telemetry.detach(handler)
      {result, drained(handler, [])}
    end

    test "is given a job when a claim is made or attached with one that near, and none further off",
         %{one: one} do
      far = join!(one, %{label: "far", claim_expires_in: 180 * @day})
      assert lapse_jobs() == []

      near = join!(one, %{label: "near", claim_expires_in: 30})
      %{id: id, expires_at: at} = claim(one, near)
      assert lapse_jobs() == [{id, at}]

      two = tenant!("https://two.example")
      attach!(two, far, hd(one.networks), %{label: "work", claim_expires_in: 40})
      %{id: attached, expires_at: then} = claim(two, far)
      assert lapse_jobs() == Enum.sort([{id, at}, {attached, then}])
      assert is_nil(claim(one, far).lapsed_at)
    end

    test "is given a job when a claim is moved to one that near or already past, once", %{
      one: one
    } do
      laptop = join!(one, %{label: "laptop", claim_expires_in: 180 * @day})
      id = claim(one, laptop).id

      # Further off than the sweep looks ahead: none.
      set(one, laptop, %{expires_at: in_seconds(ClaimLapseWorker.ahead() + 60), shorten: true})
      assert lapse_jobs() == []

      set(one, laptop, %{expires_at: in_seconds(50), shorten: true})
      near = claim(one, laptop).expires_at
      assert lapse_jobs() == [{id, near}]

      # Set to the same again, and found by a pass, and by another: still one.
      set(one, laptop, %{expires_at: DateTime.to_iso8601(near), shorten: true})
      assert {:ok, %{scheduled: 0}} = ClaimLapseWorker.look_ahead()
      assert {:ok, %{scheduled: 0}} = ClaimLapseWorker.look_ahead()
      assert lapse_jobs() == [{id, near}]

      # Moved, it has a job for each deadline. The first will find it moved.
      set(one, laptop, %{expires_at: @past, shorten: true})
      past = claim(one, laptop).expires_at
      assert lapse_jobs() == Enum.sort([{id, near}, {id, past}])
    end

    test "is given a job by the pass before it, and by no pass earlier", %{one: one} do
      laptops = for n <- 1..3, do: join!(one, %{label: "laptop #{n}", claim_expires_in: @day})
      # Two of them fall due at the same instant.
      [_first, %{id: second, expires_at: shared}, %{id: third}] =
        for l <- laptops, do: claim(one, l)

      Repo.update_all(from(c in NodeClaim, where: c.id == ^third), set: [expires_at: shared])
      claims = for laptop <- laptops, do: claim(one, laptop)

      assert [_one, %{id: ^second, expires_at: ^shared}, %{id: ^third, expires_at: ^shared}] =
               claims

      assert lapse_jobs() == []
      first = claims |> Enum.map(& &1.expires_at) |> Enum.min(DateTime)
      last = claims |> Enum.map(& &1.expires_at) |> Enum.max(DateTime)

      # A pass a second too early for the first of them sees none.
      early = DateTime.add(first, -ClaimLapseWorker.ahead() - 1, :second)
      assert {:ok, %{scheduled: 0}} = ClaimLapseWorker.look_ahead(early)

      # The pass in the minute before the last sees all three, one at a time
      # here, and each has its job for its own deadline. A second pass adds
      # none.
      before = DateTime.add(last, -ClaimLapseWorker.ahead(), :second)
      assert DateTime.diff(first, before, :second) > 1
      assert {:ok, %{scheduled: 3}} = ClaimLapseWorker.look_ahead(before, 1)
      assert lapse_jobs() == Enum.sort(for claim <- claims, do: {claim.id, claim.expires_at})

      # A second pass adds none, and costs what it reads: the claims, one at
      # a time and once more to find no fourth, and the job each has.
      {again, statements} = sent(fn -> ClaimLapseWorker.look_ahead(before, 1) end)
      assert {:ok, %{scheduled: 0}} = again
      assert Enum.count(statements, &(&1 =~ ~s(FROM "node_claims"))) == 4
      assert Enum.count(statements, &(&1 =~ ~s(FROM "oban_jobs"))) == 3
      assert length(statements) == 7

      # One of the three jobs is lost. The pass reads the same and gives the
      # one claim its job again.
      [lost | _] = all_enqueued(worker: ClaimLapseWorker)
      Repo.delete!(lost)
      assert {:ok, %{scheduled: 1}} = ClaimLapseWorker.look_ahead(before, 1)
      assert lapse_jobs() == Enum.sort(for claim <- claims, do: {claim.id, claim.expires_at})

      # A job that is done does not stand for one: the claim is given another.
      [done | _] = all_enqueued(worker: ClaimLapseWorker)
      Repo.update_all(from(j in Oban.Job, where: j.id == ^done.id), set: [state: "completed"])
      assert {:ok, %{scheduled: 1}} = ClaimLapseWorker.look_ahead(before, 1)
      assert lapse_jobs() == Enum.sort(for claim <- claims, do: {claim.id, claim.expires_at})

      # Nor is a job for a deadline the claim has moved from the claim's job.
      # Moved in the row, as by a writer that scheduled nothing.
      [%{id: moved} | _] = claims
      sooner = DateTime.add(first, -1, :second)
      Repo.update_all(from(c in NodeClaim, where: c.id == ^moved), set: [expires_at: sooner])
      assert {:ok, %{scheduled: 1}} = ClaimLapseWorker.look_ahead(before, 1)
      assert {moved, sooner} in lapse_jobs() and {moved, first} in lapse_jobs()
      assert length(lapse_jobs()) == 4

      # A pass after a deadline leaves that claim to the sweep.
      assert {:ok, %{scheduled: 0}} = ClaimLapseWorker.look_ahead(DateTime.add(last, 1, :second))
      for laptop <- laptops, do: assert(said(laptop, "claim_lapsed") == 0)
    end

    test "is given no job by a pass that finds a thousand due sooner, and is recorded by the sweep",
         %{one: one} do
      laptop = join!(one, %{label: "laptop", claim_expires_in: @day})
      Repo.delete_all(Oban.Job)
      assert ClaimLapseWorker.most() == 1_000

      # The pass is one of half a minute ago, so that what it looked ahead to
      # is due by now. This claim fell due five seconds ago.
      now = DateTime.utc_now()
      pass = DateTime.add(now, -30, :second)
      last = DateTime.add(now, -5, :second)
      %{id: id} = mine = claim(one, laptop)
      Repo.update_all(from(c in NodeClaim, where: c.id == ^id), set: [expires_at: last])

      # A thousand more fall due before it, as rows: the device as a thousand
      # other tenants would each have claimed it. The last of them is due at
      # the same instant as this one and comes before it by its id.
      stamp = %{inserted_at: now, updated_at: now}

      tenants =
        for n <- 1..1_000 do
          Map.merge(stamp, %{
            id: Ecto.UUID.generate(),
            name: "tenant #{n} of #{id}",
            secret_hash: <<0>>
          })
        end

      assert {1_000, nil} = Repo.insert_all(Sixnet.Tenants.Tenant, tenants)

      sooner =
        for {tenant, n} <- Enum.with_index(tenants, 1) do
          Map.merge(stamp, %{
            id:
              if(n == 1_000,
                do: "00000000-0000-0000-0000-000000000000",
                else: Ecto.UUID.generate()
              ),
            node_id: mine.node_id,
            tenant_id: tenant.id,
            user_id: mine.user_id,
            name: "laptop",
            claimed_at: mine.claimed_at,
            expires_at: if(n == 1_000, do: last, else: DateTime.add(last, -n, :millisecond))
          })
        end

      assert {1_000, nil} = Repo.insert_all(NodeClaim, sooner)

      assert {:ok, %{scheduled: 1_000}} = ClaimLapseWorker.look_ahead(pass)
      scheduled = for {claim, _deadline} <- lapse_jobs(), do: claim
      assert length(scheduled) == 1_000
      assert Enum.sort(scheduled) == Enum.sort(for c <- sooner, do: c.id)
      refute id in scheduled

      # A pass again gives it none either: the thousand before it are the
      # thousand the pass reads, their jobs waiting or not, and however many
      # at a time.
      assert {:ok, %{scheduled: 0}} = ClaimLapseWorker.look_ahead(pass, 300)
      refute id in for({claim, _deadline} <- lapse_jobs(), do: claim)

      # The rows go the way they came, and the sweep finds the one claim due.
      Repo.delete_all(from(c in NodeClaim, where: c.id in ^for(c <- sooner, do: c.id)))
      assert said(laptop, "claim_lapsed") == 0
      assert {:ok, %{lapsed: 1}} = ClaimExpirySweeper.sweep()
      assert %{lapsed_at: %DateTime{}} = claim(one, laptop)
      assert said(laptop, "claim_lapsed") == 1
    end

    test "is looked ahead for by the sweeper's job", %{one: one} do
      laptop = join!(one, %{label: "laptop", claim_expires_in: 180 * @day})
      Repo.delete_all(Oban.Job)

      # Set in the row, as a deadline the last pass did not see would be.
      at = DateTime.add(DateTime.utc_now(), 50, :second)
      id = claim(one, laptop).id
      Repo.update_all(from(c in NodeClaim, where: c.id == ^id), set: [expires_at: at])

      assert :ok = perform_job(ClaimExpirySweeper, %{})
      assert [{^id, deadline}] = lapse_jobs()
      assert DateTime.compare(deadline, at) == :eq
    end

    test "is looked ahead for before the pass records what is due", %{one: one} do
      [due, coming] =
        for n <- 1..2, do: join!(one, %{label: "laptop #{n}", claim_expires_in: @day})

      Repo.delete_all(Oban.Job)

      for {laptop, seconds} <- [{due, -5}, {coming, 50}] do
        at = DateTime.add(DateTime.utc_now(), seconds, :second)
        id = claim(one, laptop).id
        Repo.update_all(from(c in NodeClaim, where: c.id == ^id), set: [expires_at: at])
      end

      {:ok, statements} = sent(fn -> perform_job(ClaimExpirySweeper, %{}) end)
      assert %{lapsed_at: %DateTime{}} = claim(one, due)
      assert %{lapsed_at: nil, id: id} = claim(one, coming)
      assert [{^id, _deadline}] = lapse_jobs()

      scheduled = Enum.find_index(statements, &(&1 =~ ~s(INSERT INTO "public"."oban_jobs")))
      recorded = Enum.find_index(statements, &(&1 =~ ~s(INSERT INTO "node_events")))
      assert is_integer(scheduled) and is_integer(recorded)
      assert scheduled < recorded
    end

    test "is recorded by its job once the deadline has passed, and only once", ctx do
      %{one: one} = ctx
      laptop = soon_due!(one)
      mine = addresses(one, laptop)
      job = lapse_job(one, laptop)
      assert lapse_jobs() == [{job.claim_id, claim(one, laptop).expires_at}]

      Process.sleep(1_100)
      assert :ok = perform_job(ClaimLapseWorker, job)
      assert %{lapsed_at: %DateTime{}, ended_at: nil} = claim(one, laptop)
      assert said(laptop, "claim_lapsed") == 1

      # The job is what has the documents rendered again.
      run_jobs()
      assert head_world(laptop)["addresses"] == []
      refute names?(head_world(one.server), mine)

      # Run again, and found by the sweep: nothing more is said.
      assert :ok = perform_job(ClaimLapseWorker, job)
      assert {:ok, %{lapsed: 0}} = ClaimExpirySweeper.sweep()
      assert said(laptop, "claim_lapsed") == 1
    end

    test "waits when its job is released before the database's clock is there, and is left to the sweep the fifth time",
         %{one: one} do
      laptop = join!(one, %{label: "laptop", claim_expires_in: 180 * @day})
      set(one, laptop, %{expires_at: in_seconds(40), shorten: true})
      job = lapse_job(one, laptop)
      assert ClaimLapseWorker.tries() == 5

      for attempt <- 1..4 do
        log =
          capture_log(fn ->
            # For what is left of the forty seconds, by the database's clock.
            assert {:snooze, seconds} = perform_job(ClaimLapseWorker, job, attempt: attempt)
            assert seconds in 20..40
          end)

        refute log =~ "left to the sweep"
      end

      log = capture_log(fn -> assert :ok = perform_job(ClaimLapseWorker, job, attempt: 5) end)
      assert log =~ "left to the sweep"
      assert log =~ job.claim_id

      # Nothing was written, and the sweep finds it when it is due.
      assert said(laptop, "claim_lapsed") == 0
      assert is_nil(claim(one, laptop).lapsed_at)
      due = DateTime.add(claim(one, laptop).expires_at, 1, :second)
      assert {:ok, %{lapsed: 1}} = ClaimExpirySweeper.sweep(due)
    end

    test "writes nothing by a job for a deadline that was renewed, moved or ended", %{one: one} do
      renewed = join!(one, %{label: "renewed", claim_expires_in: 180 * @day})
      moved = join!(one, %{label: "moved", claim_expires_in: 180 * @day})
      ended = join!(one, %{label: "ended", claim_expires_in: 180 * @day})
      laptops = [renewed, moved, ended]
      for laptop <- laptops, do: set(one, laptop, %{expires_at: in_seconds(1), shorten: true})
      jobs = for laptop <- laptops, do: lapse_job(one, laptop)
      ended_claim = claim(one, ended).id

      renew!(one, renewed, in_days(400))
      set(one, moved, %{expires_at: in_seconds(60)})
      call!(one.credential, :delete, "/nodes/#{ended.id}", 200, %{reason: "sold"})
      run_jobs()
      Process.sleep(1_100)

      events = fn -> for laptop <- laptops, do: kinds(laptop) end
      before = events.()

      log =
        capture_log(fn ->
          for job <- jobs, do: assert(:ok = perform_job(ClaimLapseWorker, job))
        end)

      refute log =~ "claim lapse"
      assert events.() == before
      for laptop <- laptops, do: assert(said(laptop, "claim_lapsed") == 0)
      assert is_nil(claim(one, renewed).lapsed_at)
      assert is_nil(claim(one, moved).lapsed_at)
      assert %{id: ^ended_claim, ended_at: %DateTime{}, lapsed_at: nil} = claim(one, ended)

      # A job for a claim there is none of writes nothing either.
      gone = %{claim_id: UUIDv7.generate(), expires_at: in_seconds(-1)}
      assert :ok = perform_job(ClaimLapseWorker, gone)
    end
  end

  describe "setting the expiry" do
    setup ctx do
      %{laptop: join!(ctx.one, %{label: "laptop", claim_expires_in: 30 * @day})}
    end

    test "again with the same time changes nothing", ctx do
      %{one: one, laptop: laptop} = ctx
      at = in_days(180)

      assert %{"id" => id, "claim_expires_at" => held, "claim_lapsed" => false} =
               set(one, laptop, %{expires_at: at})

      assert id == laptop.id
      events = kinds(laptop)
      assert said(laptop, "claim_expiry_set") == 1

      assert %{"claim_expires_at" => ^held} = set(one, laptop, %{expires_at: at})
      # However the same instant is written.
      assert %{"claim_expires_at" => ^held} = set(one, laptop, %{expires_at: held})
      run_jobs()
      assert kinds(laptop) == events
    end

    test "to an earlier time is not taken unless the tenant says it means it", ctx do
      %{one: one, laptop: laptop} = ctx
      %{"claim_expires_at" => held} = node(one, laptop)
      events = kinds(laptop)

      # A late repeat of an old renewal, and a time that has passed.
      for earlier <- [in_days(7), @past] do
        assert %{"claim_expires_at" => ^held, "claim_lapsed" => false} =
                 set(one, laptop, %{expires_at: earlier})
      end

      assert kinds(laptop) == events

      assert %{"claim_expires_at" => sooner} =
               set(one, laptop, %{expires_at: in_days(7), shorten: true})

      assert_in_delta seconds_from_now(sooner), 7 * @day, 60
      assert said(laptop, "claim_expiry_set") == 1
    end

    test "to never, and back to a time only when meant", ctx do
      %{one: one, laptop: laptop} = ctx

      assert %{"claim_expires_at" => nil, "claim_lapsed" => false} =
               set(one, laptop, %{expires_at: nil})

      # Never is the latest there is.
      assert %{"claim_expires_at" => nil} = set(one, laptop, %{expires_at: in_days(180)})
      assert said(laptop, "claim_expiry_set") == 1

      assert %{"claim_expires_at" => at} =
               set(one, laptop, %{expires_at: in_days(180), shorten: true})

      assert_in_delta seconds_from_now(at), 180 * @day, 60
    end

    test "only if it has none gives a first expiry, and never replaces one", ctx do
      %{one: one, laptop: laptop} = ctx
      %{"claim_expires_at" => held} = node(one, laptop)

      # It has one: an earlier time, a later one and a passed one all leave it.
      for at <- [in_days(30), in_days(400), @past] do
        assert %{"claim_expires_at" => ^held, "claim_lapsed" => false} =
                 set(one, laptop, %{expires_at: at, if_none: true, shorten: true})
      end

      assert said(laptop, "claim_expiry_set") == 0

      # It has none: the time is taken, without `shorten`, and once.
      set(one, laptop, %{expires_at: nil})
      first = in_days(90)

      assert %{"claim_expires_at" => taken} =
               set(one, laptop, %{expires_at: first, if_none: true})

      assert_in_delta seconds_from_now(taken), 90 * @day, 60

      # A renewal since is not replaced by the first one arriving late.
      %{"claim_expires_at" => renewed} = set(one, laptop, %{expires_at: in_days(180)})

      assert %{"claim_expires_at" => ^renewed} =
               set(one, laptop, %{expires_at: first, if_none: true})

      # A first expiry that has already passed lapses the claim at once.
      set(one, laptop, %{expires_at: nil})

      assert %{"claim_expires_at" => @past, "claim_lapsed" => true} =
               set(one, laptop, %{expires_at: @past, if_none: true})

      run_jobs()
      assert head_world(laptop)["addresses"] == []

      assert %{"error" => "invalid"} =
               set(one, laptop, %{expires_at: in_days(1), if_none: "yes"}, 422)
    end

    test "to a time that has passed lapses it from then, and the sweep records it", ctx do
      %{one: one, laptop: laptop} = ctx
      mine = addresses(one, laptop)

      assert %{"claim_lapsed" => true, "claim_expires_at" => @past} =
               set(one, laptop, %{expires_at: @past, shorten: true})

      # Refused at once, before any job has run or the sweep has come round.
      assert {401, %{"error" => "claim_expired"}} =
               as_device(laptop, hd(one.networks), :get, "/overlay/self/config")

      assert %{lapsed_at: nil} = claim(one, laptop)
      run_jobs()
      assert head_world(laptop)["addresses"] == []
      refute names?(head_world(one.server), mine)

      assert {:ok, %{lapsed: 1}} = ClaimExpirySweeper.sweep()
      assert %{lapsed_at: %DateTime{}} = claim(one, laptop)

      # Never renews it as a later time does, and the recorded lapse is gone.
      assert %{"claim_lapsed" => false} = set(one, laptop, %{expires_at: nil})
      run_jobs()
      assert %{lapsed_at: nil, expires_at: nil} = claim(one, laptop)
      assert Enum.sort(head_world(laptop)["addresses"]) == Enum.sort(mine)
    end

    test "is refused without a time, and for a device that is not a person's", ctx do
      %{one: one, laptop: laptop} = ctx
      events = kinds(laptop)

      for bad <- [%{}, %{expires_at: "soon"}, %{expires_at: 180}, %{shorten: true}] do
        assert %{"error" => "invalid"} = set(one, laptop, bad, 422)
      end

      assert %{"error" => "not_a_persons_device"} =
               set(one, %{id: one.server}, %{expires_at: in_days(1), shorten: true}, 409)

      assert %{"error" => "not_found"} =
               set(one, %{id: UUIDv7.generate()}, %{expires_at: in_days(1)}, 404)

      assert kinds(laptop) == events
    end
  end

  describe "a device two tenants have" do
    setup ctx do
      two = tenant!("https://two.example")
      laptop = join!(ctx.one, %{label: "laptop", claim_expires_in: 180 * @day})
      attach!(two, laptop, hd(ctx.one.networks), %{label: "work", claim_expires_in: 90 * @day})

      for tenant <- [ctx.one, two] do
        reach!(tenant, %{node_id: laptop.id, service_id: tenant.web, expires_at: in_an_hour()})
      end

      run_jobs()
      %{two: two, laptop: laptop}
    end

    defp open?(tenant, laptop),
      do: allowed?(tenant, hd(tenant.networks), laptop.id, tenant.server, 8080)

    test "always has a list of the tenant's places in a config it reads, and never an empty one",
         ctx do
      %{one: one, two: two, laptop: laptop} = ctx
      three = tenant!("https://three.example")

      # Every config the tenant can read: the newest and each numbered one.
      places = fn tenant ->
        for {200, %{"config" => %{"rendered" => rendered}}} <- readable(tenant, laptop) do
          assert [_place | _rest] = rendered["grants"]
          length(rendered["grants"])
        end
      end

      steps = [
        fn -> lapse!(two, laptop) end,
        fn -> lapse!(one, laptop) end,
        fn -> renew!(two, laptop) end,
        fn -> renew!(one, laptop) end,
        fn -> attach!(three, laptop, hd(one.networks), %{label: "work"}) end
      ]

      for step <- [fn -> :ok end | steps] do
        step.()
        for tenant <- [one, two], do: assert(places.(tenant) != [])
      end

      assert places.(three) != []
    end

    for {lapsed, other} <- [{:one, :two}, {:two, :one}] do
      test "is out of #{lapsed}'s networks when its claim lapses, and not #{other}'s", ctx do
        lapsed = Map.fetch!(ctx, unquote(lapsed))
        other = Map.fetch!(ctx, unquote(other))
        %{laptop: laptop} = ctx
        [theirs, kept] = [addresses(lapsed, laptop), addresses(other, laptop)]
        before = standing(head_world(other.server))
        seen = node(other, laptop)
        rows = rows(laptop)

        lapse!(lapsed, laptop)

        # The other tenant's side is what it was: its server's World to the
        # byte, its path, its addresses and what it reads of the device.
        assert standing(head_world(other.server)) == before
        assert open?(other, laptop)
        assert addresses(other, laptop) == kept
        assert node(other, laptop) == seen
        assert rows(laptop) == rows

        # The device has the other's addresses and paths, and none of these.
        world = head_world(laptop)
        assert Enum.sort(world["addresses"]) == Enum.sort(kept)
        refute names?(world, theirs)
        refute names?(head_world(lapsed.server), theirs)
        refute open?(lapsed, laptop)

        # It is admitted from the other's addresses and refused from these.
        assert {401, %{"error" => "claim_expired"}} =
                 as_device(laptop, hd(lapsed.networks), :get, "/overlay/self/config")

        config = config(laptop, hd(other.networks))
        assert Enum.map(config["grants"], & &1["address"]) |> Enum.sort() == Enum.sort(kept)

        # Its home is a network it is still in, and it is told which it lapsed in.
        assert config["gateway"]["address"] == address!(hd(other.networks), ctx.gateway)

        assert Enum.map(config["lapsed"], & &1["org_id"]) |> Enum.sort() ==
                 Enum.sort(lapsed.networks)

        assert Enum.all?(config["lapsed"], &(&1["expired_at"] == @past))

        renew!(lapsed, laptop)
        assert Enum.sort(head_world(laptop)["addresses"]) == Enum.sort(theirs ++ kept)
        assert open?(lapsed, laptop)
        assert standing(head_world(other.server)) == before
        refute Map.has_key?(config(laptop, hd(lapsed.networks)), "lapsed")
      end
    end

    # Whatever names a tenant to somebody who is not it: its networks by id
    # and by slug, its claims, itself.
    defp marks(tenant) do
      networks =
        for network <- tenant.networks do
          %{"slug" => slug} = call!(tenant.credential, :get, "/networks/#{network}", 200)
          [network, slug]
        end

      claims = Repo.all(from(c in NodeClaim, where: c.tenant_id == ^tenant.id, select: c.id))
      List.flatten([networks, claims, tenant.id, tenant.person, tenant.origin])
    end

    defp revisions(tenant, laptop) do
      path = "/networks/#{hd(tenant.networks)}/nodes/#{laptop.id}/world"
      %{"world" => %{"revision" => latest}} = current = call!(tenant.credential, :get, path, 200)

      numbered =
        for revision <- 1..latest,
            conn = call(tenant.credential, :get, path <> "?revision=#{revision}"),
            conn.status == 200,
            do: Jason.decode!(conn.resp_body)

      [current | numbered]
    end

    # A claim records how many Worlds and configs the device had stored when
    # it was made, in its event and on its row. That count is the first
    # tenant's activity, so it is nobody's to read: not the second's at its
    # own claim, nor the first's of the second's.
    test "tells neither tenant what a claim counted stored, in any answer", ctx do
      %{one: one, two: two, laptop: laptop} = ctx

      assert [{nil, nil}, {world, config}] =
               Repo.all(
                 from(claim in NodeClaim,
                   where: claim.node_id == ^laptop.id,
                   order_by: claim.claimed_at,
                   select: {claim.stored_world, claim.stored_config}
                 )
               )

      assert world > 0 and config > 0

      assert [%{"stored" => %{"world" => ^world, "config" => ^config}}] =
               Repo.all(
                 from(event in NodeEvent,
                   where: event.node_id == ^laptop.id and event.kind == "claimed",
                   where: fragment("? \\? 'stored'", event.payload),
                   select: event.payload
                 )
               )

      # A third claim's own answer to the device, and to the tenant that minted it.
      three = tenant!("https://three.example")
      minted = mint!(three, %{label: "third", claim_expires_in: 30 * @day})
      material = Map.take(minted, ~w(enrollment_id nonce))

      assert {200, attached} =
               as_device(laptop, hd(one.networks), :post, "/overlay/enroll/attach", material)

      run_jobs()

      answers =
        for tenant <- [one, two, three],
            network <- tenant.networks,
            path <- [
              "/nodes/#{laptop.id}",
              "/networks/#{network}",
              "/networks/#{network}/nodes",
              "/networks/#{network}/nodes/#{laptop.id}",
              "/networks/#{network}/nodes/#{laptop.id}/world",
              "/networks/#{network}/nodes/#{laptop.id}/world?revision=1",
              "/networks/#{network}/map",
              "/networks/#{network}/health",
              "/networks/#{network}/timeline?limit=200",
              "/networks/#{network}/timeline?limit=200&node_id=#{laptop.id}",
              "/events?after=0&limit=500"
            ] do
          {path, tenant.credential |> call(:get, path) |> response(200)}
        end

      enrollment = "/enrollments/#{minted["enrollment_id"]}"

      answers =
        [
          {"the attach", Jason.encode!(attached)},
          {"the mint", Jason.encode!(minted)},
          {enrollment, three.credential |> call(:get, enrollment) |> response(200)}
          | answers
        ]

      for {path, text} <- answers do
        refute text =~ "stored", "#{path} has a key or a word of what was stored"
      end

      # The timeline tells the claim, and of it only this.
      timeline = "/networks/#{hd(two.networks)}/timeline?limit=200&node_id=#{laptop.id}"
      %{"events" => events} = call!(two.credential, :get, timeline, 200)
      assert [claimed] = Enum.filter(events, &(&1["type"] == "claimed"))

      assert claimed |> Map.keys() |> Enum.sort() ==
               ~w(actor at causation_id correlation_id event_id ledger subject type)
    end

    for {lapsed, other} <- [{:one, :two}, {:two, :one}] do
      test "that lapses with #{lapsed} tells #{other} nothing of it, in any document or list",
           ctx do
        lapsed = Map.fetch!(ctx, unquote(lapsed))
        other = Map.fetch!(ctx, unquote(other))
        %{laptop: laptop} = ctx
        feed = fn -> call!(other.credential, :get, "/events?after=0&limit=500", 200)["events"] end
        heard = feed.()

        lapse!(lapsed, laptop)
        assert {:ok, %{lapsed: 1}} = ClaimExpirySweeper.sweep()
        run_jobs()
        marks = marks(lapsed)

        # The device is told of it, at an address it still has.
        assert [_ | _] = config(laptop, hd(other.networks))["lapsed"]

        # The other tenant reads the same stored documents, and every earlier
        # one, with no list of where it lapsed, and nothing that names whose.
        documents = revisions(other, laptop)
        assert length(documents) > 2

        for %{"config" => config} = document <- documents do
          if config, do: refute(Map.has_key?(config["rendered"], "lapsed"))
          text = Jason.encode!(document)
          refute text =~ @past
          for mark <- marks, do: refute(text =~ mark, "it names #{mark}")
        end

        # Nor do the device as it reads it, its lists, its timeline or its feed.
        for network <- other.networks,
            path <- [
              "/nodes/#{laptop.id}",
              "/networks/#{network}/nodes",
              "/networks/#{network}/nodes/#{laptop.id}",
              "/networks/#{network}/map",
              "/networks/#{network}/timeline?limit=200",
              "/networks/#{network}/timeline?limit=200&node_id=#{laptop.id}"
            ] do
          text = other.credential |> call(:get, path) |> response(200)
          refute text =~ "claim_lapsed\":true"
          refute text =~ "claim_expiry_set"
          refute text =~ ~s("type":"claim_lapsed")
          refute text =~ @past
          for mark <- marks, do: refute(text =~ mark, "#{path} names #{mark}")
        end

        assert feed.() == heard

        # The tenant whose claim it is reads no list of where it lapsed
        # either. The config that has one has no place of its own in it, and
        # is written only because the other tenant has the device: it reads
        # the last it had a place in, as it would of a device it has alone.
        own = revisions(lapsed, laptop)

        for %{"config" => config} <- own, config do
          refute Map.has_key?(config["rendered"], "lapsed")
          assert [_first, _second] = config["rendered"]["grants"]
        end

        # It is told of the lapse on the node, and in its timeline.
        assert %{"claim_lapsed" => true} = node(lapsed, laptop)

        timeline =
          call!(
            lapsed.credential,
            :get,
            "/networks/#{hd(lapsed.networks)}/timeline?limit=200&node_id=#{laptop.id}",
            200
          )

        assert Jason.encode!(timeline) =~ "claim_lapsed"
      end
    end

    # The second tenant is between gateways, so the device cannot be rendered
    # whole. What it has lost in the first is taken away all the same.
    # What that costs between tenants. The device waits for the second
    # tenant's gateway, and a peer of the first tenant's lapses and is
    # renewed meanwhile. The device loses its rule for the peer and is not
    # given it back until the other tenant's gateway is, though the first
    # tenant is told the path is allowed and the peer's own World has it.
    test "has no rule for one tenant's peer that came back while it waits for the other's gateway, though the path is allowed",
         ctx do
      %{one: one, two: two, laptop: laptop} = ctx
      home = hd(one.networks)
      phone = join!(one, %{label: "phone", claim_expires_in: 180 * @day})
      # A service of the phone's, which its person's other device has a path
      # to for being the same person's.
      service!(one.credential, home, phone.id, 9000)
      run_jobs()

      [its, peers] = [addresses(one, laptop), addresses(one, phone)]
      rule? = fn world, addresses -> Enum.any?(world["filters"], &names?(&1, addresses)) end
      allowed = fn -> check(one, home, laptop.id, phone.id, 9000) end
      held = head_world(laptop)
      assert rule?.(held, peers)
      assert rule?.(head_world(phone), its)
      assert %{"allowed" => true} = allowed.()

      # The second tenant's gateway goes. The device waits, with what it has.
      gateway!(two, :declared)
      assert outcome(laptop) == :awaiting_gateway
      assert head_world(laptop) == held

      # The first tenant's peer lapses, and the device's rule for it goes.
      lapse!(one, phone)
      refute rule?.(head_world(laptop), peers)
      assert %{"allowed" => false, "reason" => "claim_expired"} = allowed.()

      # It is renewed. The path is allowed, and the peer has its rule for the
      # device. The device has none for the peer: it is given nothing new.
      renew!(one, phone)
      assert %{"allowed" => true} = allowed.()
      assert rule?.(head_world(phone), its)
      assert outcome(laptop) == :awaiting_gateway
      refute rule?.(head_world(laptop), peers)

      # And the first tenant reads that of the device, if it looks.
      assert {200, %{"world" => %{"rendered" => shown}}} = world(one, laptop)
      refute rule?.(shown, peers)

      # Until the second tenant's gateway is back.
      gateway!(two, :approved)
      assert outcome(laptop) == :rendered
      assert rule?.(head_world(laptop), peers)
    end

    defp gateway!(tenant, status) do
      Repo.update_all(
        from(service in NodeService,
          where: service.organization_id in ^tenant.networks and service.kind == :gateway
        ),
        set: [status: status]
      )

      for network <- tenant.networks,
          do: {:ok, _jobs} = RenderWorker.enqueue_organization(network)

      run_jobs()
    end

    defp outcome(laptop), do: Repo.get!(RenderMark, laptop.id).outcome

    for {how, leave} <- [
          {"its claim lapses", :lapse},
          {"its networks close", :close},
          {"its tenant removes the device", :remove}
        ] do
      test "leaves the first tenant's networks when #{how}, though the second's wait for a gateway",
           ctx do
        %{one: one, two: two, laptop: laptop} = ctx
        [theirs, kept] = [addresses(one, laptop), addresses(two, laptop)]
        whole = head_world(laptop)
        assert Enum.sort(whole["addresses"]) == Enum.sort(theirs ++ kept)

        # Nothing is lost yet, so nothing is written while it waits.
        gateway!(two, :declared)
        assert outcome(laptop) == :awaiting_gateway
        assert head_world(laptop) == whole

        case unquote(leave) do
          :lapse ->
            lapse!(one, laptop)

          :close ->
            for network <- one.networks,
                do: call!(one.credential, :put, "/networks/#{network}/closure", 200)

            run_jobs()

          :remove ->
            call!(
              one.credential,
              :delete,
              "/networks/#{hd(one.networks)}/nodes/#{laptop.id}",
              200
            )

            run_jobs()
        end

        assert outcome(laptop) == :awaiting_gateway
        world = head_world(laptop)
        assert world["revision"] > whole["revision"]

        # None of the first tenant's: no address, name, record or rule.
        assert Enum.sort(world["addresses"]) == Enum.sort(kept)
        refute names?(world, theirs)
        gone = for network <- one.networks, do: address!(network, ctx.gateway)
        refute names?(world, gone)

        # All of the second's, as it was: the name each of its addresses
        # answers to, its gateway's record and every rule they are an end of.
        assert world["names"] ==
                 for(
                   {address, name} <- Enum.zip(whole["addresses"], whole["names"]),
                   address in kept,
                   do: name
                 )

        assert length(world["names"]) == length(kept)
        stays = kept ++ [address!(hd(two.networks), ctx.gateway)]

        for section <- ~w(dns filters) do
          assert world[section] == Enum.reject(whole[section], &names?(&1, theirs ++ gone)),
                 section

          assert Enum.any?(world[section], &names?(&1, stays)), section
        end

        assert Map.drop(world, ~w(revision addresses names dns filters)) ==
                 Map.drop(whole, ~w(revision addresses names dns filters))

        # Rendered again, the same World is not written twice.
        {:ok, _jobs} = RenderWorker.enqueue([laptop.id])
        run_jobs()
        assert head_world(laptop) == world

        # With its gateway back the second tenant's part is rendered whole.
        gateway!(two, :approved)
        assert outcome(laptop) == :rendered
        assert Enum.sort(head_world(laptop)["addresses"]) == Enum.sort(kept)
        refute names?(head_world(laptop), theirs)
      end
    end

    # An approved relay in the tenant's first network, which the network has
    # selected and the device has the path to: its config then names it.
    defp egress!(tenant, laptop) do
      network = hd(tenant.networks)
      relay = machine_node!(tenant.credential, network)
      service = service!(tenant.credential, network, relay, 8443, "egress")
      actor = Sixnet.Actor.system(:test)
      {:ok, _selected} = EgressSelection.select_service(actor, %{id: network}, service)
      {:ok, _listed} = EgressSelection.set_allowlist(actor, %{id: network}, ["*.example.com"])

      # The tenant API gives no such path: it is drawn for a runtime as it
      # starts. Here the device is given one, as the network's own actor.
      {:ok, _path} =
        ReachGrants.grant(Sixnet.Actor.system(:test, network_id: network), %{
          grantee_node_id: laptop.id,
          service_id: service,
          basis: :org_egress_selection,
          basis_ref: service,
          expires_at: DateTime.add(DateTime.utc_now(), 3600, :second)
        })

      run_jobs()
      relay
    end

    defp world(tenant, laptop, revision \\ nil) do
      path = "/networks/#{hd(tenant.networks)}/nodes/#{laptop.id}/world"

      conn =
        call(
          tenant.credential,
          :get,
          if(revision, do: "#{path}?revision=#{revision}", else: path)
        )

      {conn.status, Jason.decode!(conn.resp_body)}
    end

    # In a test every revision is stored in the one transaction, so they all
    # have its time, and a time that moved would not show. This gives each
    # stored revision of the device a time of its own, by its number, and each
    # of a tenant's rows the time of the stored revision it names, which is
    # the time it was written with.
    #
    # Only a row that does not have that time yet is written. A test is one
    # transaction, in which nothing is vacuumed, so writing every row again on
    # each call leaves a dead copy of each behind: a thousand revisions
    # restamped a hundred times had these statements reading a hundred
    # thousand, and the last of them ran past the fifteen seconds a query
    # gets.
    defp restamp!(laptop, rows? \\ true) do
      for {table, document, offset} <- [
            {"world_revisions", "world", 0},
            {"node_config_revisions", "config", 30}
          ] do
        its = "timestamptz '2026-01-01 00:00:00Z' + make_interval(secs => revision * 60 + $2)"

        Repo.query!(
          "UPDATE #{table} SET at = #{its} WHERE node_id = $1 AND at IS DISTINCT FROM #{its}",
          [Ecto.UUID.dump!(laptop.id), offset]
        )

        rows? &&
          Repo.query!(
            "UPDATE overlay_tenant_revisions AS mine SET at = stored.at FROM #{table} AS stored " <>
              "WHERE mine.node_id = $1 AND mine.document = $2 " <>
              "AND stored.node_id = mine.node_id AND stored.revision = mine.stored_revision " <>
              "AND mine.at IS DISTINCT FROM stored.at",
            [Ecto.UUID.dump!(laptop.id), document]
          )
      end

      :ok
    end

    # All a tenant can read of the device's documents: the newest, and each
    # numbered one up to two past the newest, found or not. Each with the
    # time it was stored, which `restamp!/1` makes its own.
    defp readable(tenant, laptop, opts \\ []) do
      if Keyword.get(opts, :restamp, true), do: restamp!(laptop)

      {200, %{"world" => %{"revision" => worlds}, "config" => %{"revision" => configs}}} =
        current = world(tenant, laptop)

      [current | for(number <- 1..(max(worlds, configs) + 2), do: world(tenant, laptop, number))]
    end

    # How many of each document the device has been given, by every tenant's count.
    defp written(laptop) do
      for schema <- [WorldRevision, NodeConfigRevision] do
        Repo.aggregate(from(row in schema, where: row.node_id == ^laptop.id), :count)
      end
    end

    defp health(tenant),
      do: call!(tenant.credential, :get, "/networks/#{hd(tenant.networks)}/health", 200)

    # Every config the device has so far was stored at this time, and each
    # tenant's own revisions of it with it.
    defp aged!(laptop, at) do
      Repo.update_all(from(row in NodeConfigRevision, where: row.node_id == ^laptop.id),
        set: [at: at]
      )

      Repo.update_all(
        from(row in TenantRevision, where: row.node_id == ^laptop.id and row.document == :config),
        set: [at: at]
      )
    end

    # A lapse is recorded by a job at the claim's deadline, and by the sweep
    # where the job did not. To the other tenant they are one write: its
    # numbers and its times are what they were, whichever recorded it.
    for {recorder, by} <- [{"its job at the deadline", :job}, {"the sweep", :sweep}] do
      test "reads the same to the other tenant, numbers and all, when a lapse is recorded by #{recorder}",
           %{one: one, two: two, laptop: laptop} do
        before = readable(two, laptop)
        soon = DateTime.utc_now() |> DateTime.add(1, :second) |> DateTime.to_iso8601()
        assert %{"claim_lapsed" => false} = set(one, laptop, %{expires_at: soon, shorten: true})
        run_jobs()
        assert readable(two, laptop) == before
        [worlds, configs] = written(laptop)
        Process.sleep(1_100)

        case unquote(by) do
          :job -> assert :ok = perform_job(ClaimLapseWorker, lapse_job(one, laptop))
          :sweep -> assert {:ok, %{lapsed: 1}} = ClaimExpirySweeper.sweep()
        end

        run_jobs()
        assert said(laptop, "claim_lapsed") == 1

        # The device was given new documents, without the lapsed tenant's
        # places.
        assert [world, config] = written(laptop)
        assert world > worlds and config > configs
        assert Enum.sort(head_world(laptop)["addresses"]) == Enum.sort(addresses(two, laptop))

        assert readable(two, laptop) == before
      end
    end

    for {moves, other} <- [{:one, :two}, {:two, :one}] do
      test "reads the same to #{other}, numbers and all, whatever #{moves}'s claim on it does",
           ctx do
        moves = Map.fetch!(ctx, unquote(moves))
        other = Map.fetch!(ctx, unquote(other))
        %{laptop: laptop} = ctx
        [_theirs, relay] = for tenant <- [moves, other], do: egress!(tenant, laptop)

        # A policy in a network of the tenant that moves, and none in the
        # other's. The device's World is written in another shape while any
        # network it is in has one, so the shape follows that tenant's claim.
        policy!(moves)
        home = hd(other.networks)
        %{"slug" => slug} = call!(other.credential, :get, "/networks/#{home}", 200)

        # What the other tenant lets the device reach: one port alone and
        # three next to each other. The first shape lists the four, the second
        # has the three as one range, and the tenant reads the second
        # whichever is stored.
        near = for port <- [8081, 8082], do: service!(other.credential, home, other.server, port)

        for service <- [other.ssh | near],
            do:
              reach!(other, %{node_id: laptop.id, service_id: service, expires_at: in_an_hour()})

        run_jobs()

        # Its own gateway and its own relay, whichever tenant the device is
        # at home with.
        [{200, %{"world" => %{"rendered" => world}, "config" => %{"rendered" => config}}} | _] =
          before = readable(other, laptop)

        assert [[22, 22], [8080, 8082]] in Enum.map(world["filters"], & &1["port_ranges"])
        refute Enum.any?(world["filters"], &Map.has_key?(&1, "ports"))

        assert config["gateway"]["address"] == address!(home, ctx.gateway)
        assert %{"org" => ^slug, "port" => 8443} = config["egress"]
        assert config["egress"]["via"] == address!(home, relay)
        seen = health(other)["stale_config_revisions"]

        steps = [
          lapses: fn -> lapse!(moves, laptop) end,
          renews: fn -> renew!(moves, laptop) end,
          closes: fn ->
            for network <- moves.networks,
                do: call!(moves.credential, :put, "/networks/#{network}/closure", 200)
          end,
          reopens: fn ->
            for network <- moves.networks,
                do: call!(moves.credential, :delete, "/networks/#{network}/closure", 200)
          end,
          releases: fn ->
            path = "/networks/#{hd(moves.networks)}/nodes/#{laptop.id}"
            call!(moves.credential, :delete, path, 200)
          end
        ]

        for {step, take} <- steps do
          [worlds, configs] = written(laptop)
          take.()
          run_jobs()

          # The device was given new documents, so there was something to tell.
          assert [world, config] = written(laptop)
          assert world > worlds or config > configs, "nothing was written when it #{step}"

          assert readable(other, laptop) == before, "it tells when the other #{step}"
          assert health(other)["stale_config_revisions"] == seen, "#{step}"
        end
      end
    end

    # A World in the second shape is read as it is stored: a rule's protocol,
    # and its ranges in the order they were written in. One rule here is a
    # policy's, which names a protocol and three ranges, and one is a path's.
    test "is told each rule a tenant's policy draws whole, its protocol and its ranges in order",
         ctx do
      %{one: one, laptop: laptop} = ctx
      second = List.last(one.networks)

      %{"address" => box} =
        call!(one.credential, :get, "/networks/#{second}/nodes/#{one.other_server}", 200)

      policy = """
      {
        "groups": {"group:eng": ["#{one.handle}"]},
        "hosts": {"box": "#{box}"},
        "acls": [{"action": "accept", "proto": "tcp", "src": ["group:eng"],
                  "dst": ["box:9002-9005", "box:22", "box:9000"]}]
      }
      """

      call!(one.credential, :put, "/networks/#{second}/policy", 200, %{policy: policy})
      run_jobs()

      stored = latest(WorldRevision, laptop).rendered
      assert stored["renderer_version"] == 2
      {200, %{"world" => %{"rendered" => %{"filters" => rules}}}} = world(one, laptop)

      assert %{"protos" => [6], "port_ranges" => [[22, 22], [9000, 9000], [9002, 9005]]} =
               Enum.find(rules, &(&1["dst"] == "#{box}/128"))

      # Every rule it reads is a stored rule, key for key, and in the stored
      # order.
      assert length(rules) > 1
      assert rules == Enum.filter(stored["filters"], &(&1 in rules))
    end

    # A place names its tenant's sign-in address once a second tenant has the
    # device, and no longer when the enrolling tenant has it alone again. The
    # enrolling tenant reads it at each of its places throughout: no key a
    # stored document had is taken away, and none follows the other tenant.
    test "names each tenant's own sign-in address at its places, in every revision", ctx do
      %{one: one, two: two, laptop: laptop} = ctx

      origins = fn tenant ->
        for {200, %{"config" => %{"rendered" => config}}} <- readable(tenant, laptop) do
          {config["origin"], Enum.map(config["grants"], & &1["origin"])}
        end
      end

      assert [_ | _] = read = origins.(one)
      assert Enum.uniq(read) == [{one.origin, [one.origin, one.origin]}]
      assert Enum.uniq(origins.(two)) == [{nil, [two.origin, two.origin]}]

      call!(two.credential, :delete, "/nodes/#{laptop.id}", 200, %{reason: "left"})
      run_jobs()
      refute Enum.any?(config(laptop, hd(one.networks))["grants"], &Map.has_key?(&1, "origin"))
      assert Enum.uniq(origins.(one)) == [{one.origin, [one.origin, one.origin]}]
    end

    test "is numbered for each tenant by its own changes, the other's between them or not", ctx do
      %{one: one, two: two, laptop: laptop} = ctx

      {200, %{"world" => %{"revision" => worlds}, "config" => %{"revision" => configs}} = was} =
        world(two, laptop)

      lapse!(one, laptop)
      renew!(one, laptop)

      # A port of its own on the device, and a path to it: one change to each
      # document, after two of the other tenant's.
      listener = service!(two.credential, hd(two.networks), laptop.id, 9000)
      reach!(two, %{node_id: two.server, service_id: listener, expires_at: in_an_hour()})
      run_jobs()

      assert {200, %{"world" => world, "config" => config}} = world(two, laptop)
      assert world["revision"] == worlds + 1
      assert config["revision"] == configs + 1
      assert Enum.any?(config["rendered"]["services"], &(&1["port"] == 9000))

      # The one before is still the one it was, by the number it had.
      assert {200, %{"config" => %{"rendered" => kept}}} = world(two, laptop, configs)
      assert kept == was["config"]["rendered"]
      assert {404, _not_found} = world(two, laptop, worlds + 2)
    end

    test "is behind on its config to the tenant whose change it has not fetched, and not the other",
         ctx do
      %{one: one, two: two, laptop: laptop} = ctx
      ago = &DateTime.add(DateTime.utc_now(), -&1, :second)

      # Every config so far is two hours old, and the device was seen an hour ago.
      aged!(laptop, ago.(7_200))

      Sixnet.OverlayFixtures.presence_fixture(Repo.get!(Node, laptop.id))

      Repo.update_all(from(row in NodePresence, where: row.node_id == ^laptop.id),
        set: [last_seen_at: ago.(3_600)]
      )

      stale = fn tenant ->
        for entry <- health(tenant)["stale_config_revisions"],
            entry["node_id"] == laptop.id,
            do: entry["latest"]
      end

      assert {stale.(one), stale.(two)} == {[], []}

      # The first tenant's lapse writes a config that tells the device where
      # it lapsed. Neither tenant has a place in it that it did not have, so
      # it is neither's news.
      lapse!(one, laptop)
      assert {stale.(one), stale.(two)} == {[], []}

      # Its renewal gives its places a new expiry, which is its own news.
      renew!(one, laptop)
      {200, %{"config" => %{"revision" => own}}} = world(one, laptop)
      assert {stale.(one), stale.(two)} == {[own], []}

      # A change of the second's own is the second's news, by its own number.
      service!(two.credential, hd(two.networks), laptop.id, 9000)
      run_jobs()
      {200, %{"config" => %{"revision" => own}}} = world(two, laptop)
      assert stale.(two) == [own]
    end

    # A peer that waits for a gateway is not rendered, and what the World it
    # holds has lost is taken out of it all the same: its own places, and
    # every rule that names a device whose claim has lapsed
    # (`Sixnet.Overlay.RenderWorker`, "What a peer has lost is taken away
    # too"). What that costs is last: the device is back before the peer's
    # gateway is, and the peer has no rule for it until then.
    test "is named by no rule of a peer that waits for a gateway, until that gateway is back",
         ctx do
      %{one: one, two: two, laptop: laptop} = ctx
      [theirs, kept] = [addresses(one, laptop), addresses(two, laptop)]
      whole = head_world(one.server)
      waits = fn -> Repo.get!(RenderMark, one.server).outcome end

      # The gateway goes. The way it had to the peer's services is the
      # gateway's, and goes with it; nothing else is lost yet, so nothing
      # else is written while the peer waits.
      gateway!(one, :declared)
      assert waits.() == :awaiting_gateway
      held = head_world(one.server)
      gateway = address!(hd(one.networks), Platform.gateway_node().id) <> "/128"
      assert [_the_gateways] = Enum.filter(whole["filters"], &(&1["src"] == gateway))
      assert held["filters"] == Enum.reject(whole["filters"], &(&1["src"] == gateway))
      assert Map.drop(held, ~w(revision filters)) == Map.drop(whole, ~w(revision filters))
      assert Enum.any?(held["filters"], &names?(&1, theirs))

      # The changes the head is sent that name the peer, since here.
      cursor = Store.tail()

      told = fn ->
        {:ok, changes} = Store.changes_since(cursor)
        for %{node_id: node_id} = change <- changes, node_id == one.server, do: change
      end

      lapse!(one, laptop)

      # The peer's World is the one it held, less every rule the device is
      # an end of, and nothing else.
      world = head_world(one.server)
      assert waits.() == :awaiting_gateway
      assert world["revision"] > held["revision"]

      # The head is told of it by a change that names the peer. One that
      # named only the device would wake the device and not the peer, which
      # would keep the device as a peer by the map it was last sent.
      revision = world["revision"]
      assert [%{kind: "world", world_revision: ^revision}] = told.()
      refute names?(world, theirs)
      assert world["filters"] == Enum.reject(held["filters"], &names?(&1, theirs))
      assert world["filters"] != []
      assert Map.drop(world, ~w(revision filters)) == Map.drop(held, ~w(revision filters))

      # Rendered again, the same World is not written twice, nor the head
      # told twice.
      {:ok, _jobs} = RenderWorker.enqueue([one.server])
      run_jobs()
      assert head_world(one.server) == world
      assert [_one_change] = told.()

      # The device has none of those addresses, and the tenant is told the
      # path is closed.
      assert Enum.sort(head_world(laptop)["addresses"]) == Enum.sort(kept)
      refute open?(one, laptop)

      # The device comes back first. A World that cannot be rendered is given
      # nothing, so the peer is without the rule while it waits.
      renew!(one, laptop)
      assert waits.() == :awaiting_gateway
      assert head_world(one.server) == world

      # Rendered whole once its gateway is back, it has the rule again.
      gateway!(one, :approved)
      assert waits.() == :rendered
      assert standing(head_world(one.server)) == standing(whole)
    end

    # The same for a peer of the other tenant's, which is not narrowed by a
    # lapse it has no rule from.
    test "leaves the World of a waiting peer that has no rule for it as it was", ctx do
      %{one: one, two: two, laptop: laptop} = ctx

      # What it holds once its gateway has gone, which is the World it had
      # less the gateway's own way to its services.
      gateway!(two, :declared)
      held = head_world(two.server)
      cursor = Store.tail()
      lapse!(one, laptop)
      {:ok, _jobs} = RenderWorker.enqueue([two.server])
      run_jobs()

      assert Repo.get!(RenderMark, two.server).outcome == :awaiting_gateway
      assert head_world(two.server) == held
      {:ok, changes} = Store.changes_since(cursor)
      refute Enum.any?(changes, &(&1.node_id == two.server))
    end

    defp latest(schema, laptop) do
      Repo.one!(
        from(row in schema,
          where: row.node_id == ^laptop.id,
          order_by: [desc: row.revision],
          limit: 1
        )
      )
    end

    # The device's newest stored document again with this change to it, as
    # its next revision.
    defp revision!(schema, laptop, change) do
      latest = latest(schema, laptop)
      rendered = latest.rendered |> change.() |> Map.put("revision", latest.revision + 1)

      Repo.insert!(
        struct(schema,
          node_id: laptop.id,
          revision: latest.revision + 1,
          renderer_version: latest.renderer_version,
          rendered: rendered
        )
      )
    end

    # A second device of the first tenant's person that the second tenant
    # has too, with a path in each.
    defp shared!(one, two, label) do
      laptop = join!(one, %{label: label, claim_expires_in: 180 * @day})
      attach!(two, laptop, hd(one.networks), %{label: label, claim_expires_in: 90 * @day})

      for tenant <- [one, two] do
        reach!(tenant, %{node_id: laptop.id, service_id: tenant.web, expires_at: in_an_hour()})
      end

      run_jobs()
      laptop
    end

    # All a tenant can read of a device that says how its own claim on it
    # stands: both documents whole, by every number it has, the node, and
    # the path check.
    defp standing_of(tenant, laptop) do
      [{200, %{"world" => world, "config" => config}} | numbered] = readable(tenant, laptop)

      %{
        world: world,
        config: config,
        numbered: numbered,
        node: node(tenant, laptop),
        check: check(tenant, hd(tenant.networks), laptop.id, tenant.server, 8080)
      }
    end

    # A tenant can lapse and renew its own claim, and close and reopen its own
    # networks, whenever it likes. If what it then read of the device differed
    # by what the other tenant's claim was doing, that would be a question it
    # could ask at will. So the three columns read alike: the other tenant's
    # claim live, lapsed, and no other tenant at all.
    for {reader, other} <- [{:one, :two}, {:two, :one}],
        {how, left} <- [{"lapses its own claim", :lapse}, {"closes its own networks", :close}] do
      test "reads the same to #{reader} when it #{how}, whatever #{other}'s claim on it is",
           ctx do
        reader = Map.fetch!(ctx, unquote(reader))
        other = Map.fetch!(ctx, unquote(other))

        gone = shared!(ctx.one, ctx.two, "second")
        lapse!(other, gone)

        alone = join!(reader, %{label: "third", claim_expires_in: 180 * @day})
        reach!(reader, %{node_id: alone.id, service_id: reader.web, expires_at: in_an_hour()})
        run_jobs()

        columns = [live: ctx.laptop, lapsed: gone, never: alone]
        before = for {column, laptop} <- columns, do: {column, standing_of(reader, laptop)}

        for {column, was} <- before do
          assert %{"allowed" => true} = was.check, "#{column}"
          assert length(was.config["rendered"]["grants"]) == 2, "#{column}"
          assert length(was.world["rendered"]["addresses"]) == 2, "#{column}"
        end

        case unquote(left) do
          :lapse ->
            for {_column, laptop} <- columns, do: lapse!(reader, laptop)

          :close ->
            for network <- reader.networks,
                do: call!(reader.credential, :put, "/networks/#{network}/closure", 200)

            run_jobs()
        end

        for {column, laptop} <- columns do
          was = Keyword.fetch!(before, column)
          now = standing_of(reader, laptop)
          number = was.world["revision"]

          # Its World is the one it had, written again without its places:
          # the next number, a time of its own, and nothing else different.
          assert now.world["revision"] == number + 1, "#{column}"
          assert now.world["at"] > was.world["at"], "#{column}"

          assert now.world["rendered"] ==
                   Map.merge(was.world["rendered"], %{
                     "addresses" => [],
                     "dns" => [],
                     "filters" => [],
                     "names" => [],
                     "revision" => number + 1
                   }),
                 "#{column}"

          # Its config is the one it had, whole: the number, the time, its
          # places, and no list of where it lapsed. And so is every numbered
          # answer it could read before.
          #
          # But for `gateway`, which tells a device another tenant has ever
          # claimed from one that is alone. The first is shown the gateway its
          # own networks give it now, and with no live place that is none. The
          # second is shown the config it was last given, which has one. It
          # does not tell the other tenant's claim live from lapsed.
          as_now = if column == :never, do: & &1, else: &without_gateway/1
          assert now.config == as_now.(was.config), "#{column}"

          assert Enum.take(now.numbered, number) ==
                   was.numbered
                   |> Enum.take(number)
                   |> Enum.map(fn {200, read} -> {200, Map.update!(read, "config", as_now)} end),
                 "#{column}"

          # The node says which it was, and the check why nothing passes.
          {changed, reason} =
            case unquote(left) do
              :lapse -> {%{"claim_lapsed" => true}, "claim_expired"}
              :close -> {%{"control_closed" => true}, "network_closed"}
            end

          assert Map.delete(now.node, "claim_expires_at") ==
                   was.node |> Map.merge(changed) |> Map.delete("claim_expires_at"),
                 "#{column}"

          assert now.check == %{"allowed" => false, "reason" => reason}, "#{column}"
        end

        # And back again, to the claim and the networks it had. A config was
        # stored meanwhile without its places only where the other tenant's
        # claim is live, and that must count for nothing: the config it reads
        # is the one it read before it left, under the same number, in every
        # column. Its World is whole again, as the next number.
        case unquote(left) do
          :lapse ->
            for {column, laptop} <- columns do
              renew!(reader, laptop, Keyword.fetch!(before, column).node["claim_expires_at"])
            end

          :close ->
            for network <- reader.networks,
                do: call!(reader.credential, :delete, "/networks/#{network}/closure", 200)

            run_jobs()
        end

        for {column, laptop} <- columns do
          was = Keyword.fetch!(before, column)
          now = standing_of(reader, laptop)
          number = was.world["revision"]

          assert now.world["revision"] == number + 2, "#{column}"

          assert now.world["rendered"] == %{was.world["rendered"] | "revision" => number + 2},
                 "#{column}"

          assert now.config == was.config, "#{column}"
          assert now.node == was.node, "#{column}"
          assert now.check == was.check, "#{column}"
        end
      end
    end

    defp without_gateway(nil), do: nil
    defp without_gateway(config), do: put_in(config, ["rendered", "gateway"], nil)

    # The second tenant's first revision is the first it has a place in. What
    # the device was given before is the first tenant's history: its places,
    # and whatever else moved a document, the node's software, the capability
    # floor and the relay map among them.
    test "is numbered for a tenant from when it came to have it, whatever was written before",
         ctx do
      %{one: one} = ctx
      three = tenant!("https://three.example")
      old = join!(one, %{label: "old", claim_expires_in: 180 * @day})
      reach!(one, %{node_id: old.id, service_id: one.web, expires_at: in_an_hour()})
      service!(one.credential, hd(one.networks), old.id, 9000)
      run_jobs()

      # A document for each thing that is nobody's place.
      revision!(NodeConfigRevision, old, &put_in(&1, ~w(update latest_version), "9.9.9"))

      revision!(
        NodeConfigRevision,
        old,
        &Map.update!(&1, "capver_floor", fn floor -> floor + 1 end)
      )

      revision!(WorldRevision, old, &Map.put(&1, "derp_map", %{"moved" => true}))

      # All of it forty days ago.
      long_ago = DateTime.add(DateTime.utc_now(), -40 * @day, :second)

      for schema <- [WorldRevision, NodeConfigRevision] do
        Repo.update_all(from(row in schema, where: row.node_id == ^old.id), set: [at: long_ago])
      end

      [worlds, configs] = written(old)
      assert worlds > 2 and configs > 3

      attach!(three, old, hd(one.networks), %{label: "work", claim_expires_in: 90 * @day})

      # Every document it can read is from since then and has its places.
      assert {200, %{"world" => %{"revision" => 1}, "config" => %{"revision" => 1}}} =
               world(three, old)

      for {200, %{"world" => world, "config" => config}} <- readable(three, old, restamp: false) do
        for document <- [world, config], document do
          {:ok, at, 0} = DateTime.from_iso8601(document["at"])
          assert DateTime.diff(at, long_ago, :second) > 39 * @day
        end

        assert world["rendered"]["addresses"] != []
        if config, do: assert(config["rendered"]["grants"] != [])
      end

      # The first tenant still reads its own from the start.
      assert {200, %{"config" => %{"at" => at}}} = world(one, old, 1)
      assert at == DateTime.to_iso8601(long_ago)
    end

    # Reading is not what makes the CA's root. A render mints it for the
    # first document that names it; a tenant that reads before there is one
    # is shown none.
    test "is read without the root being minted", ctx do
      %{two: two, laptop: laptop} = ctx
      assert {200, %{"config" => %{"rendered" => config}}} = world(two, laptop)
      assert config["gateway"]["ca_pem"] =~ "BEGIN CERTIFICATE"

      Repo.delete_all(CAKey)

      assert {200, %{"config" => %{"rendered" => config}}} = world(two, laptop)
      assert config["gateway"]["address"] == address!(hd(two.networks), ctx.gateway)
      assert config["gateway"]["ca_pem"] == nil
      health(two)
      assert Repo.aggregate(CAKey, :count) == 0
    end

    # The gateway and the relay a tenant is shown are read without the rest
    # of what a config is rendered from. They are the ones a render names.
    test "is shown the gateway and relay its own networks would give it", ctx do
      %{one: one} = ctx
      alone = join!(one, %{label: "fourth"})
      egress!(one, alone)
      given = config(alone, hd(one.networks))

      assert %{"via" => _relay} = given["egress"]
      assert RenderWorker.home_alone(alone.id, one.id) == Map.take(given, ~w(gateway egress))

      # And none where the device would be given no config, which is where
      # any of its networks has no gateway, its home or not.
      Repo.update_all(
        from(service in NodeService,
          where: service.organization_id == ^List.last(one.networks) and service.kind == :gateway
        ),
        set: [status: :declared]
      )

      assert RenderWorker.home_alone(alone.id, one.id) == %{"gateway" => nil, "egress" => nil}
    end

    # Config revisions of the device that differ in nothing but the version
    # of the node's software they name, written after the ones it has.
    ## A tenant's own numbers, kept (`Sixnet.Overlay.TenantRevisions`)

    # Every number kept for the device, each tenant's and each document's in
    # order, with the times `restamp!/1` gives them.
    defp numbers(laptop) do
      restamp!(laptop)
      kept(laptop)
    end

    defp kept(laptop) do
      Repo.all(
        from(row in TenantRevision,
          where: row.node_id == ^laptop.id,
          order_by: [row.tenant_id, row.document, row.number],
          select: map(row, [:tenant_id, :document, :number, :stored_revision, :at])
        )
      )
    end

    # The stored revision of each document the device's numbers go through,
    # and the newest it has stored.
    defp through(laptop) do
      Map.new(
        Repo.all(
          from(mark in TenantRevisionMark,
            where: mark.node_id == ^laptop.id,
            select: {mark.document, mark.through}
          )
        )
      )
    end

    defp stored_through(laptop) do
      for {document, schema} <- [world: WorldRevision, config: NodeConfigRevision], into: %{} do
        {document,
         Repo.aggregate(from(row in schema, where: row.node_id == ^laptop.id), :max, :revision)}
      end
    end

    defp complete?(laptop), do: through(laptop) == stored_through(laptop)

    # The device as one with a history from before its numbers were kept.
    defp forget!(laptop) do
      for schema <- [TenantRevision, TenantRevisionMark],
          do: Repo.delete_all(from(row in schema, where: row.node_id == ^laptop.id))

      :ok
    end

    # What a release from before the numbers leaves of the writes since
    # `marks`: the stored revisions, with no number kept for them and no mark
    # moved.
    defp old_release!(laptop, marks) do
      for {document, through} <- marks do
        Repo.delete_all(
          from(row in TenantRevision,
            where: row.node_id == ^laptop.id and row.document == ^document,
            where: row.stored_revision > ^through
          )
        )

        Repo.update_all(
          from(mark in TenantRevisionMark,
            where: mark.node_id == ^laptop.id and mark.document == ^document
          ),
          set: [through: through]
        )
      end

      :ok
    end

    # The device was last heard from before any of its revisions were stored,
    # as `restamp!/1` dates them: `health` then lists it as behind, with the
    # tenant's own number and time for its newest config.
    defp unseen!(laptop) do
      Sixnet.OverlayFixtures.presence_fixture(Repo.get!(Node, laptop.id))

      Repo.update_all(from(row in NodePresence, where: row.node_id == ^laptop.id),
        set: [last_seen_at: ~U[2025-12-01 00:00:00.000000Z]]
      )
    end

    defp stale(tenant), do: health(tenant)["stale_config_revisions"]

    # Changes of each tenant's own and of the other's, a few of each.
    defp history!(%{one: one, two: two, laptop: laptop}) do
      lapse!(one, laptop)
      renew!(one, laptop)
      service!(two.credential, hd(two.networks), laptop.id, 9000)
      run_jobs()
      lapse!(two, laptop)
      renew!(two, laptop)
      service!(one.credential, hd(one.networks), laptop.id, 9100)
      run_jobs()
    end

    # What `fun` writes to the database, as the statements it sends.
    defp writes(fun) do
      test = self()
      handler = {__MODULE__, :writes, System.unique_integer([:positive])}

      :telemetry.attach(
        handler,
        [:sixnet, :repo, :query],
        fn _event, _measurements, %{query: query}, _config ->
          if self() == test and query =~ ~r/^\s*(INSERT|UPDATE|DELETE)\b/i,
            do: send(test, {handler, query})
        end,
        nil
      )

      result = fun.()
      :telemetry.detach(handler)
      {result, drained(handler, [])}
    end

    defp drained(handler, statements) do
      receive do
        {^handler, statement} -> drained(handler, [statement | statements])
      after
        0 -> Enum.reverse(statements)
      end
    end

    test "is numbered the same as it is written, by the release command, by the first write, and with nothing kept",
         ctx do
      %{one: one, two: two, laptop: laptop} = ctx
      history!(ctx)
      unseen!(laptop)

      # Both documents by every number, and what `health` says it is behind.
      read = fn -> for tenant <- [one, two], do: {readable(tenant, laptop), stale(tenant)} end

      # As it was written: each stored revision numbered as it was stored.
      appended = numbers(laptop)
      assert Enum.count(appended, &(&1.number > 1)) > 4
      assert complete?(laptop)
      answers = read.()

      for {[{200, %{"config" => config}} | _numbered], behind} <- answers do
        assert [%{"node_id" => node_id, "latest" => latest, "rendered_at" => at}] = behind
        assert {node_id, latest, at} == {laptop.id, config["revision"], config["at"]}
      end

      # With nothing kept, as for a history from before the numbers: counted
      # from the stored revisions, to the same answers, and reading keeps none.
      forget!(laptop)
      assert read.() == answers
      assert numbers(laptop) == []
      assert through(laptop) == %{}

      # The release command, which says how many and nothing of the device.
      said = capture_io(fn -> Release.fill_tenant_revisions() end)
      assert said =~ "1 devices are claimed by more than one tenant"
      assert said =~ "filled 1 (#{length(appended)} rows), 0 were complete"
      refute said =~ laptop.id
      assert numbers(laptop) == appended
      assert complete?(laptop)
      assert read.() == answers

      # Again, and it fills none.
      assert capture_io(fn -> Release.fill_tenant_revisions() end) =~
               "filled 0 (0 rows), 1 were complete"

      assert numbers(laptop) == appended

      # The first write to a device with nothing kept: all that went before
      # it is numbered as it was, and the write itself after.
      forget!(laptop)
      newest = stored_through(laptop)
      service!(two.credential, hd(two.networks), laptop.id, 9200)
      run_jobs()
      assert complete?(laptop)
      filled = numbers(laptop)
      {before, since} = Enum.split_with(filled, &(&1.stored_revision <= newest[&1.document]))
      assert before == appended

      assert Enum.sort(for row <- since, do: {row.tenant_id, row.document}) ==
               Enum.sort([{two.id, :world}, {two.id, :config}])

      # Which is what the stored revisions give for all of it, and the
      # release command.
      answers = read.()
      forget!(laptop)
      assert read.() == answers
      capture_io(fn -> Release.fill_tenant_revisions() end)
      assert numbers(laptop) == filled
    end

    test "that a release from before the numbers wrote to reads as if this one had, and is numbered again by the next write",
         ctx do
      %{one: one, two: two, laptop: laptop} = ctx
      history!(ctx)
      unseen!(laptop)
      read = fn -> for tenant <- [one, two], do: readable(tenant, laptop) end
      marks = through(laptop)
      before = numbers(laptop)

      # A change of each tenant's own, as this release writes it: what an
      # unbroken history reads.
      for {tenant, port} <- [{one, 9300}, {two, 9200}] do
        service!(tenant.credential, hd(tenant.networks), laptop.id, port)
        run_jobs()
      end

      unbroken = numbers(laptop)
      assert length(unbroken) > length(before)
      answers = read.()
      behind = for tenant <- [one, two], do: stale(tenant)
      assert [[_listed], [_too]] = behind

      # The same two writes as a release from before the numbers makes them.
      old_release!(laptop, marks)
      refute complete?(laptop)
      assert numbers(laptop) == before

      # Read as the unbroken history is, and nothing is written by reading.
      restamp!(laptop)

      {read_behind, statements} =
        writes(fn ->
          {for(tenant <- [one, two], do: readable(tenant, laptop, restamp: false)),
           for(tenant <- [one, two], do: stale(tenant))}
        end)

      assert read_behind == {answers, behind}
      assert statements == []
      assert kept(laptop) == before
      assert through(laptop) == marks

      # The next write finds the numbers behind, and writes them all again:
      # those of the unbroken history, and its own.
      newest = stored_through(laptop)
      service!(two.credential, hd(two.networks), laptop.id, 9400)
      run_jobs()
      assert complete?(laptop)
      repaired = numbers(laptop)
      {old, since} = Enum.split_with(repaired, &(&1.stored_revision <= newest[&1.document]))
      assert old == unbroken

      assert Enum.sort(for row <- since, do: {row.tenant_id, row.document}) ==
               Enum.sort([{two.id, :world}, {two.id, :config}])

      # The first tenant reads what it read, and the second every number it
      # had as it was: both documents up to the fewer, and the Worlds past it.
      [was_one, [current | was_two]] = answers
      [now_one, [_current | now_two]] = read.()
      assert now_one == was_one

      {200, %{"world" => %{"revision" => worlds}, "config" => %{"revision" => configs}}} = current
      both = min(worlds, configs)
      assert both > 2
      assert Enum.take(now_two, both) == Enum.take(was_two, both)
      worlds_of = &for({200, %{"world" => world}} <- &1, do: world)
      assert Enum.take(worlds_of.(now_two), worlds) == Enum.take(worlds_of.(was_two), worlds)
    end

    test "dates each of a tenant's numbers by the revision it was stored as", ctx do
      %{two: two, laptop: laptop} = ctx
      history!(ctx)

      stored = fn ->
        for {document, schema} <- [world: WorldRevision, config: NodeConfigRevision],
            row <- Repo.all(from(row in schema, where: row.node_id == ^laptop.id)),
            into: %{},
            do: {{document, row.revision}, row.at}
      end

      # Filled: each stored revision has a time of its own, and no number yet.
      forget!(laptop)
      restamp!(laptop, false)
      capture_io(fn -> Release.fill_tenant_revisions() end)
      times = stored.()
      filled = kept(laptop)
      assert length(Enum.uniq_by(filled, & &1.at)) > 4
      for row <- filled, do: assert(row.at == times[{row.document, row.stored_revision}])

      # Appended: the new number has the time of the revision just stored,
      # which is none of theirs.
      service!(two.credential, hd(two.networks), laptop.id, 9200)
      run_jobs()
      assert [_world, _config] = new = kept(laptop) -- filled

      for row <- new do
        assert row.stored_revision == stored_through(laptop)[row.document]
        assert row.at == stored.()[{row.document, row.stored_revision}]
        refute row.at in Map.values(times)
      end
    end

    # Nothing else shows that a read goes by the rows: counted again from the
    # stored revisions it gives the same answers. So a kept time is changed
    # by hand, and that is the time read.
    test "is read by the numbers kept for it, and is behind by them: a kept time changed by hand is the one read",
         ctx do
      %{two: two, laptop: laptop} = ctx
      history!(ctx)
      unseen!(laptop)
      restamp!(laptop)
      assert complete?(laptop)
      marked = %{world: ~U[2031-01-01 00:00:00.000000Z], config: ~U[2031-02-02 00:00:00.000000Z]}

      mine = fn document ->
        from(row in TenantRevision,
          where: row.node_id == ^laptop.id and row.tenant_id == ^two.id,
          where: row.document == ^document
        )
      end

      for {document, at} <- marked do
        newest = Repo.aggregate(mine.(document), :max, :number)

        {1, _} =
          Repo.update_all(where(mine.(document), [row], row.number == ^newest), set: [at: at])
      end

      assert {200, %{"world" => world, "config" => config}} = world(two, laptop)
      assert world["at"] == DateTime.to_iso8601(marked.world)
      assert config["at"] == DateTime.to_iso8601(marked.config)
      assert {200, %{"world" => ^world}} = world(two, laptop, world["revision"])

      assert [%{"node_id" => node_id, "latest" => latest, "rendered_at" => at}] = stale(two)
      assert {node_id, latest, at} == {laptop.id, config["revision"], config["at"]}

      # And a tenant with no config kept for it is behind on none, and reads
      # none, where the rows are complete.
      Repo.delete_all(mine.(:config))
      assert complete?(laptop)
      assert stale(two) == []
      assert {200, %{"world" => ^world, "config" => nil}} = world(two, laptop)
    end

    # The mark exactly one stored revision behind, which is as near complete
    # as rows that are not can be: one write of a release from before the
    # numbers.
    test "whose numbers stop one stored revision short is read from its stored revisions, and numbered again by the next write",
         ctx do
      %{one: one, two: two, laptop: laptop} = ctx
      history!(ctx)
      read = fn -> for tenant <- [one, two], do: readable(tenant, laptop) end
      marks = through(laptop)
      before = numbers(laptop)

      # One change of the second tenant's, which is one World and one config.
      service!(two.credential, hd(two.networks), laptop.id, 9200)
      run_jobs()
      assert stored_through(laptop) == Map.new(marks, fn {document, at} -> {document, at + 1} end)
      unbroken = numbers(laptop)
      assert length(unbroken) == length(before) + 2
      answers = read.()

      old_release!(laptop, marks)
      assert numbers(laptop) == before
      assert read.() == answers

      # A write of the first tenant's finds the mark two before its own
      # revision. Adding to the rows would leave the second tenant's change
      # without a number.
      newest = stored_through(laptop)
      service!(one.credential, hd(one.networks), laptop.id, 9300)
      run_jobs()
      assert complete?(laptop)

      {old, _since} =
        Enum.split_with(numbers(laptop), &(&1.stored_revision <= newest[&1.document]))

      assert old == unbroken
    end

    test "is not found by a number the tenant has a config of and no World, as a device one tenant has is not",
         ctx do
      %{one: one, two: two, laptop: laptop} = ctx
      history!(ctx)

      alone = join!(one, %{label: "third", claim_expires_in: 180 * @day})
      devices = [{two, laptop}, {one, alone}]

      # A service declared and not approved is in the device's config and
      # opens nothing, so each is a config written and no World.
      for port <- [9400, 9500, 9600], {tenant, device} <- devices do
        path = "/networks/#{hd(tenant.networks)}/nodes/#{device.id}/services/#{port}"
        call!(tenant.credential, :put, path, 200, %{kind: "api"})
        run_jobs()
      end

      for {tenant, device} <- devices do
        assert {200, %{"world" => %{"revision" => worlds}, "config" => %{"revision" => configs}}} =
                 world(tenant, device)

        assert configs > worlds, "more configs than Worlds, for the number to be asked"
        assert {200, %{"world" => %{"revision" => ^worlds}}} = world(tenant, device, worlds)
        assert {404, %{"error" => "not_found"}} = world(tenant, device, configs)
      end
    end

    # A tenant that came to the device while it waited for another tenant's
    # gateway has had no World of it, and no config.
    test "reads no World and no config to a tenant that has had none of it yet, and none by number",
         ctx do
      %{one: one} = ctx
      three = tenant!("https://three.example")
      old = join!(one, %{label: "old", claim_expires_in: 180 * @day})
      gateway!(one, :declared)
      attach!(three, old, hd(one.networks))
      assert outcome(old) == :awaiting_gateway

      assert {200, %{"world" => nil, "config" => nil}} = world(three, old)
      assert {404, %{"error" => "not_found"}} = world(three, old, 1)

      gateway!(one, :approved)

      assert {200, %{"world" => %{"revision" => 1}, "config" => %{"revision" => 1}}} =
               world(three, old)
    end

    # A write of a World alone, to a device with nothing kept.
    test "has both its documents numbered by the first write, whichever it writes", ctx do
      %{one: one, laptop: laptop} = ctx
      history!(ctx)
      appended = numbers(laptop)
      forget!(laptop)

      newest = stored_through(laptop)
      [worlds, configs] = written(laptop)
      reach!(one, %{node_id: laptop.id, service_id: one.ssh, expires_at: in_an_hour()})
      run_jobs()
      assert written(laptop) == [worlds + 1, configs]

      assert complete?(laptop)

      {before, since} =
        Enum.split_with(numbers(laptop), &(&1.stored_revision <= newest[&1.document]))

      assert before == appended
      assert [%{document: :world, tenant_id: tenant_id}] = since
      assert tenant_id == one.id
    end

    # Stored revisions by SQL: `count` more configs, each the newest again.
    defp configs!(laptop, count) do
      Repo.query!(
        """
        INSERT INTO node_config_revisions (node_id, revision, renderer_version, rendered)
        SELECT newest.node_id, newest.revision + n, newest.renderer_version,
               jsonb_set(newest.rendered, '{revision}', to_jsonb(newest.revision + n))
        FROM (SELECT * FROM node_config_revisions WHERE node_id = $1
              ORDER BY revision DESC LIMIT 1) AS newest,
             generate_series(1, $2::int) AS n
        """,
        [Ecto.UUID.dump!(laptop.id), count]
      )
    end

    for {over, filled?} <- [{0, true}, {1, false}] do
      test "with #{over} more stored configs than a write fills is #{if filled?, do: "numbered", else: "left to the release command"} by the first write, and reads the same",
           ctx do
        %{one: one, two: two, laptop: laptop} = ctx
        history!(ctx)
        limit = TenantRevisions.fill_limit()
        [_worlds, configs] = written(laptop)
        # As many as that before the write below, which stores one more.
        configs!(laptop, limit + unquote(over) - configs)
        forget!(laptop)

        log =
          capture_log(fn ->
            service!(two.credential, hd(two.networks), laptop.id, 9200)
            run_jobs()
          end)

        assert written(laptop) |> List.last() == limit + unquote(over) + 1
        # The World is short, and is numbered either way.
        assert through(laptop)[:world] == stored_through(laptop)[:world]
        read = fn -> for tenant <- [one, two], do: {world(tenant, laptop), stale(tenant)} end
        answers = read.()

        if unquote(filled?) do
          assert complete?(laptop)
          refute log =~ "tenant revisions not filled"
        else
          refute Map.has_key?(through(laptop), :config)
          assert kept(laptop) |> Enum.filter(&(&1.document == :config)) == []
          assert log =~ "tenant revisions not filled in a render: the config of node #{laptop.id}"
          assert log =~ "Sixnet.Release.fill_tenant_revisions/0"

          # The release command fills it, to the answers it read meanwhile.
          assert capture_io(fn -> Release.fill_tenant_revisions() end) =~
                   ~r/filled 1 \(\d+ rows\), 0 were complete, 0 could not be filled/

          assert complete?(laptop)
          assert read.() == answers
        end
      end
    end

    test "is filled by the release command under the render lock, taken before it reads or writes",
         ctx do
      history!(ctx)
      forget!(ctx.laptop)
      test = self()
      handler = {__MODULE__, :statements, System.unique_integer([:positive])}

      :telemetry.attach(
        handler,
        [:sixnet, :repo, :query],
        fn _event, _measurements, %{query: query}, _config ->
          if self() == test, do: send(test, {handler, query})
        end,
        nil
      )

      capture_io(fn -> Release.fill_tenant_revisions() end)
      :telemetry.detach(handler)
      statements = drained(handler, [])

      lock = Enum.find_index(statements, &(&1 =~ "pg_advisory_xact_lock"))
      touched = Enum.find_index(statements, &(&1 =~ ~r/overlay_tenant_revision|_revisions\b/))
      assert is_integer(lock) and is_integer(touched)
      assert lock < touched
    end

    test "reports a device the release command could not fill, and fills the rest", ctx do
      %{one: one, two: two, laptop: laptop} = ctx
      history!(ctx)
      other = shared!(one, two, "second")
      for device <- [laptop, other], do: forget!(device)
      # The first of them has a stored World that cannot be read.
      [first, second] = Enum.sort([laptop.id, other.id])

      Repo.query!(
        "UPDATE world_revisions SET rendered = '\"spoiled\"'::jsonb " <>
          "WHERE node_id = $1 AND revision = 1",
        [Ecto.UUID.dump!(first)]
      )

      said = capture_io(fn -> Release.fill_tenant_revisions() end)
      assert said =~ "2 devices are claimed by more than one tenant"
      assert said =~ ", 0 were complete, 1 could not be filled"
      assert said =~ "not filled: node #{first}: "
      refute said =~ "spoiled"
      refute said =~ second

      assert Repo.aggregate(from(row in TenantRevision, where: row.node_id == ^first), :count) ==
               0

      assert Repo.aggregate(from(row in TenantRevision, where: row.node_id == ^second), :count) >
               0
    end

    test "keeps every stored revision when revisions are pruned, and is rendered and read as before",
         ctx do
      %{one: one, two: two, laptop: laptop} = ctx
      history!(ctx)
      # One the first tenant has alone, with a World it has had since.
      alone = join!(one, %{label: "third", claim_expires_in: 180 * @day})
      reach!(one, %{node_id: alone.id, service_id: one.web, expires_at: in_an_hour()})
      run_jobs()
      assert [worlds, _configs] = written(alone)
      assert worlds > 1

      # One two tenants have that has no numbers yet, which a fill will count
      # from every stored revision. And one with numbers that, by hand, is
      # left with one tenant's claim: nothing does that, and the rows it has
      # still name its stored revisions.
      unfilled = shared!(one, two, "second")
      lapse!(two, unfilled)
      forget!(unfilled)
      orphan = shared!(one, two, "fourth")
      lapse!(two, orphan)

      Repo.delete_all(
        from(claim in NodeClaim,
          where: claim.node_id == ^orphan.id and claim.tenant_id == ^two.id
        )
      )

      whole = [laptop, unfilled, orphan]

      read = fn ->
        for tenant <- [one, two], device <- [laptop, unfilled], do: readable(tenant, device)
      end

      answers = read.()
      stored = Enum.map(whole, &written/1)
      rows = kept(orphan)
      assert Enum.all?(stored, fn [worlds, _configs] -> worlds > 1 end)
      for device <- [alone | whole], do: restamp!(device, false)

      assert {:ok, %{world_revisions: pruned, kept_whole: 3}} =
               Store.prune_revisions(Repo, DateTime.utc_now())

      assert pruned >= worlds - 1
      assert [1, _configs] = written(alone)
      assert Enum.map(whole, &written/1) == stored
      assert read.() == answers
      assert kept(orphan) == rows

      # The one with no numbers is given them from all it ever stored.
      assert %{failed: []} = TenantRevisions.fill_all()
      assert complete?(unfilled)
      assert read.() == answers

      # A change of each tenant's is rendered, numbered and read.
      for {tenant, port} <- [{one, 9300}, {two, 9200}] do
        service!(tenant.credential, hd(tenant.networks), laptop.id, port)
        run_jobs()
        assert outcome(laptop) == :rendered
        assert complete?(laptop)

        assert {200, %{"config" => %{"rendered" => %{"services" => services}}}} =
                 world(tenant, laptop)

        assert port in Enum.map(services, & &1["port"])
      end
    end

    test "reads on from the numbers and times its first tenant had: once a second claims it, before anything is written, and after the second lets it go",
         ctx do
      %{one: one} = ctx
      three = tenant!("https://three.example")
      old = join!(one, %{label: "old", claim_expires_in: 180 * @day})
      reach!(one, %{node_id: old.id, service_id: one.web, expires_at: in_an_hour()})
      service!(one.credential, hd(one.networks), old.id, 9000)
      run_jobs()
      # Its World changes shape and nothing else, twice: each is a stored
      # revision, and a number the tenant reads while it has it alone.
      shape_only!(one, old)

      # One tenant's alone: read by its stored numbers, and none is kept.
      refute TenantView.shared?(old.id, one.id)
      alone = readable(one, old)
      assert kept(old) == []
      assert through(old) == %{}

      # Claimed by a second, and nothing stored since: counted from its
      # stored revisions.
      stored = written(old)
      material = Map.take(mint!(three, %{label: "work"}), ~w(enrollment_id nonce))

      assert {200, _attached} =
               as_device(old, hd(one.networks), :post, "/overlay/enroll/attach", material)

      assert TenantView.shared?(old.id, one.id)
      assert written(old) == stored
      # The numbers and the times are those it had alone. Each of its places
      # names the sign-in address the document does, and the World's rules
      # are by ranges of ports, as the enrolling tenant reads them of a
      # device two tenants have.
      between = readable(one, old)
      assert between == originated(alone)
      refute between == alone
      assert kept(old) == []

      # The first write: its numbers are kept from then, to the same answers.
      run_jobs()
      assert written(old) != stored
      assert complete?(old)
      assert Enum.any?(numbers(old), &(&1.tenant_id == one.id))
      assert readable(one, old) == between

      # The second lets it go: the first still reads by its kept numbers,
      # which go on from where they were at its next change.
      call!(three.credential, :delete, "/nodes/#{old.id}", 200, %{reason: "left"})
      run_jobs()
      assert complete?(old)
      assert readable(one, old) == between
      [{200, %{"config" => %{"revision" => configs}}} | _numbered] = between
      service!(one.credential, hd(one.networks), old.id, 9100)
      run_jobs()
      assert complete?(old)
      assert {200, %{"config" => %{"revision" => next}}} = world(one, old)
      assert next == configs + 1
      assert Enum.take(tl(readable(one, old)), configs) == Enum.take(tl(between), configs)
    end

    test "keeps the numbers its first tenant read, a change of shape alone among them, when a second claims it",
         %{one: one} do
      laptop = join!(one, %{label: "laptop", claim_expires_in: 180 * @day})
      reach!(one, %{node_id: laptop.id, service_id: one.web, expires_at: in_an_hour()})
      run_jobs()
      [_first, policied, plain] = shape_only!(one, laptop)
      service!(one.credential, hd(one.networks), laptop.id, 9000)
      run_jobs()

      # Alone, it reads every stored World by its stored number.
      [{200, %{"world" => %{"revision" => alone}}} | by_number] = read = readable(one, laptop)
      assert alone == plain + 1
      assert Enum.map(by_number, &elem(&1, 0)) == List.duplicate(200, alone) ++ [404, 404]

      two = tenant!("https://two.example")
      material = Map.take(mint!(two, %{label: "work"}), ~w(enrollment_id nonce))

      assert {200, _attached} =
               as_device(laptop, hd(one.networks), :post, "/overlay/enroll/attach", material)

      # Claimed and nothing stored since, then after the first write, then
      # numbered again by the release command: the same number and time are
      # the newest, and every number reads the documents it did: the World
      # in the one shape, and each place with the config's `origin`.
      same = fn -> assert readable(one, laptop) == originated(read) end

      same.()
      run_jobs()
      assert complete?(laptop)
      same.()
      kept = numbers(laptop)
      Repo.delete_all(TenantRevision)
      Repo.delete_all(TenantRevisionMark)
      same.()
      TenantRevisions.fill_all()
      assert numbers(laptop) == kept
      same.()

      # The two that differ in shape alone read the same now, and are still
      # two numbers.
      assert {200, %{"world" => %{"rendered" => with_policy}}} = world(one, laptop, policied)
      assert {200, %{"world" => %{"rendered" => without}}} = world(one, laptop, plain)
      assert Map.delete(with_policy, "revision") == Map.delete(without, "revision")

      # From here a change of shape alone is no number: it could be the
      # other tenant's doing.
      shape_only!(one, laptop)
      assert complete?(laptop)
      same.()

      # And its next change is the next number.
      service!(one.credential, hd(one.networks), laptop.id, 9100)
      run_jobs()
      assert {200, %{"world" => %{"revision" => next}}} = world(one, laptop)
      assert next == alone + 1
    end

    # A release before this one numbered a first tenant's Worlds by its cut
    # from the first, so a change of shape alone was no number even while the
    # device was the tenant's alone, and the numbers after it are lower than
    # the stored ones. Those rows are complete, so nothing writes them again
    # (`Sixnet.Overlay.TenantRevisions`), and the tenant goes on from them.
    test "goes on from the numbers an earlier release kept for its first tenant, and no fill writes them again",
         %{one: one} do
      laptop = join!(one, %{label: "laptop", claim_expires_in: 180 * @day})
      reach!(one, %{node_id: laptop.id, service_id: one.web, expires_at: in_an_hour()})
      run_jobs()
      [_first, policied, plain] = shape_only!(one, laptop)
      service!(one.credential, hd(one.networks), laptop.id, 9000)
      run_jobs()

      two = tenant!("https://two.example")
      material = Map.take(mint!(two, %{label: "work"}), ~w(enrollment_id nonce))

      assert {200, _attached} =
               as_device(laptop, hd(one.networks), :post, "/overlay/enroll/attach", material)

      # The second lets it go before anything is rendered, so no stored
      # document names it, and the next write numbers the device.
      call!(two.credential, :delete, "/nodes/#{laptop.id}", 200, %{reason: "left"})
      service!(one.credential, hd(one.networks), laptop.id, 9050)
      run_jobs()
      assert complete?(laptop)

      # As that release kept them: the two stored for the shape alone have no
      # row, and each row after them is two numbers lower.
      rows =
        from(row in TenantRevision,
          where: row.node_id == ^laptop.id and row.tenant_id == ^one.id and row.document == :world
        )

      assert {2, nil} =
               Repo.delete_all(where(rows, [row], row.stored_revision in ^[policied, plain]))

      later = Repo.all(from(row in rows, where: row.number > ^plain, order_by: row.number))
      assert later != []

      for row <- later do
        Repo.update_all(where(rows, [kept], kept.number == ^row.number), inc: [number: -2])
      end

      assert {200, %{"world" => %{"revision" => newest}}} = world(one, laptop)
      assert newest == List.last(later).number - 2

      kept = numbers(laptop)
      TenantRevisions.fill_all()
      assert numbers(laptop) == kept

      # A change of shape alone is still no number, and its next change is
      # the next one. Every number up to it answers.
      shape_only!(one, laptop)
      assert {200, %{"world" => %{"revision" => ^newest}}} = world(one, laptop)
      service!(one.credential, hd(one.networks), laptop.id, 9100)
      run_jobs()
      assert complete?(laptop)
      assert {200, %{"world" => %{"revision" => next}}} = world(one, laptop)
      assert next == newest + 1
      for number <- 1..next, do: assert({200, _read} = world(one, laptop, number))
      assert {404, _none} = world(one, laptop, next + 1)
    end

    # A config stored for a change of `egress` alone is a number while the
    # device is one tenant's, and none on a device two have. The first tenant
    # keeps the ones it had: before this its config numbers went down when a
    # second tenant claimed the device.
    test "keeps the config numbers its first tenant read, a change of egress alone among them, when a second claims it",
         %{one: one} do
      laptop = join!(one, %{label: "laptop", claim_expires_in: 180 * @day})
      reach!(one, %{node_id: laptop.id, service_id: one.web, expires_at: in_an_hour()})
      run_jobs()
      egress!(one, laptop)
      network = %{id: hd(one.networks)}
      actor = Sixnet.Actor.system(:test)

      list! = fn names ->
        stored = latest(NodeConfigRevision, laptop).revision
        {:ok, _listed} = EgressSelection.set_allowlist(actor, network, names)
        run_jobs()
        assert latest(NodeConfigRevision, laptop).revision == stored + 1
        stored + 1
      end

      # Each number the tenant reads of the config, with its time.
      numbers = fn ->
        for {200, %{"config" => %{"revision" => number, "at" => at}}} <- readable(one, laptop),
            do: {number, at}
      end

      newest = list!.(["*.example.org"])
      assert [{^newest, _at} | _numbered] = alone = numbers.()
      assert newest > 2

      two = tenant!("https://two.example")
      material = Map.take(mint!(two, %{label: "work"}), ~w(enrollment_id nonce))

      assert {200, _attached} =
               as_device(laptop, network.id, :post, "/overlay/enroll/attach", material)

      # Claimed and nothing stored since, after the first write, and numbered
      # again by the release command.
      assert numbers.() == alone
      run_jobs()
      assert complete?(laptop)
      assert numbers.() == alone
      recounts_the_same(laptop)
      assert numbers.() == alone

      # From here a change of egress alone is no number.
      list!.(["*.example.net"])
      assert complete?(laptop)
      assert numbers.() == alone
    end

    # The numbers kept for the device are the ones counting its stored
    # revisions again gives.
    defp recounts_the_same(laptop) do
      kept = numbers(laptop)
      Repo.delete_all(TenantRevision)
      Repo.delete_all(TenantRevisionMark)
      TenantRevisions.fill_all()
      assert numbers(laptop) == kept
      kept
    end

    defp worlds(kept, tenant),
      do: for(%{document: :world} = row <- kept, row.tenant_id == tenant.id, do: row)

    # The line is the second's claim, and not the first document that names
    # it: a second tenant that is never written into the device still ends
    # the first's stored numbering.
    test "numbers no change of shape alone for its first tenant from a second's claim, though the second is never written into it",
         %{one: one} do
      laptop = join!(one, %{label: "laptop", claim_expires_in: 180 * @day})
      reach!(one, %{node_id: laptop.id, service_id: one.web, expires_at: in_an_hour()})
      run_jobs()
      [_before, _policied, alone] = shape_only!(one, laptop)
      assert {200, %{"world" => %{"revision" => ^alone}}} = world(one, laptop)

      # The second claims it and lets it go before anything is rendered.
      two = tenant!("https://two.example")
      material = Map.take(mint!(two, %{label: "work"}), ~w(enrollment_id nonce))

      assert {200, _attached} =
               as_device(laptop, hd(one.networks), :post, "/overlay/enroll/attach", material)

      # The claim counted what was stored, and a rebuild from its event says
      # the same.
      counted = fn ->
        for claim <- claims(laptop), do: {claim.stored_world, claim.stored_config}
      end

      configs = latest(NodeConfigRevision, laptop).revision
      assert counted.() == [{nil, nil}, {alone, configs}]
      {:ok, _rebuilt} = Ledger.rebuild(NodeEvent.ledger_spec(), laptop.id)
      assert counted.() == [{nil, nil}, {alone, configs}]

      call!(two.credential, :delete, "/nodes/#{laptop.id}", 200, %{reason: "left"})
      run_jobs()
      assert TenantView.shared?(laptop.id, one.id)
      assert {200, %{"world" => %{"revision" => ^alone}}} = world(one, laptop)

      # A change of its own is the next number. A change of shape alone is
      # none, from the claim on, though no stored document names the second.
      service!(one.credential, hd(one.networks), laptop.id, 9000)
      run_jobs()
      assert complete?(laptop)
      next = alone + 1
      assert {200, %{"world" => %{"revision" => ^next}}} = world(one, laptop)
      [_before, _policied, plain] = shape_only!(one, laptop)
      assert plain > next
      assert complete?(laptop)
      assert {200, %{"world" => %{"revision" => ^next}}} = world(one, laptop)
      refute Enum.any?(written_worlds(laptop), &(Jason.encode!(&1) =~ hd(two.networks)))

      kept = recounts_the_same(laptop)

      assert Enum.map(worlds(kept, one), &{&1.number, &1.stored_revision}) ==
               for(n <- 1..alone, do: {n, n}) ++ [{next, next}]

      # The second claims it again, and a World that names it is stored. It
      # changes nothing the first reads, and is no number of the first's.
      material = Map.take(mint!(two, %{label: "work"}), ~w(enrollment_id nonce))

      assert {200, _attached} =
               as_device(laptop, hd(one.networks), :post, "/overlay/enroll/attach", material)

      run_jobs()
      assert latest(WorldRevision, laptop).revision > plain
      assert complete?(laptop)
      assert {200, %{"world" => %{"revision" => ^next}}} = world(one, laptop)
      recounts_the_same(laptop)
    end

    defp written_worlds(laptop) do
      Repo.all(from(w in WorldRevision, where: w.node_id == ^laptop.id, select: w.rendered))
    end

    # The first has the device alone, its claim lapses and the World is
    # written empty, pruning leaves that one, the first renews and a second
    # attaches. What is left was stored before the second came, and the
    # second did not enroll the device: it reads none of it.
    test "numbers a second tenant from 1 on a device pruned to a World that names nobody", %{
      one: one
    } do
      laptop = join!(one, %{label: "laptop", claim_expires_in: 180 * @day})
      reach!(one, %{node_id: laptop.id, service_id: one.web, expires_at: in_an_hour()})
      run_jobs()
      lapse!(one, laptop)
      restamp!(laptop)
      emptied = latest(WorldRevision, laptop)
      assert emptied.rendered["addresses"] == []

      assert {:ok, %{world_revisions: pruned}} =
               Store.prune_revisions(Repo, DateTime.add(DateTime.utc_now(), 1, :day))

      assert pruned > 0
      renew!(one, laptop)
      two = tenant!("https://two.example")
      attach!(two, laptop, hd(one.networks), %{label: "work", claim_expires_in: 90 * @day})
      restamp!(laptop)
      assert {404, _none} = world(two, laptop, emptied.revision)
      assert {200, %{"world" => %{"revision" => 1}}} = world(two, laptop)
      recounts_the_same(laptop)
    end

    # The second claims the device and has no live place at its first
    # render. Whether the second's place has yet been written must not show
    # in what a change of shape alone does to the first's numbers.
    test "takes the same numbers for a first tenant's change of shape alone before and after the second's claim first holds",
         %{one: one} do
      laptop = join!(one, %{label: "laptop", claim_expires_in: 180 * @day})
      reach!(one, %{node_id: laptop.id, service_id: one.web, expires_at: in_an_hour()})
      run_jobs()
      two = tenant!("https://two.example")

      material =
        Map.take(
          mint!(two, %{label: "work", claim_expires_in: 90 * @day}),
          ~w(enrollment_id nonce)
        )

      assert {200, _attached} =
               as_device(laptop, hd(one.networks), :post, "/overlay/enroll/attach", material)

      assert %{"claim_lapsed" => true} = set(two, laptop, %{expires_at: @past, shorten: true})
      run_jobs()

      taken = fn ->
        {200, %{"world" => %{"revision" => before}}} = world(one, laptop)
        shape_only!(one, laptop)
        {200, %{"world" => %{"revision" => now}}} = world(one, laptop)
        now - before
      end

      while_lapsed = taken.()
      assert while_lapsed == 0
      renew!(two, laptop)
      assert taken.() == while_lapsed
    end

    # The line is a number the claim recorded, and no date is compared. So
    # it is where it is whatever the clocks of the application, which dates a
    # claim, and of the database, which dates a revision, make of each other.
    for {how, seconds} <- [{"ahead of", -5}, {"behind", 5}] do
      test "numbers the same with the application's clock five seconds #{how} the database's",
           %{one: one} do
        laptop = join!(one, %{label: "laptop", claim_expires_in: 180 * @day})
        reach!(one, %{node_id: laptop.id, service_id: one.web, expires_at: in_an_hour()})
        run_jobs()
        shape_only!(one, laptop)
        two = tenant!("https://two.example")
        attach!(two, laptop, hd(one.networks), %{label: "work", claim_expires_in: 90 * @day})
        shape_only!(one, laptop)
        service!(one.credential, hd(one.networks), laptop.id, 9000)
        run_jobs()
        # The rows as they were appended, and as counting the stored
        # revisions again gives them. Neither dates anything again.
        rows = fn -> for row <- kept(laptop), do: Map.delete(row, :at) end

        refilled = fn ->
          Repo.delete_all(TenantRevision)
          Repo.delete_all(TenantRevisionMark)
          TenantRevisions.fill_all()
          rows.()
        end

        appended = rows.()
        assert refilled.() == appended
        read = for tenant <- [one, two], do: readable(tenant, laptop, restamp: false)

        # Every stored revision is dated as the database's clock would have
        # dated it, were it that far from the application's.
        for table <- ~w(world_revisions node_config_revisions overlay_tenant_revisions) do
          Repo.query!(
            "UPDATE #{table} SET at = at + make_interval(secs => $2) WHERE node_id = $1",
            [Ecto.UUID.dump!(laptop.id), unquote(seconds)]
          )
        end

        assert refilled.() == appended

        numbers = fn answers ->
          for {status, body} <- answers do
            {status, get_in(body, ["world", "revision"]), get_in(body, ["config", "revision"])}
          end
        end

        for {tenant, before} <- Enum.zip([one, two], read) do
          assert numbers.(readable(tenant, laptop, restamp: false)) == numbers.(before)
        end
      end
    end

    test "numbers by the least the claims of others counted, whichever claim is dated first",
         %{one: one} do
      laptop = join!(one, %{label: "laptop", claim_expires_in: 180 * @day})
      reach!(one, %{node_id: laptop.id, service_id: one.web, expires_at: in_an_hour()})
      run_jobs()
      shape_only!(one, laptop)
      two = tenant!("https://two.example")
      attach!(two, laptop, hd(one.networks), %{label: "work"})
      shape_only!(one, laptop)
      service!(one.credential, hd(one.networks), laptop.id, 9000)
      run_jobs()
      three = tenant!("https://three.example")
      attach!(three, laptop, hd(one.networks), %{label: "third"})
      shape_only!(one, laptop)
      service!(one.credential, hd(one.networks), laptop.id, 9001)
      run_jobs()

      [first, second, third] = for tenant <- [one, two, three], do: claim(tenant, laptop)
      assert {first.stored_world, first.stored_config} == {nil, nil}
      assert second.stored_world < third.stored_world
      assert second.stored_config < third.stored_config

      rows = fn -> for row <- kept(laptop), do: Map.delete(row, :at) end

      refilled = fn ->
        Repo.delete_all(TenantRevision)
        Repo.delete_all(TenantRevisionMark)
        TenantRevisions.fill_all()
        rows.()
      end

      numbers = fn ->
        for {status, body} <- readable(one, laptop, restamp: false) do
          {status, get_in(body, ["world", "revision"]), get_in(body, ["config", "revision"])}
        end
      end

      appended = rows.()
      read = numbers.()
      assert refilled.() == appended

      # The first tenant's stored numbers end at what the second's claim
      # counted: a change of shape alone after it took no number.
      own = for %{tenant_id: id, document: :world, number: n} <- appended, id == one.id, do: n
      assert second.stored_world in own
      assert Enum.max(own) < third.stored_world

      dated = fn claim, at ->
        Repo.update_all(from(c in NodeClaim, where: c.id == ^claim.id), set: [claimed_at: at])
      end

      # The third's claim dated a microsecond before the second's.
      dated.(third, DateTime.add(second.claimed_at, -1, :microsecond))
      assert refilled.() == appended
      assert numbers.() == read

      # And both dated before the claim the device was enrolled by, which is
      # still the first: it recorded nothing, and they did.
      dated.(second, DateTime.add(first.claimed_at, -1, :second))
      dated.(third, DateTime.add(first.claimed_at, -2, :second))
      assert NodeClaims.enroller(laptop.id) == {:ok, one.id}
      assert refilled.() == appended
      assert numbers.() == read
    end

    # A claim made before the claim recorded what was stored has no such
    # numbers. Its line is by date: a revision dated before the claim was
    # made. One dated the very instant of the claim is from after it.
    test "numbers by the date of a claim that recorded nothing, the instant of the claim counted as after it",
         %{one: one} do
      laptop = join!(one, %{label: "laptop", claim_expires_in: 180 * @day})
      reach!(one, %{node_id: laptop.id, service_id: one.web, expires_at: in_an_hour()})
      run_jobs()
      shape_only!(one, laptop)
      two = tenant!("https://two.example")
      attach!(two, laptop, hd(one.networks), %{label: "work", claim_expires_in: 90 * @day})
      [_before, _policied, plain] = shape_only!(one, laptop)
      restamp!(laptop)

      # As an earlier release left the claims: nothing recorded. The first's
      # is dated before every revision, and the second's the instant of the
      # last World but one.
      line = Repo.get_by!(WorldRevision, node_id: laptop.id, revision: plain - 1)
      [first, second] = claims(laptop)

      for {claim, at} <- [{first, ~U[2025-12-31 00:00:00.000000Z]}, {second, line.at}] do
        Repo.update_all(from(c in NodeClaim, where: c.id == ^claim.id),
          set: [claimed_at: at, stored_world: nil, stored_config: nil]
        )
      end

      Repo.delete_all(TenantRevision)
      Repo.delete_all(TenantRevisionMark)
      TenantRevisions.fill_all()
      mine = for row <- worlds(numbers(laptop), one), do: {row.number, row.stored_revision}

      # Every World dated before the claim by its stored number, the changes
      # of shape alone among them. The two from its instant on are changes of
      # shape alone, and are no number.
      assert mine == for(n <- 1..(plain - 2), do: {n, n})

      # The second did not enroll the device: it counts from 1 by its cut,
      # whatever the dates say, and none of those is a number of its own.
      assert [{1, named}] =
               for(row <- worlds(numbers(laptop), two), do: {row.number, row.stored_revision})

      assert named > 1
      recounts_the_same(laptop)

      # A revision stored while its date is before such a claim is appended
      # as a fill numbers it: by its stored number, a change of shape alone
      # too. Here the claim is dated a year on.
      Repo.update_all(from(c in NodeClaim, where: c.id == ^second.id),
        set: [claimed_at: ~U[2027-12-31 00:00:00.000000Z]]
      )

      Repo.delete_all(TenantRevision)
      Repo.delete_all(TenantRevisionMark)
      TenantRevisions.fill_all()
      [_before, policied, again] = shape_only!(one, laptop)
      assert complete?(laptop)

      assert for(row <- worlds(numbers(laptop), one), do: {row.number, row.stored_revision}) ==
               for(n <- 1..again, do: {n, n})

      assert policied == again - 1
      recounts_the_same(laptop)
    end

    # An appended revision that is from before such a claim takes its stored
    # number, and not the next after the tenant's last row: the two differ
    # where the row before it was numbered by another rule.
    test "appends a revision from before a claim that recorded nothing by its stored number, whatever row is before it",
         %{one: one} do
      laptop = join!(one, %{label: "laptop", claim_expires_in: 180 * @day})
      reach!(one, %{node_id: laptop.id, service_id: one.web, expires_at: in_an_hour()})
      run_jobs()
      two = tenant!("https://two.example")
      attach!(two, laptop, hd(one.networks), %{label: "work"})
      [first, second] = claims(laptop)

      # Nothing recorded, the first dated before every revision and the
      # second a year on.
      for {claim, at} <- [
            {first, ~U[2025-12-31 00:00:00.000000Z]},
            {second, ~U[2027-12-31 00:00:00.000000Z]}
          ] do
        Repo.update_all(from(c in NodeClaim, where: c.id == ^claim.id),
          set: [claimed_at: at, stored_world: nil, stored_config: nil]
        )
      end

      Repo.delete_all(TenantRevision)
      Repo.delete_all(TenantRevisionMark)
      TenantRevisions.fill_all()

      mine = fn ->
        for row <- worlds(numbers(laptop), one), do: {row.number, row.stored_revision}
      end

      newest = latest(WorldRevision, laptop).revision
      assert newest > 1
      assert mine.() == for(n <- 1..newest, do: {n, n})

      # As another rule might have left them: the newest stored World is no
      # number of the first's.
      assert {1, _} =
               Repo.delete_all(
                 from(row in TenantRevision,
                   where: row.node_id == ^laptop.id and row.tenant_id == ^one.id,
                   where: row.document == :world and row.number == ^newest
                 )
               )

      [^newest, policied, again] = shape_only!(one, laptop)

      assert mine.() ==
               for(n <- 1..(newest - 1), do: {n, n}) ++ [{policied, policied}, {again, again}]
    end

    # Rows written while the line was the first document that names the
    # other tenant: a change of shape alone after a claim that was not yet
    # written into the device has a number. They stay, and the numbers go on
    # from them.
    test "goes on from rows numbered past a claim by the rule before this one, and no fill writes them again",
         %{one: one} do
      laptop = join!(one, %{label: "laptop", claim_expires_in: 180 * @day})
      reach!(one, %{node_id: laptop.id, service_id: one.web, expires_at: in_an_hour()})
      run_jobs()
      two = tenant!("https://two.example")
      material = Map.take(mint!(two, %{label: "work"}), ~w(enrollment_id nonce))

      assert {200, _attached} =
               as_device(laptop, hd(one.networks), :post, "/overlay/enroll/attach", material)

      call!(two.credential, :delete, "/nodes/#{laptop.id}", 200, %{reason: "left"})
      [_before, policied, plain] = shape_only!(one, laptop)
      assert complete?(laptop)

      assert Enum.map(worlds(numbers(laptop), one), & &1.stored_revision) ==
               Enum.to_list(1..(policied - 1))

      # As that rule kept them: every stored World a number of the first's.
      for stored <- [policied, plain] do
        world = Repo.get_by!(WorldRevision, node_id: laptop.id, revision: stored)

        Repo.insert!(%TenantRevision{
          node_id: laptop.id,
          tenant_id: one.id,
          document: :world,
          number: stored,
          stored_revision: stored,
          at: world.at
        })
      end

      assert {200, %{"world" => %{"revision" => ^plain}}} = world(one, laptop)
      kept = numbers(laptop)
      TenantRevisions.fill_all()
      assert numbers(laptop) == kept

      # A change of shape alone is no number now, its next change is the next
      # one, and every number up to it answers.
      shape_only!(one, laptop)
      assert {200, %{"world" => %{"revision" => ^plain}}} = world(one, laptop)
      service!(one.credential, hd(one.networks), laptop.id, 9100)
      run_jobs()
      next = plain + 1
      assert {200, %{"world" => %{"revision" => ^next}}} = world(one, laptop)
      assert complete?(laptop)

      for number <- 1..next do
        assert {200, %{"world" => %{"revision" => ^number}}} = world(one, laptop, number)
      end

      assert Enum.take(numbers(laptop), length(kept)) == kept or
               MapSet.subset?(MapSet.new(kept), MapSet.new(numbers(laptop)))
    end

    # The claim takes the render lock to count what is stored, and it is the
    # last lock its transaction takes, as the order has it.
    test "is claimed by a second tenant under the render lock, taken after every other of its transaction",
         %{one: one} do
      laptop = join!(one, %{label: "laptop", claim_expires_in: 180 * @day})
      run_jobs()
      two = tenant!("https://two.example")
      material = Map.take(mint!(two, %{label: "work"}), ~w(enrollment_id nonce))
      test = self()
      handler = {__MODULE__, :locks, System.unique_integer([:positive])}

      :telemetry.attach(
        handler,
        [:sixnet, :repo, :query],
        fn _event, _measurements, %{query: query} = metadata, _config ->
          if self() == test and query =~ "advisory_xact_lock",
            do: send(test, {handler, metadata.params})
        end,
        nil
      )

      assert {200, _attached} =
               as_device(laptop, hd(one.networks), :post, "/overlay/enroll/attach", material)

      :telemetry.detach(handler)
      keys = handler |> drained([]) |> List.flatten() |> Enum.filter(&is_binary/1) |> Enum.uniq()
      assert ("node_events:" <> laptop.id) in keys
      assert List.last(keys) == "overlay:render", inspect(keys)
    end

    # A device one tenant has is pruned to its newest revisions, and what is
    # left is read by its stored numbers. They stay its numbers when a second
    # tenant claims it: they are not counted again from 1.
    test "keeps the stored numbers of what is left of a device pruned before a second claimed it",
         %{one: one} do
      laptop = join!(one, %{label: "laptop", claim_expires_in: 180 * @day})
      reach!(one, %{node_id: laptop.id, service_id: one.web, expires_at: in_an_hour()})
      run_jobs()
      shape_only!(one, laptop)
      service!(one.credential, hd(one.networks), laptop.id, 9000)
      run_jobs()
      restamp!(laptop)

      assert {:ok, %{world_revisions: pruned}} =
               Store.prune_revisions(Repo, DateTime.add(DateTime.utc_now(), 1, :day))

      assert pruned > 0
      [{200, %{"world" => %{"revision" => alone}}} | by_number] = read = readable(one, laptop)
      assert alone > 1
      assert {404, _pruned} = hd(by_number)

      two = tenant!("https://two.example")
      material = Map.take(mint!(two, %{label: "work"}), ~w(enrollment_id nonce))

      assert {200, _attached} =
               as_device(laptop, hd(one.networks), :post, "/overlay/enroll/attach", material)

      same = fn -> assert readable(one, laptop) == originated(read) end
      same.()
      run_jobs()
      assert complete?(laptop)
      same.()
      recounts_the_same(laptop)
      same.()

      service!(one.credential, hd(one.networks), laptop.id, 9100)
      run_jobs()
      assert {200, %{"world" => %{"revision" => next}}} = world(one, laptop)
      assert next == alone + 1
    end

    test "numbers no change of shape alone once a second has claimed it, though each revision until then was a number",
         %{one: one} do
      laptop = join!(one, %{label: "laptop", claim_expires_in: 180 * @day})
      reach!(one, %{node_id: laptop.id, service_id: one.web, expires_at: in_an_hour()})
      run_jobs()

      # The second's claim and a change of the first's are stored as one
      # revision, and so are the second's letting go and another change of
      # the first's. Each changes what the first reads, so each is a number.
      two = tenant!("https://two.example")
      material = Map.take(mint!(two, %{label: "work"}), ~w(enrollment_id nonce))

      assert {200, _attached} =
               as_device(laptop, hd(one.networks), :post, "/overlay/enroll/attach", material)

      service!(one.credential, hd(one.networks), laptop.id, 9000)
      run_jobs()
      call!(two.credential, :delete, "/nodes/#{laptop.id}", 200, %{reason: "left"})
      service!(one.credential, hd(one.networks), laptop.id, 9100)
      run_jobs()
      assert complete?(laptop)

      newest = latest(WorldRevision, laptop).revision

      assert Enum.map(worlds(kept(laptop), one), &{&1.number, &1.stored_revision}) ==
               for(n <- 1..newest, do: {n, n})

      # The second has claimed the device, and no stored World names its
      # network now. A change of shape alone is no number.
      [^newest, _policied, plain] = shape_only!(one, laptop)
      assert plain == newest + 2
      assert complete?(laptop)
      assert {200, %{"world" => %{"revision" => ^newest}}} = world(one, laptop)
      recounts_the_same(laptop)
    end

    # A policy on the tenant's second network that draws no rule for the
    # device is put and taken away. Each changes the shape of the device's
    # World and nothing in it. Answers the World's stored numbers before, with
    # the policy and without it again.
    defp shape_only!(tenant, laptop) do
      second = List.last(tenant.networks)

      %{"address" => box} =
        call!(tenant.credential, :get, "/networks/#{second}/nodes/#{tenant.other_server}", 200)

      policy =
        ~s({"hosts": {"box": "#{box}"}, "acls": [{"action": "accept", "proto": "tcp", ) <>
          ~s("src": ["box"], "dst": ["box:9000"]}]})

      before = latest(WorldRevision, laptop).revision
      call!(tenant.credential, :put, "/networks/#{second}/policy", 200, %{policy: policy})
      run_jobs()
      policied = latest(WorldRevision, laptop).revision
      call!(tenant.credential, :delete, "/networks/#{second}/policy", 200)
      run_jobs()
      plain = latest(WorldRevision, laptop).revision
      assert [policied, plain] == [before + 1, before + 2]
      [before, policied, plain]
    end

    # Each answer with the config's own `origin` on each of its places.
    defp originated(answers) do
      for answer <- answers do
        case answer do
          {200, %{"config" => %{"rendered" => %{"origin" => origin, "grants" => grants}}} = body} ->
            grants = Enum.map(grants, &Map.put(&1, "origin", origin))
            {200, body |> put_in(["config", "rendered", "grants"], grants) |> ranged()}

          {200, body} ->
            {200, ranged(body)}

          other ->
            other
        end
      end
    end

    # The World as a tenant reads it of a device two tenants have: its rules
    # by ranges of ports, under the version that shape is. Ports next to each
    # other are one range. A rule that was stored by ranges is as it was.
    defp ranged(%{"world" => %{"rendered" => %{"filters" => rules} = world} = read} = body) do
      rules =
        for rule <- rules do
          case Map.pop(rule, "ports") do
            {nil, rule} -> rule
            {ports, rule} -> Map.put(rule, "port_ranges", runs(ports))
          end
        end

      world = %{world | "filters" => rules, "renderer_version" => 2}
      %{body | "world" => %{read | "rendered" => world, "renderer_version" => 2}}
    end

    defp ranged(body), do: body

    # [22, 8080, 8081, 8082] as [[22, 22], [8080, 8082]].
    defp runs(ports) do
      ports
      |> Enum.sort()
      |> Enum.uniq()
      |> Enum.chunk_while(
        nil,
        fn
          port, nil -> {:cont, [port, port]}
          port, [first, last] when port == last + 1 -> {:cont, [first, port]}
          port, run -> {:cont, run, [port, port]}
        end,
        fn
          nil -> {:cont, nil}
          run -> {:cont, run, nil}
        end
      )
    end

    # The answers a tenant is given for the device: the newest, and these
    # numbers.
    defp sampled(tenant, laptop) do
      restamp!(laptop)

      {200, %{"world" => %{"revision" => worlds}, "config" => %{"revision" => configs}}} =
        current = world(tenant, laptop)

      numbers = Enum.uniq([1, 2, div(configs, 2), configs - 1, configs, worlds, configs + 1])
      [current | for(number <- numbers, number > 0, do: world(tenant, laptop, number))]
    end

    # A tenant that changes a device two hundred times can do it in seconds.
    # What it reads must then still not move with the other tenant's claim.
    for {reader, moves} <- [{:one, :two}, {:two, :one}] do
      test "reads the same to #{reader} once it has changed it two hundred times itself, whatever #{moves}'s claim then does",
           ctx do
        reader = Map.fetch!(ctx, unquote(reader))
        moves = Map.fetch!(ctx, unquote(moves))
        %{laptop: laptop} = ctx
        home = hd(reader.networks)

        for port <- 9001..9110 do
          id = service!(reader.credential, home, laptop.id, port)
          run_jobs()
          call!(reader.credential, :delete, "/networks/#{home}/services/#{id}", 200)
          run_jobs()
        end

        [_worlds, configs] = written(laptop)
        assert configs > 220
        before = sampled(reader, laptop)
        [{200, %{"config" => %{"revision" => own}}} | _numbered] = before
        assert own > 220
        seen = health(reader)["stale_config_revisions"]

        for step <- [&lapse!/2, &renew!/2, &lapse!/2, &renew!/2] do
          step.(moves, laptop)
          assert written(laptop) |> List.last() > configs
          assert sampled(reader, laptop) == before
          assert health(reader)["stale_config_revisions"] == seen
        end
      end
    end

    # However many revisions the other tenant's changes have stored: past the
    # two hundred a read once went back, and well past them.
    #
    # The one that goes to 1,050 takes about three minutes, so it is tagged
    # `:long` and left out of the default run (`test_helper.exs`). Run it
    # after a change to how a tenant's revisions are kept or read:
    #
    #     mix test --only long test/sixnet_web/api/claim_expiry_test.exs
    for {reader, moves, past} <- [{:two, :one, 1_050}, {:one, :two, 220}, {:two, :one, 220}] do
      if past > 500, do: @tag(:long)
      @tag timeout: 900_000, ownership_timeout: 900_000
      test "reads the same to #{reader}, is not behind to it and costs it the same, #{past} revisions of #{moves}'s lapses and renewals on",
           ctx do
        reader = Map.fetch!(ctx, unquote(reader))
        moves = Map.fetch!(ctx, unquote(moves))
        %{laptop: laptop} = ctx
        past = unquote(past)

        # The device was last seen an hour ago, after every config so far.
        ago = &DateTime.add(DateTime.utc_now(), -&1, :second)
        Sixnet.OverlayFixtures.presence_fixture(Repo.get!(Node, laptop.id))

        Repo.update_all(from(row in NodePresence, where: row.node_id == ^laptop.id),
          set: [last_seen_at: ago.(3_600)]
        )

        before = sampled(reader, laptop)
        {seen, health_cost} = queries(fn -> health(reader)["stale_config_revisions"] end)
        assert seen == []
        {_read, cost} = queries(fn -> world(reader, laptop) end)

        same! = fn ->
          assert sampled(reader, laptop) == before

          assert queries(fn -> health(reader)["stale_config_revisions"] end) ==
                   {seen, health_cost}

          assert {_read, ^cost} = queries(fn -> world(reader, laptop) end)
        end

        Stream.repeatedly(fn ->
          lapse!(moves, laptop)
          renew!(moves, laptop)
          least = laptop |> written() |> Enum.min()
          # Each cycle around the two hundredth revision and the last, and
          # every twentieth between.
          if least in 190..230 or least > past - 20 or rem(least, 40) < 4, do: same!.()
          least
        end)
        |> Enum.find(&(&1 > past))

        same!.()
        assert complete?(laptop)
      end
    end

    defp queries(fun) do
      test = self()
      handler = {__MODULE__, System.unique_integer([:positive])}

      :telemetry.attach(
        handler,
        [:sixnet, :repo, :query],
        fn _event, _measurements, _metadata, _config ->
          if self() == test, do: send(test, handler)
        end,
        nil
      )

      result = fun.()
      :telemetry.detach(handler)
      {result, count(handler, 0)}
    end

    defp count(handler, counted) do
      receive do
        ^handler -> count(handler, counted + 1)
      after
        0 -> counted
      end
    end

    # A device that has not fetched a config this tenant changed, which the
    # other tenant has too.
    defp behind!(tenant, laptop) do
      ago = &DateTime.add(DateTime.utc_now(), -&1, :second)
      aged!(laptop, ago.(7_200))
      Sixnet.OverlayFixtures.presence_fixture(Repo.get!(Node, laptop.id))

      Repo.update_all(from(row in NodePresence, where: row.node_id == ^laptop.id),
        set: [last_seen_at: ago.(3_600)]
      )

      service!(tenant.credential, hd(tenant.networks), laptop.id, 9000)
      run_jobs()
    end

    test "costs a network's health the same reads, however many such devices are behind", ctx do
      %{one: one, two: two, laptop: laptop} = ctx
      others = for label <- ~w(second third fourth), do: shared!(one, two, label)
      stale = fn health -> Enum.map(health["stale_config_revisions"], & &1["node_id"]) end

      behind!(two, laptop)
      {health, for_one} = queries(fn -> health(two) end)
      assert stale.(health) == [laptop.id]

      for other <- others, do: behind!(two, other)
      {health, for_four} = queries(fn -> health(two) end)
      assert Enum.sort(stale.(health)) == Enum.sort([laptop.id | Enum.map(others, & &1.id)])

      assert for_four == for_one
    end

    test "is at home with the first tenant again once that one renews", ctx do
      %{one: one, two: two, laptop: laptop} = ctx
      home = config(laptop, hd(one.networks))["gateway"]

      lapse!(one, laptop)
      moved = config(laptop, hd(two.networks))["gateway"]
      refute moved == home

      renew!(one, laptop)
      assert config(laptop, hd(one.networks))["gateway"] == home
    end

    test "has an expiry each tenant sets for itself, and neither sets the other's", ctx do
      %{one: one, two: two, laptop: laptop} = ctx
      held = claim(one, laptop)

      # What two sends moves two's claim and nothing of one's.
      assert %{"claim_expires_at" => @past, "claim_lapsed" => true} =
               set(two, laptop, %{expires_at: @past, shorten: true})

      assert %{"claim_expires_at" => nil} = set(two, laptop, %{expires_at: nil})
      run_jobs()

      assert claim(one, laptop) == held
      assert node(one, laptop)["claim_expires_at"] == DateTime.to_iso8601(held.expires_at)
      assert node(two, laptop)["claim_expires_at"] == nil
    end

    test "cannot be renewed or expired by a tenant that does not have it", ctx do
      %{one: one, two: two, laptop: laptop} = ctx
      stranger = tenant!("https://three.example")
      lapse!(one, laptop)
      claims = {claim(one, laptop), claim(two, laptop)}
      events = kinds(laptop)

      for body <- [
            %{expires_at: in_days(180)},
            %{expires_at: nil},
            %{expires_at: @past, shorten: true}
          ] do
        assert %{"error" => "not_found"} = set(stranger, laptop, body, 404)
      end

      # Nor by one that let it go.
      call!(two.credential, :delete, "/nodes/#{laptop.id}", 200, %{reason: "left"})
      run_jobs()
      released = kinds(laptop)
      assert %{"error" => "not_found"} = set(two, laptop, %{expires_at: in_days(180)}, 404)

      assert kinds(laptop) == released
      assert released -- events == ["claim_ended"]
      assert claim(one, laptop) == elem(claims, 0)
      assert %{"claim_lapsed" => true} = node(one, laptop)
    end
  end

  describe "a rebuild from the stream" do
    defp claims(laptop) do
      Repo.all(from(c in NodeClaim, where: c.node_id == ^laptop.id, order_by: c.claimed_at))
      |> Enum.map(&Map.drop(Map.from_struct(&1), [:__meta__, :inserted_at, :updated_at]))
    end

    defp damage!(laptop) do
      Repo.update_all(from(c in NodeClaim, where: c.node_id == ^laptop.id),
        set: [expires_at: ~U[1999-01-01 00:00:00.000000Z], lapsed_at: nil]
      )
    end

    test "written since: gives each claim the expiry and the lapse it had", ctx do
      %{one: one} = ctx
      two = tenant!("https://two.example")
      laptop = join!(one, %{label: "laptop", claim_expires_in: 180 * @day})
      attach!(two, laptop, hd(one.networks))

      # Joined with one, lapsed and recorded, renewed, then lapsed again and
      # not yet recorded. Two's never had one.
      lapse!(one, laptop)
      assert {:ok, %{lapsed: 1}} = ClaimExpirySweeper.sweep()
      renew!(one, laptop)
      lapse!(one, laptop)

      assert ~w(claimed claimed claim_expiry_set claim_lapsed claim_expiry_set claim_expiry_set) ==
               Enum.filter(kinds(laptop), &String.starts_with?(&1, "claim"))

      before = claims(laptop)

      assert [%{expires_at: %DateTime{}, lapsed_at: nil}, %{expires_at: nil, lapsed_at: nil}] =
               before

      damage!(laptop)
      refute claims(laptop) == before

      {:ok, _rebuilt} = Ledger.rebuild(NodeEvent.ledger_spec(), laptop.id)
      assert claims(laptop) == before

      # And with the lapse recorded.
      assert {:ok, %{lapsed: 1}} = ClaimExpirySweeper.sweep()
      recorded = claims(laptop)
      assert [%{lapsed_at: %DateTime{}}, %{lapsed_at: nil}] = recorded
      damage!(laptop)
      {:ok, _rebuilt} = Ledger.rebuild(NodeEvent.ledger_spec(), laptop.id)
      assert claims(laptop) == recorded
    end

    test "written before: gives each claim no expiry, as it had", ctx do
      %{one: one} = ctx
      laptop = join!(one)

      # The stream of a device that joined before any of this: no expiry on
      # its `claimed`, and neither of the two new kinds.
      [claimed] =
        Repo.all(from(e in NodeEvent, where: e.node_id == ^laptop.id and e.kind == "claimed"))

      refute Map.has_key?(claimed.payload, "expires_at")
      assert said(laptop, "claim_expiry_set") + said(laptop, "claim_lapsed") == 0

      before = claims(laptop)
      assert [%{expires_at: nil, lapsed_at: nil}] = before
      damage!(laptop)

      {:ok, _rebuilt} = Ledger.rebuild(NodeEvent.ledger_spec(), laptop.id)
      assert claims(laptop) == before
      assert {:ok, %{lapsed: 0}} = ClaimExpirySweeper.sweep(~U[2999-01-01 00:00:00.000000Z])
    end
  end
end
