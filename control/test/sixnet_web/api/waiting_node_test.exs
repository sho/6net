defmodule SixnetWeb.Api.WaitingNodeTest do
  @moduledoc """
  A node that cannot be rendered whole, because a network it is in has no
  gateway for the moment, and a path of its that ends meanwhile
  (`Sixnet.Overlay.RenderWorker`, `:awaiting_gateway`). Over HTTP as the
  tenant and as the head, with the jobs run by hand.
  """

  # Not async, for the reason `Sixnet.Overlay.NodeLedgerTest` is not.
  use SixnetWeb.ConnCase, async: false
  use Oban.Testing, repo: Sixnet.Repo

  import Ecto.Query

  import Sixnet.AccountsFixtures, only: [machine_fixture: 1, system_org_fixture: 0]
  import Sixnet.OverlayFixtures, only: [overlay_scope_fixture: 0, platform_scope: 1]
  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.Render.Store
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.Platform
  alias Sixnet.Overlay.ReachGrant
  alias Sixnet.Overlay.ReachGrants
  alias Sixnet.Overlay.ReachGrantSweeper
  alias Sixnet.Overlay.RenderMark
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Overlay.Services
  alias Sixnet.Repo
  alias Sixnet.Tenants
  alias SixnetWeb.OverlayRouter

  @day 86_400
  @past "2020-01-01T00:00:00.000000Z"

  setup do
    platform!()
    one = tenant!("https://one.example")
    %{one: one, laptop: join!(one)}
  end

  ## A tenant, its networks and what is in them

  # Two networks and a person in both. A server in the first, which listens
  # on 22 and 8080, and one in the second, which the second network's policy
  # lets the person reach: by its address on 9000, and by its tag on 9100.
  defp tenant!(origin) do
    {:ok, tenant, credential} =
      Tenants.create("tenant-#{System.unique_integer([:positive])}", login_origin: origin)

    [first, second] = [network!(credential), network!(credential)]
    person = UUIDv7.generate()
    handle = "ada-#{System.unique_integer([:positive])}@example.com"
    call!(credential, :put, "/people/#{person}", 200, %{label: "Ada", handle: handle})
    for network <- [first, second], do: call!(credential, :put, members(network, person), 200)
    server = machine_node!(credential, first)
    other_server = machine_node!(credential, second)

    tenant = %{
      id: tenant.id,
      credential: credential,
      networks: [first, second],
      person: person,
      handle: handle,
      server: server,
      web: service!(credential, first, server, 8080),
      ssh: service!(credential, first, server, 22, "ssh"),
      other_server: other_server
    }

    call!(credential, :put, "/networks/#{second}/nodes/#{other_server}/tags", 200, %{
      tags: ["tag:db"]
    })

    policy!(tenant, [:host, :tag])
    run_jobs()
    tenant
  end

  defp members(network, person), do: "/networks/#{network}/members/#{person}"

  # The second network's policy, with these of its two rules.
  defp policy!(tenant, rules) do
    second = List.last(tenant.networks)

    %{"address" => box} =
      call!(tenant.credential, :get, "/networks/#{second}/nodes/#{tenant.other_server}", 200)

    acls =
      Enum.map(rules, fn
        :host ->
          ~s({"action": "accept", "proto": "tcp", "src": ["group:eng"], "dst": ["box:9000"]})

        :tag ->
          ~s({"action": "accept", "proto": "tcp", "src": ["group:eng"], "dst": ["tag:db:9100"]})
      end)

    policy = """
    {
      "groups": {"group:eng": ["#{tenant.handle}"]},
      "tagOwners": {"tag:db": ["*"]},
      "hosts": {"box": "#{box}"},
      "acls": [#{Enum.join(acls, ", ")}]
    }
    """

    call!(tenant.credential, :put, "/networks/#{second}/policy", 200, %{policy: policy})
  end

  defp mint!(tenant, body, person) do
    path = members(hd(tenant.networks), person) <> "/enrollments"
    %{"enrollment" => material} = call!(tenant.credential, :post, path, 201, body)
    material
  end

  # A person's device, joined with this enrolment body. The tenant's first
  # person's, unless it is another's.
  defp join!(tenant, body \\ %{label: "laptop"}, person \\ nil) do
    material = mint!(tenant, body, person || tenant.person)
    laptop = Map.put(register!(material), :credential, nil)
    run_jobs()
    exchange = Map.take(material, ~w(enrollment_id nonce))

    assert {200, %{"node_credential" => credential}} =
             as_device(laptop, hd(tenant.networks), :post, "/overlay/enroll/exchange", exchange)

    %{laptop | credential: credential}
  end

  defp attach!(tenant, laptop, from, body \\ %{label: "work laptop"}) do
    material = Map.take(mint!(tenant, body, tenant.person), ~w(enrollment_id nonce))
    assert {200, _attached} = as_device(laptop, from, :post, "/overlay/enroll/attach", material)
    run_jobs()
  end

  defp run_jobs,
    do: Oban.drain_queue(queue: :overlay, with_recursion: true, with_safety: false)

  # One call from the device at its address in this network, as the gateway
  # forwards it.
  defp as_device(laptop, network, method, path, body) do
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

  ## What a node is given, and what a tenant reads of it

  defp id(%{id: id}), do: id
  defp id(id) when is_binary(id), do: id

  defp head_world(node), do: as_head(:get, "/world/#{Repo.get!(Node, id(node)).head_node_id}")

  # Both documents of a node as the tenant reads them, whole.
  defp world(tenant, network, node),
    do: call!(tenant.credential, :get, "/networks/#{network}/nodes/#{id(node)}/world", 200)

  defp outcome(node), do: Repo.get!(RenderMark, id(node)).outcome

  # The version the node's newest World is stored under, and the one the
  # document says it is of.
  defp versions(node) do
    %{renderer_version: stored, rendered: rendered} = Store.latest_world(id(node))
    {stored, rendered["renderer_version"]}
  end

  defp check(tenant, network, from, to, port) do
    query = URI.encode_query(%{from: id(from), to: id(to), port: port})
    call!(tenant.credential, :get, "/networks/#{network}/check?#{query}", 200)
  end

  defp reach!(tenant, network, body) do
    %{"id" => id} = call!(tenant.credential, :post, "/networks/#{network}/reach", 201, body)
    id
  end

  # These networks' gateways are away, or back, and every node in them is
  # rendered.
  defp gateway!(networks, status) do
    Repo.update_all(
      from(service in NodeService,
        where: service.organization_id in ^networks and service.kind == :gateway
      ),
      set: [status: status]
    )

    for network <- networks, do: {:ok, _jobs} = RenderWorker.enqueue_organization(network)
    run_jobs()
  end

  ## A path with the laptop at one end

  # `network` is the one the path is in, `from` and `to` its ends, `port` its
  # port, and `via` the network each end is read through. `end!` ends it and
  # `again!` grants it once more. `gone` is what a World that had it is
  # without: rules, as `{source, destination, port}` with `:any` for every
  # source. `unplaced` are the addresses that end with it: no record resolves
  # to one, and the node that had one has it and its name there no more.
  # `leaves` is an end that is in no network once it has ended. `also` are
  # networks whose gateways must be away too for both its ends to wait.
  defp path!(%{one: one, laptop: laptop}, :outward, kind)
       when kind in [:revoke, :expire, :unserve] do
    [first, _second] = one.networks
    body = %{node_id: laptop.id, service_id: one.ssh, expires_at: in_an_hour()}
    # One more between the same two nodes, which shares the rule.
    reach!(one, first, %{body | service_id: one.web})
    id = reach!(one, first, body)

    %{
      network: first,
      from: laptop.id,
      to: one.server,
      port: 22,
      via: %{laptop.id => first, one.server => first},
      gone: [{address!(first, laptop.id), address!(first, one.server), 22}],
      end!: fn -> end!(one, first, kind, id, one.ssh) end,
      again!: fn ->
        service = if kind == :unserve, do: service!(one.credential, first, one.server, 22, "ssh")
        reach!(one, first, %{body | service_id: service || one.ssh})
      end
    }
  end

  defp path!(%{one: one, laptop: laptop}, :inward, kind)
       when kind in [:revoke, :expire, :unserve] do
    [first, _second] = one.networks
    own = service!(one.credential, first, laptop.id, 3000)
    body = %{node_id: one.server, service_id: own, expires_at: in_an_hour()}
    id = reach!(one, first, body)
    # With the listener go the gateway's path to it and the server's.
    source = if kind == :unserve, do: :any, else: address!(first, one.server)

    %{
      network: first,
      from: one.server,
      to: laptop.id,
      port: 3000,
      via: %{laptop.id => first, one.server => first},
      gone: [{source, address!(first, laptop.id), 3000}],
      end!: fn -> end!(one, first, kind, id, own) end,
      again!: fn ->
        service = if kind == :unserve, do: service!(one.credential, first, laptop.id, 3000)
        reach!(one, first, %{body | service_id: service || own})
      end
    }
  end

  # The second network's policy draws two paths to its server, and one of
  # them goes: the one by address when the policy is edited, the one by tag
  # when the server loses the tag.
  defp path!(%{one: one, laptop: laptop}, :outward, kind) when kind in [:policy, :tag] do
    [_first, second] = one.networks
    port = if kind == :policy, do: 9000, else: 9100
    tags = "/networks/#{second}/nodes/#{one.other_server}/tags"

    {end!, again!} =
      case kind do
        :policy ->
          {fn -> policy!(one, [:tag]) end, fn -> policy!(one, [:host, :tag]) end}

        :tag ->
          {fn -> call!(one.credential, :put, tags, 200, %{tags: []}) end,
           fn -> call!(one.credential, :put, tags, 200, %{tags: ["tag:db"]}) end}
      end

    %{
      network: second,
      from: laptop.id,
      to: one.other_server,
      port: port,
      via: %{laptop.id => second, one.other_server => second},
      gone: [{address!(second, laptop.id), address!(second, one.other_server), port}],
      end!: end!,
      again!: again!
    }
  end

  # Another person's device, whose claim lapses. It is at the other end of a
  # path either way round.
  defp path!(%{one: one, laptop: laptop}, direction, :lapse) do
    [first, _second] = one.networks
    other = UUIDv7.generate()

    call!(one.credential, :put, "/people/#{other}", 200, %{
      label: "Bob",
      handle: "bob@example.com"
    })

    call!(one.credential, :put, members(first, other), 200)
    peer = join!(one, %{label: "second", claim_expires_in: 180 * @day}, other)
    expiry = "/nodes/#{peer.id}/claim-expiry"

    {from, to, port} =
      case direction do
        :outward -> {laptop.id, peer.id, 3100}
        :inward -> {peer.id, laptop.id, 3000}
      end

    service = service!(one.credential, first, to, port)
    reach!(one, first, %{node_id: from, service_id: service, expires_at: in_an_hour()})

    %{
      network: first,
      from: from,
      to: to,
      port: port,
      via: %{laptop.id => first, peer.id => first},
      gone: [{address!(first, from), address!(first, to), port}],
      leaves: peer.id,
      end!: fn ->
        call!(one.credential, :put, expiry, 200, %{expires_at: @past, shorten: true})
      end,
      again!: fn ->
        soon = DateTime.utc_now() |> DateTime.add(180 * @day) |> DateTime.to_iso8601()
        call!(one.credential, :put, expiry, 200, %{expires_at: soon})
      end
    }
  end

  # A third network of the tenant's exports a database to the first, whose
  # policy lets the person reach it. The link between the two is revoked.
  defp path!(%{one: one, laptop: laptop}, :outward, :link) do
    [first, _second] = one.networks
    partner = network!(one.credential)
    database = machine_node!(one.credential, partner)
    place_gateway!(one.credential, partner)
    slug = fn network -> call!(one.credential, :get, "/networks/#{network}", 200)["slug"] end

    call!(one.credential, :put, "/networks/#{partner}/policy", 200, %{
      policy: """
      {
        "tagOwners": {"tag:shared": ["*"]},
        "exports": [{"to": "#{slug.(first)}", "dst": ["tag:shared"], "ip": ["tcp:5432"]}]
      }
      """
    })

    call!(one.credential, :put, "/networks/#{partner}/nodes/#{database}/tags", 200, %{
      tags: ["tag:shared"]
    })

    link! = fn ->
      %{"token" => token} =
        call!(one.credential, :post, "/networks/#{partner}/links", 201, %{
          consumer_slug: slug.(first)
        })

      call!(one.credential, :post, "/networks/#{first}/links/accept", 200, %{token: token})
    end

    link!.()

    call!(one.credential, :put, "/networks/#{first}/policy", 200, %{
      policy: """
      {
        "grants": [
          {"src": ["#{one.handle}"], "dst": ["link:#{slug.(partner)}/*"], "ip": ["tcp:5432"]}
        ]
      }
      """
    })

    run_jobs()
    guest = address!(first, database)

    %{
      network: first,
      from: laptop.id,
      to: database,
      port: 5432,
      via: %{laptop.id => first, database => partner},
      also: [partner],
      gone: [{address!(first, laptop.id), guest, 5432}],
      unplaced: [guest],
      end!: fn ->
        %{"outgoing" => links} = call!(one.credential, :get, "/networks/#{partner}/links", 200)
        [%{"id" => link}] = Enum.filter(links, &(&1["status"] == "active"))

        call!(one.credential, :delete, "/networks/#{partner}/links/#{link}", 200)
      end,
      again!: link!
    }
  end

  defp end!(tenant, network, :revoke, id, _service),
    do: call!(tenant.credential, :delete, "/networks/#{network}/reach/#{id}", 200)

  defp end!(tenant, network, :unserve, _id, service),
    do: call!(tenant.credential, :delete, "/networks/#{network}/services/#{service}", 200)

  # Its time passes, and the minute's sweep finds it.
  defp end!(_tenant, _network, :expire, id, _service) do
    past = DateTime.add(DateTime.utc_now(), -60)
    Repo.update_all(from(reach in ReachGrant, where: reach.id == ^id), set: [expires_at: past])
    assert {:ok, %{expired: 1}} = ReachGrantSweeper.sweep()
  end

  # The networks whose gateways go away: another of the tenant's own than the
  # path's, another tenant's that has the laptop too, or the path's own, which
  # both its ends wait for.
  defp away!(%{one: one}, path, :another_of_its_own), do: one.networks -- [path.network]

  defp away!(%{one: one, laptop: laptop}, _path, :another_tenants) do
    two = tenant!("https://two.example")
    attach!(two, laptop, hd(one.networks))
    two.networks
  end

  defp away!(_ctx, path, :the_paths_own), do: [path.network | Map.get(path, :also, [])]

  # Whether a World lets the path through.
  defp lets?(rendered, %{gone: [{_source, to, port} | _]} = path) do
    from = address!(path.network, path.from)

    Enum.any?(rendered["filters"], fn rule ->
      rule["src"] == from <> "/128" and rule["dst"] == to <> "/128" and port in ports(rule)
    end)
  end

  defp ports(%{"ports" => ports}), do: ports

  defp ports(%{"port_ranges" => ranges}),
    do: Enum.flat_map(ranges, fn [a, b] -> Enum.to_list(a..b) end)

  # A World as it was read, without the path and under its next number.
  defp without(rendered, path) do
    filters =
      Enum.flat_map(rendered["filters"], fn rule ->
        Enum.reduce(path.gone, [rule], fn gone, rules -> Enum.flat_map(rules, &less(&1, gone)) end)
      end)

    unplaced = Map.get(path, :unplaced, [])

    {addresses, names} =
      rendered["addresses"]
      |> Enum.zip(rendered["names"])
      |> Enum.reject(fn {address, _name} -> address in unplaced end)
      |> Enum.unzip()

    Map.merge(rendered, %{
      "addresses" => addresses,
      "names" => names,
      "filters" => filters,
      "dns" => Enum.reject(rendered["dns"], &(&1["addr"] in unplaced)),
      "revision" => rendered["revision"] + 1
    })
  end

  # Both documents of a node as it holds them once these networks' gateways
  # are away. The way a gateway has to a service is the gateway's
  # (`Sixnet.Overlay.Render`, "A default path to a service is the
  # gateway's"), and a network with no gateway has none: the World is
  # without each rule from one of those gateways, under its next number
  # where it had one. Nothing else of it changes, and the config is the one
  # it had.
  defp gatewayless(%{"world" => %{"rendered" => rendered} = world} = documents, networks) do
    gateway = Platform.gateway_node().id
    gateways = for network <- networks, do: address!(network, gateway) <> "/128"

    case Enum.split_with(rendered["filters"], &(&1["src"] in gateways)) do
      {[], _all} ->
        documents

      {_from_a_gateway, kept} ->
        revision = world["revision"] + 1
        rendered = %{rendered | "filters" => kept, "revision" => revision}
        %{documents | "world" => %{world | "rendered" => rendered, "revision" => revision}}
    end
  end

  defp less(%{"src" => source, "dst" => to} = rule, {from, gone_to, port}) do
    key = if Map.has_key?(rule, "ports"), do: "ports", else: "port_ranges"
    gone = if key == "ports", do: port, else: [port, port]

    cond do
      to != gone_to <> "/128" or (from != :any and source != from <> "/128") -> [rule]
      rule[key] == [gone] -> []
      true -> [Map.update!(rule, key, &List.delete(&1, gone))]
    end
  end

  describe "a node that waits for a gateway loses a path when the path ends:" do
    for {direction, kind, how} <- [
          {:outward, :revoke, "one it holds is revoked"},
          {:outward, :expire, "one it holds runs out"},
          {:outward, :unserve, "the listener one it holds leads to is removed"},
          {:outward, :policy, "the policy that draws one from it is edited"},
          {:outward, :tag, "the node one from it leads to loses its tag"},
          {:outward, :link, "the link one from it crosses is revoked"},
          {:outward, :lapse, "the claim on the device one from it leads to lapses"},
          {:inward, :revoke, "one to it is revoked"},
          {:inward, :expire, "one to it runs out"},
          {:inward, :unserve, "its own listener is removed"},
          {:inward, :lapse, "the claim on the device one to it comes from lapses"}
        ],
        {who, whose} <- [
          another_of_its_own: "another network of its tenant's",
          another_tenants: "another tenant's network",
          the_paths_own: "the path's own network, as the other end does"
        ] do
      test "#{how}, while it waits for the gateway of #{whose}", ctx do
        %{one: one, laptop: laptop} = ctx
        path = path!(ctx, unquote(direction), unquote(kind))
        away = away!(ctx, path, unquote(who))
        run_jobs()
        ends = [path.from, path.to]
        read = fn -> Map.new(ends, &{&1, world(one, path.via[&1], &1)}) end
        allowed? = fn -> check(one, path.network, path.from, path.to, path.port)["allowed"] end

        before = read.()
        for id <- ends, do: assert(lets?(before[id]["world"]["rendered"], path), "#{id}")
        assert allowed?.()

        # The gateways go, and a node goes on holding what it held, but for
        # the way a gateway that is away had to its services.
        gateway!(away, :declared)
        waiting = Enum.filter(ends, &(outcome(&1) == :awaiting_gateway))
        assert laptop.id in waiting
        if unquote(who) == :the_paths_own, do: assert(waiting == ends)
        held = read.()
        assert held == Map.new(before, fn {id, whole} -> {id, gatewayless(whole, away)} end)
        for id <- ends, do: assert(lets?(held[id]["world"]["rendered"], path), "#{id}")

        # The path ends. Whatever ends it queues a render of each end with
        # it, and that render is what takes the path out.
        path.end!.()
        for id <- waiting, do: assert_enqueued(worker: RenderWorker, args: %{node_id: id})
        run_jobs()
        refute allowed?.()
        ended = read.()

        for id <- ends do
          was = held[id]
          now = ended[id]
          refute lets?(now["world"]["rendered"], path), "#{id}"

          cond do
            # An end that is in no network any more has nothing.
            id == path[:leaves] ->
              assert outcome(id) == :closed

              assert %{"addresses" => [], "names" => [], "filters" => []} =
                       now["world"]["rendered"]

            # The World it held, less the path, as its next number. Its
            # config is the one it had.
            id in waiting ->
              assert outcome(id) == :awaiting_gateway
              assert now["world"]["rendered"] == without(was["world"]["rendered"], path), "#{id}"
              assert now["world"]["revision"] == was["world"]["revision"] + 1
              assert now["config"] == was["config"]
              assert {version, version} = versions(id)

            true ->
              assert outcome(id) == :rendered
          end
        end

        # What the head serves the laptop is without it too.
        refute lets?(head_world(laptop), path)

        # Granted again while it waits, the path does not come back to a
        # node that is not rendered whole.
        path.again!.()
        run_jobs()
        assert allowed?.()
        for id <- waiting, do: assert(read.()[id] == ended[id], "#{id}")

        # The gateways are back, and so is the path, at both its ends.
        gateway!(away, :approved)

        for id <- ends do
          assert outcome(id) == :rendered
          assert lets?(read.()[id]["world"]["rendered"], path), "#{id}"
        end
      end
    end
  end

  describe "a node that waits for a gateway loses a network that closes:" do
    # The gateway it waits for is another tenant's: closing a network puts
    # the gateways of the tenant's other networks back where they were.
    for {who, whose} <- [another_tenants: "another tenant's network"] do
      test "its address there, its name and every rule, while it waits for the gateway of #{whose}",
           ctx do
        %{one: one, laptop: laptop} = ctx
        [first, _second] = one.networks
        path = path!(ctx, :outward, :revoke)
        away = away!(ctx, path, unquote(who))
        run_jobs()
        there = address!(first, laptop.id)

        names? = fn world ->
          Jason.encode!(Map.take(world, ~w(addresses filters dns))) =~ there
        end

        gateway!(away, :declared)
        held = head_world(laptop)
        assert outcome(laptop) == :awaiting_gateway
        assert lets?(held, path) and names?.(held)

        call!(one.credential, :put, "/networks/#{first}/closure", 200)
        assert_enqueued(worker: RenderWorker, args: %{node_id: laptop.id})
        run_jobs()

        closed = head_world(laptop)
        assert outcome(laptop) == :awaiting_gateway
        refute names?.(closed)
        assert closed["revision"] == held["revision"] + 1
        assert length(closed["addresses"]) == length(held["addresses"]) - 1
        assert length(closed["names"]) == length(held["names"]) - 1
        assert closed["filters"] == Enum.reject(held["filters"], &(Jason.encode!(&1) =~ there))
        unread = ~w(addresses names filters dns revision)
        assert Map.drop(closed, unread) == Map.drop(held, unread)

        # The node whose only network it was has nothing.
        assert outcome(one.server) == :closed
        assert %{"addresses" => [], "filters" => []} = head_world(one.server)

        # Open again while it waits, the network does not come back to it.
        call!(one.credential, :delete, "/networks/#{first}/closure", 200)
        run_jobs()
        assert head_world(laptop) == closed

        # The gateways are back, and it is in the network again.
        gateway!(away, :approved)
        assert outcome(laptop) == :rendered
        assert names?.(head_world(laptop))
      end
    end
  end

  describe "a node that waits for a gateway keeps the way to it" do
    # The second network's policy lets the person reach these, each a name
    # with a port: `box` is the server there and `door` the gateway.
    defp doors!(one, acls) do
      [_first, second] = one.networks

      door =
        address!(
          second,
          Repo.get_by!(NodeService, organization_id: second, kind: :gateway).node_id
        )

      call!(one.credential, :put, "/networks/#{second}/policy", 200, %{
        policy:
          Jason.encode!(%{
            "groups" => %{"group:eng" => [one.handle]},
            "hosts" => %{"box" => address!(second, one.other_server), "door" => door},
            "acls" =>
              Enum.map(
                acls,
                &%{"action" => "accept", "proto" => "tcp", "src" => ["group:eng"], "dst" => [&1]}
              )
          })
      })

      run_jobs()
    end

    # The ports a node's World lets the laptop through to an address on.
    defp ports_to(node, from, to) do
      for %{"src" => src, "dst" => dst} = rule <- head_world(node)["filters"],
          src == from <> "/128" and dst == to <> "/128",
          port <- ports(rule),
          uniq: true,
          do: port
    end

    # A World as a release before no policy opened anything at the gateway
    # left it: with the rule a policy of the time drew from the laptop to the
    # gateway's address, for tcp on the port, beside the rule to the
    # listener, and in the order a render writes its rules. Stored for each
    # node as its newest.
    defp drawn_by_an_earlier_release!(nodes, from, to, port) do
      drawn = %{
        "src" => from <> "/128",
        "dst" => to <> "/128",
        "protos" => [6],
        "port_ranges" => [[port, port]]
      }

      for node <- nodes do
        %{renderer_version: version, rendered: rendered} = Store.latest_world(id(node))
        refute drawn in rendered["filters"]

        filters =
          Enum.sort_by(
            [drawn | rendered["filters"]],
            &{&1["src"], &1["dst"], &1["protos"] || [], &1["port_ranges"]}
          )

        {:ok, _stored} =
          Store.put_world(Repo, id(node), version, %{rendered | "filters" => filters})
      end

      :ok
    end

    test "while the gateway has its place in the network, and loses it when that place is ended",
         %{one: one, laptop: laptop} do
      [_first, second] = one.networks
      run_jobs()
      gateway = Grants.gateway_service(second)
      there = address!(second, gateway.node_id)
      rules = fn world -> Enum.filter(world["filters"], &(Jason.encode!(&1) =~ there)) end
      records = fn world -> Enum.filter(world["dns"], &(&1["addr"] == there)) end

      held = head_world(laptop)
      assert [%{"dst" => to}] = rules.(held)
      assert to == there <> "/128"
      assert [%{"name" => _the_platforms}] = records.(held)

      # Its listener is not approved any more. A render now has no rule to
      # it and no record of it, and the node keeps both.
      gateway!([second], :declared)
      assert outcome(laptop) == :awaiting_gateway
      assert head_world(laptop) == held

      # The gateway is out of the network.
      place = Repo.get_by!(NodeGrant, node_id: gateway.node_id, organization_id: second)
      {:ok, _ended} = Grants.deactivate(Actor.system(:test), place, "test")
      assert_enqueued(worker: RenderWorker, args: %{node_id: laptop.id})
      run_jobs()

      assert outcome(laptop) == :awaiting_gateway

      assert head_world(laptop) ==
               Map.merge(held, %{
                 "filters" => held["filters"] -- rules.(held),
                 "dns" => held["dns"] -- records.(held),
                 "revision" => held["revision"] + 1
               })
    end

    # The way to the gateway is its listener's port. No policy opens anything
    # else at the gateway's address, and one that asks is drawn at neither
    # end. A World that an earlier release stored may hold what a policy of
    # the time drew there: it is a path like another, and goes at both ends
    # with the next render, though the node waits and the address is spared.
    test "and loses a rule an earlier release's policy drew to the gateway's address",
         %{one: one, laptop: laptop} do
      [_first, second] = one.networks
      gateway = Grants.gateway_service(second)
      there = address!(second, gateway.node_id)
      here = address!(second, laptop.id)
      network = Repo.get!(Network, second)

      allowed? = fn ->
        match?({:allowed, _}, Overlay.check(network, laptop.id, gateway.node_id, 9999, "tcp"))
      end

      admits? = fn node -> 9999 in ports_to(node, here, there) end

      doors!(one, ["box:9000", "door:9999"])
      refute admits?.(laptop) or admits?.(gateway.node_id) or allowed?.()
      listener = ports_to(laptop, here, there)
      assert gateway.port in listener

      drawn_by_an_earlier_release!([laptop, gateway.node_id], here, there, 9999)
      assert admits?.(laptop) and admits?.(gateway.node_id)

      gateway!([second], :declared)
      assert outcome(laptop) == :awaiting_gateway
      assert outcome(gateway.node_id) == :awaiting_gateway
      refute allowed?.()

      refute admits?.(laptop), "the laptop's World still lets it reach the gateway on 9999"
      refute admits?.(gateway.node_id), "the gateway's World still admits the laptop on 9999"

      # The way to the listener is as it was held, at both.
      assert ports_to(laptop, here, there) == listener
      assert ports_to(gateway.node_id, here, there) == listener
    end

    # A gateway is moved by removing its listener from one node and placing
    # one on another. The node that had it may keep its place, and what is
    # kept to its address is the port it listened on and no other.
    test "and of a gateway that is moved to another node keeps the port it listened on, until the other is there",
         %{one: one, laptop: laptop} do
      [_first, second] = one.networks
      old = Grants.gateway_service(second)
      there = address!(second, old.node_id)
      here = address!(second, laptop.id)
      records = fn node -> Enum.filter(head_world(node)["dns"], &(&1["addr"] == there)) end

      # The policy asks for a port at the gateway and is given none there. A
      # World of an earlier release may hold it.
      doors!(one, ["door:9999"])
      assert ports_to(laptop, here, there) == [old.port]
      drawn_by_an_earlier_release!([laptop, old.node_id], here, there, 9999)
      assert Enum.sort(ports_to(laptop, here, there)) == Enum.sort([old.port, 9999])
      assert [%{"name" => "sixnet.internal"}] = records.(laptop)

      # The node that had the listener is now a machine of the platform's
      # that is not the gateway here, and a policy gives nothing at one. So
      # the port the policy asks for goes at once, though the policy still
      # asks for it, and the listener's port is what is kept.
      {:ok, _removed} = Services.remove(Actor.system(:test), old, "moved")
      run_jobs()
      assert outcome(laptop) == :awaiting_gateway
      assert ports_to(laptop, here, there) == [old.port]
      assert ports_to(old.node_id, here, there) == [old.port]
      assert [%{"name" => "sixnet.internal"}] = records.(laptop)

      assert Repo.get_by!(NodeGrant, node_id: old.node_id, organization_id: second).status ==
               :active

      doors!(one, [])
      assert outcome(laptop) == :awaiting_gateway
      assert ports_to(laptop, here, there) == [old.port]
      assert ports_to(old.node_id, here, there) == [old.port]

      assert [%{"name" => "sixnet.internal"}] = records.(laptop)

      # The gateway is on another node, and the laptop is rendered whole:
      # nothing of its World leads to the node that had the listener.
      platform = platform_scope(overlay_scope_fixture())
      machine = machine_fixture(%{organization: system_org_fixture()})

      {:ok, new} =
        Overlay.enroll_node(platform, %{
          name: "gateway-moved",
          machine_id: machine.id,
          head_node_id: "hn-gw-moved"
        })

      {:ok, _placed} = Overlay.place_gateway(platform, new, Repo.get!(Network, second))
      run_jobs()

      assert outcome(laptop) == :rendered
      assert ports_to(laptop, here, there) == []
      assert records.(laptop) == []

      assert [%{"name" => "sixnet.internal"}] =
               Enum.filter(head_world(laptop)["dns"], &(&1["addr"] == address!(second, new.id)))
    end

    # A record is kept for the gateway's address, and for no other in the
    # network that waits. A linked node's guest address there is live for as
    # long as the link is, whatever the two policies say.
    test "and loses the record and the rule of a linked node when neither policy draws the path any more",
         %{one: one, laptop: laptop} = ctx do
      path = path!(ctx, :outward, :link)
      [first, _second] = one.networks
      [partner] = path.also
      [guest] = path.unplaced
      slug = call!(one.credential, :get, "/networks/#{first}", 200)["slug"]
      named = fn node -> Enum.filter(head_world(node)["dns"], &(&1["addr"] == guest)) end

      assert [_record] = named.(laptop)
      assert lets?(head_world(laptop), path)

      gateway!([first], :declared)
      assert outcome(laptop) == :awaiting_gateway
      assert [_record] = named.(laptop)

      call!(one.credential, :put, "/networks/#{partner}/policy", 200, %{
        policy:
          Jason.encode!(%{
            "tagOwners" => %{"tag:shared" => ["*"]},
            "exports" => [%{"to" => slug, "dst" => ["tag:shared"], "ip" => ["tcp:5433"]}]
          })
      })

      call!(one.credential, :put, "/networks/#{first}/policy", 200, %{policy: "{}"})
      run_jobs()

      # The link stands, and so does the guest's place.
      assert Repo.get_by!(NodeGrant, node_id: path.to, organization_id: first).status == :active
      assert outcome(laptop) == :awaiting_gateway
      refute lets?(head_world(laptop), path)
      assert named.(laptop) == []
      refute Jason.encode!(head_world(laptop)["filters"]) =~ guest
    end

    # Only the gateway it waits for is kept without a render to go by. Its
    # path to the gateway of a network that has one is a path like another.
    test "and loses its path to a gateway it does not wait for when that path ends",
         %{one: one, laptop: laptop} do
      [first, second] = one.networks
      run_jobs()
      [here, there] = for network <- [first, second], do: Grants.gateway_service(network)

      to = fn world, gateway ->
        address = address!(gateway.organization_id, gateway.node_id) <> "/128"
        Enum.filter(world["filters"], &(&1["dst"] == address))
      end

      gateway!([second], :declared)
      held = head_world(laptop)
      assert outcome(laptop) == :awaiting_gateway
      assert [_rule] = to.(held, here)
      assert [_rule] = to.(held, there)

      path =
        Repo.get_by!(ReachGrant, grantee_node_id: laptop.id, service_id: here.id, status: :active)

      {:ok, _revoked} = ReachGrants.revoke(Actor.system(:test), path, "test")
      run_jobs()

      assert outcome(laptop) == :awaiting_gateway

      assert head_world(laptop) ==
               Map.merge(held, %{
                 "filters" => held["filters"] -- to.(held, here),
                 "revision" => held["revision"] + 1
               })
    end
  end

  describe "a node with no place left" do
    # Its last grant is ended and nothing has lapsed or closed, which leaves
    # the node active and in no network: `Sixnet.Overlay.deactivate_address/3`
    # does that, and so does a provider's node losing its place a step before
    # its exports. No call of `/api/v1` does: ending a person's last
    # membership or removing a machine revokes the node.
    defp unplace!(node, networks) do
      for network <- networks do
        grant = Repo.get_by!(NodeGrant, node_id: id(node), organization_id: network)
        {:ok, _ended} = Grants.deactivate(Actor.system(:test), grant, "test")
      end
    end

    # A tenant that takes a person out of every network does not leave the
    # person's device like this. The device is removed.
    test "is not what a device is left as when its person is taken out of every network",
         %{one: one, laptop: laptop} do
      [first, second] = one.networks
      run_jobs()
      head = Repo.get!(Node, laptop.id).head_node_id

      call!(one.credential, :delete, members(first, one.person), 200)
      run_jobs()
      assert Repo.get!(Node, laptop.id).status == :active
      assert [_one_address] = head_world(laptop)["addresses"]

      call!(one.credential, :delete, members(second, one.person), 200)
      run_jobs()
      assert Repo.get!(Node, laptop.id).status == :revoked
      {:ok, changes} = Store.changes_since(0, limit: 10_000)

      assert %{kind: "removed"} =
               changes |> Enum.filter(&(&1.node_id == laptop.id)) |> List.last()

      secret = Application.get_env(:sixnet, Sixnet.Overlay)[:head_shared_secret]

      conn =
        build_conn()
        |> put_req_header("authorization", "Bearer " <> secret)
        |> get("/overlay/head/world/#{head}")

      assert json_response(conn, 404) == %{"error" => "removed"}
    end

    for {peer, title} <- [rendered: "is rendered whole", waiting: "waits for a gateway"] do
      test "has no address, name or rule in its World, and neither has a peer that #{title}",
           %{one: one, laptop: laptop} do
        [first, second] = one.networks
        own = service!(one.credential, first, laptop.id, 3000)
        reach!(one, first, %{node_id: laptop.id, service_id: one.ssh, expires_at: in_an_hour()})
        reach!(one, first, %{node_id: one.server, service_id: own, expires_at: in_an_hour()})
        run_jobs()

        held = head_world(laptop)
        its = held["addresses"]
        assert length(its) == 2

        names? = fn node ->
          Enum.any?(its, &(Jason.encode!(head_world(node)["filters"]) =~ &1))
        end

        assert names?.(one.server)

        if unquote(peer) == :waiting do
          gateway!([first], :declared)
          assert outcome(one.server) == :awaiting_gateway
          assert names?.(one.server)
        end

        unplace!(laptop, [first, second])
        assert_enqueued(worker: RenderWorker, args: %{node_id: laptop.id})
        assert_enqueued(worker: RenderWorker, args: %{node_id: one.server})
        run_jobs()

        # The World it held, with nothing of any network in it. The rest is
        # as it was held: this is a cut, and no new document.
        assert outcome(laptop) == :ungranted
        left = head_world(laptop)

        assert left ==
                 Map.merge(held, %{
                   "addresses" => [],
                   "names" => [],
                   "dns" => [],
                   "filters" => [],
                   "revision" => left["revision"]
                 })

        assert left["revision"] > held["revision"]
        assert {version, version} = versions(laptop)

        # It is the head's node still, with a World to fetch, and was not
        # removed from it.
        assert Repo.get!(Node, laptop.id).status == :active
        {:ok, changes} = Store.changes_since(0, limit: 10_000)
        last = changes |> Enum.filter(&(&1.node_id == laptop.id)) |> List.last()
        assert {last.kind, last.world_revision} == {"world", left["revision"]}

        # No peer has a rule that names an address it had.
        refute names?.(one.server)

        assert outcome(one.server) ==
                 if(unquote(peer) == :waiting, do: :awaiting_gateway, else: :rendered)

        # Rendered again, it is written nothing.
        {:ok, _jobs} = RenderWorker.enqueue([laptop.id])
        run_jobs()
        assert head_world(laptop) == left
      end
    end
  end

  describe "what makes a node wait:" do
    # A network has no gateway when it is made. It is given one with the
    # first place in it, so a tenant that puts a person in a network it has
    # just made does not make the person's device wait.
    for {who, whose} <- [its_own: "its tenant", another_tenants: "another tenant of it"] do
      test "not a network #{whose} has just made and put its person in", ctx do
        %{one: one, laptop: laptop} = ctx

        maker =
          case unquote(who) do
            :its_own ->
              one

            :another_tenants ->
              two = tenant!("https://two.example")
              attach!(two, laptop, hd(one.networks))
              two
          end

        run_jobs()
        held = head_world(laptop)

        made = network!(maker.credential)
        assert Grants.gateway_service(made) == nil
        call!(maker.credential, :put, members(made, maker.person), 200)
        run_jobs()

        assert %{status: :approved} = Grants.gateway_service(made)
        assert outcome(laptop) == :rendered
        assert head_world(laptop)["addresses"] -- held["addresses"] == [address!(made, laptop.id)]
      end
    end

    # The gateway in a network is the platform's, and nothing the tenant
    # calls takes it away or puts another in its place.
    test "not a call of the tenant's on the gateway its network has", %{one: one, laptop: laptop} do
      [first, _second] = one.networks
      gateway = Grants.gateway_service(first)

      assert %{"kind" => "gateway"} =
               call!(one.credential, :get, "/networks/#{first}/services/#{gateway.id}", 200)

      for {method, path, body, status} <- [
            {:delete, "/services/#{gateway.id}", %{}, 404},
            {:put, "/services/#{gateway.id}/approval", %{}, 404},
            {:put, "/nodes/#{gateway.node_id}/services/443", %{kind: "api"}, 404},
            {:put, "/nodes/#{gateway.node_id}/tags", %{tags: []}, 404},
            {:delete, "/nodes/#{gateway.node_id}", %{}, 404},
            {:put, "/nodes/#{one.server}/services/443", %{kind: "gateway"}, 422}
          ] do
        conn = call(one.credential, method, "/networks/#{first}" <> path, body)
        assert conn.status == status, "#{method} #{path}: #{conn.status} #{conn.resp_body}"
      end

      run_jobs()
      assert %{id: id, status: :approved} = Grants.gateway_service(first)
      assert id == gateway.id
      for node <- [laptop, one.server], do: assert(outcome(node) in [:rendered, :unchanged])
    end
  end

  # The routes a device calls through a gateway, as the gateway forwards
  # them: with the device's address in the network as the peer. A call is
  # answered by what the device is, and not by whether it waits.
  describe "a device that waits is answered on the routes it calls through a gateway:" do
    test "its config, its heartbeat and an enrolment's description, as before, at its address in either network",
         ctx do
      %{one: one, laptop: laptop} = ctx
      [first, second] = one.networks
      two = tenant!("https://two.example")
      material = Map.take(mint!(two, %{label: "work"}, two.person), ~w(enrollment_id nonce))
      path = path!(ctx, :outward, :revoke)
      run_jobs()

      calls = fn ->
        for network <- [first, second] do
          %{
            config: as_device(laptop, network, :get, "/overlay/self/config", %{}),
            presence: as_device(laptop, network, :post, "/overlay/self/presence", %{}),
            described: as_device(laptop, network, :post, "/overlay/enroll/describe", material)
          }
        end
      end

      before = calls.()

      for answers <- before do
        assert {200, %{"grants" => [_place | _], "revision" => _number}} = answers.config
        assert {204, nil} = answers.presence
        assert {200, %{"enrollment_id" => _described}} = answers.described
      end

      # It waits, and a path of its ends: its World is written again without
      # the path.
      held = head_world(laptop)
      gateway!([second], :declared)
      path.end!.()
      run_jobs()
      assert outcome(laptop) == :awaiting_gateway
      assert head_world(laptop)["revision"] == held["revision"] + 1

      assert calls.() == before
    end

    test "and one with no place left is refused at the addresses it had", ctx do
      %{one: one, laptop: laptop} = ctx
      run_jobs()
      had = for network <- one.networks, do: address!(network, laptop.id)

      for network <- one.networks do
        grant = Repo.get_by!(NodeGrant, node_id: laptop.id, organization_id: network)
        {:ok, _ended} = Grants.deactivate(Actor.system(:test), grant, "test")
      end

      run_jobs()
      assert outcome(laptop) == :ungranted
      assert Repo.get!(Node, laptop.id).status == :active

      for address <- had do
        conn =
          Plug.Test.conn(:get, "/overlay/self/config", "{}")
          |> put_req_header("content-type", "application/json")
          |> put_req_header("x-overlay-peer", address)
          |> put_req_header("x-node-capver", "2")
          |> put_req_header("authorization", "Bearer " <> laptop.credential)
          |> OverlayRouter.call(OverlayRouter.init([]))

        assert {conn.status, Jason.decode!(conn.resp_body)} ==
                 {403, %{"error" => "unknown_peer"}}
      end
    end
  end
end
