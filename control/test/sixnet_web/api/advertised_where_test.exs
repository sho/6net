defmodule SixnetWeb.Api.AdvertisedWhereTest do
  @moduledoc """
  A heartbeat's service that says which organization it is for (`org_id` on
  the entry) is declared there and nowhere else, on a device two tenants hold.

  The member can only narrow. Where an entry may be declared, and whether the
  heartbeat is refused, are what they are without it; then every organization
  but the one named is left out. Nothing is withdrawn by it.

  Over HTTP as each tenant and as the device, with the jobs run by hand, as
  `SixnetWeb.Api.SharedDeviceTest` is: neither tenant is special, and each
  case is run both ways.
  """

  # Not async, for the reason `SixnetWeb.Api.SharedDeviceTest` is not.
  use SixnetWeb.ConnCase, async: false
  use Oban.Testing, repo: Sixnet.Repo

  import Ecto.Query
  import ExUnit.CaptureLog
  import Sixnet.OrgLinkFixtures, only: [settle: 0, guest!: 2]
  import Sixnet.OverlayFixtures
  import SixnetWeb.ApiHelpers

  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodePresence
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.NodeServiceEvent
  alias Sixnet.Repo
  alias Sixnet.Tenants
  alias SixnetWeb.OverlayRouter

  @door 7470

  setup do
    previous = Application.get_env(:sixnet, :login_origin)
    Application.put_env(:sixnet, :login_origin, "https://installation.example")

    on_exit(fn ->
      if previous,
        do: Application.put_env(:sixnet, :login_origin, previous),
        else: Application.delete_env(:sixnet, :login_origin)
    end)

    platform!()
    stub_head()
    one = tenant!("https://one.example")
    two = tenant!("https://two.example")

    # One tenant's server, which the other holds as a server of its own too.
    host = join!(one, machine_enrollment!(one))
    assert {200, _attached} = attach(host, machine_enrollment!(two))
    run_jobs()

    %{one: one, two: two, host: host}
  end

  ## Two tenants and a device

  defp tenant!(origin) do
    {:ok, tenant, credential} =
      Tenants.create("tenant-#{System.unique_integer([:positive])}", login_origin: origin)

    network = network!(credential)

    %{
      id: tenant.id,
      credential: credential,
      network: network,
      person: member!(credential, network)
    }
  end

  defp machine_enrollment!(tenant) do
    machine = machine!(tenant.credential, tenant.network)
    path = "/networks/#{tenant.network}/subjects/#{machine}/enrollments"
    %{"enrollment" => material} = call!(tenant.credential, :post, path, 201)
    material
  end

  defp person_enrollment!(tenant) do
    path = "/networks/#{tenant.network}/members/#{tenant.person}/enrollments"
    %{"enrollment" => material} = call!(tenant.credential, :post, path, 201, %{label: "laptop"})
    material
  end

  defp join!(_tenant, material) do
    device = register!(material)
    run_jobs()

    assert {200, %{"node_credential" => credential}} =
             as_device(Map.put(device, :credential, nil), :post, "/overlay/enroll/exchange", %{
               enrollment_id: material["enrollment_id"],
               nonce: material["nonce"]
             })

    Map.put(device, :credential, credential)
  end

  defp attach(device, material),
    do:
      as_device(
        device,
        :post,
        "/overlay/enroll/attach",
        Map.take(material, ~w(enrollment_id nonce))
      )

  defp run_jobs, do: Oban.drain_queue(queue: :overlay, with_recursion: true, with_safety: false)

  defp stub_head do
    Req.Test.stub(Sixnet.Overlay.Head.Client, fn conn ->
      if conn.method == "POST" and conn.request_path == "/api/v1/preauthkey" do
        ordinal = System.unique_integer([:positive, :monotonic])
        key = %{"id" => "pak-#{ordinal}", "key" => "hskey-auth-#{ordinal}"}
        Req.Test.json(conn, %{"preAuthKey" => key})
      else
        Plug.Conn.send_resp(conn, 200, "{}")
      end
    end)
  end

  # One call from the device, as the gateway forwards it.
  defp as_device(device, method, path, body) do
    grant =
      Repo.one!(
        from(g in NodeGrant,
          where: g.node_id == ^device.id,
          order_by: [asc: g.status != :active, asc: g.inserted_at],
          limit: 1
        )
      )

    conn =
      Plug.Test.conn(method, path, Jason.encode!(body))
      |> put_req_header("content-type", "application/json")
      |> put_req_header(
        "x-overlay-peer",
        grant |> Repo.preload(:organization) |> grant_address_string()
      )
      |> put_req_header("x-node-capver", "2")

    conn =
      if device.credential,
        do: put_req_header(conn, "authorization", "Bearer " <> device.credential),
        else: conn

    conn = OverlayRouter.call(conn, OverlayRouter.init([]))
    {conn.status, if(conn.resp_body != "", do: Jason.decode!(conn.resp_body))}
  end

  # One heartbeat that advertises `services`, and what it was answered.
  defp beats(device, services),
    do:
      as_device(device, :post, "/overlay/self/presence", %{version: "0.4.1", services: services})

  defp door(member \\ %{}), do: Map.merge(%{kind: "vmrunner", port: @door}, member)

  # The networks the device has a live service of the kind in, and its state
  # in each.
  defp declared(device, kind \\ "vmrunner") do
    Repo.all(
      from(s in NodeService,
        where: s.node_id == ^device.id and s.kind == ^kind and s.status != :removed,
        select: {s.organization_id, s.status}
      )
    )
    |> Map.new()
  end

  defp events(device) do
    Repo.all(
      from(e in NodeServiceEvent,
        join: s in NodeService,
        on: s.id == e.node_service_id,
        where: s.node_id == ^device.id,
        order_by: e.id,
        select: {s.organization_id, e.kind}
      )
    )
  end

  defp presence(device), do: Repo.get_by!(NodePresence, node_id: device.id).services

  # Each case that names an organization is a test for either tenant, so that
  # neither is the one it works for.
  @sides [{:one, :two}, {:two, :one}]

  # Tests log from `warning` up, and the line is written at `info`.
  defp logged(fun) do
    Logger.put_module_level(Sixnet.Overlay.Services, :info)

    try do
      capture_log([level: :info], fun)
    after
      Logger.delete_module_level(Sixnet.Overlay.Services)
    end
  end

  ## Where it is declared

  test "a door that names no organization is declared in both, as it always was", ctx do
    assert {204, nil} = beats(ctx.host, [door()])

    assert declared(ctx.host) ==
             %{ctx.one.network => :declared, ctx.two.network => :declared}
  end

  for {here, there} <- @sides do
    test "a door that names tenant #{here}'s is declared there and not in tenant #{there}'s",
         ctx do
      here = ctx[unquote(here)]
      there = ctx[unquote(there)]

      assert {204, nil} = beats(ctx.host, [door(%{org_id: here.network})])
      assert declared(ctx.host) == %{here.network => :declared}
      refute is_map_key(declared(ctx.host), there.network)

      # The heartbeat is kept as it was sent, the member with it.
      assert presence(ctx.host) == [
               %{"kind" => "vmrunner", "port" => @door, "org_id" => here.network}
             ]

      # Again, and nothing more: the next beat finds it standing.
      before = events(ctx.host)
      assert {204, nil} = beats(ctx.host, [door(%{org_id: here.network})])
      assert events(ctx.host) == before

      # The tenant it names approves it; the other has nothing to approve.
      [%{"id" => id}] = services(here, ctx.host)
      assert services(there, ctx.host) == []
      call!(here.credential, :put, "/networks/#{here.network}/services/#{id}/approval", 200)
      assert declared(ctx.host) == %{here.network => :approved}
    end
  end

  defp services(tenant, device) do
    answer = call!(tenant.credential, :get, "/networks/#{tenant.network}/services", 200)
    for %{"node_id" => node} = service <- answer["services"], node == device.id, do: service
  end

  test "an id in capitals, or null, is read: the one it names, and not said at all", ctx do
    assert {204, nil} = beats(ctx.host, [door(%{org_id: String.upcase(ctx.two.network)})])
    assert declared(ctx.host) == %{ctx.two.network => :declared}

    assert {204, nil} = beats(ctx.host, [door(%{org_id: nil})])

    assert declared(ctx.host) ==
             %{ctx.one.network => :declared, ctx.two.network => :declared}
  end

  test "an organization the device has no place in: nothing is declared, the heartbeat is " <>
         "taken and kept, and a line is logged",
       ctx do
    # One of the same tenant's, one of another's, and one nobody has.
    elsewhere = network!(ctx.one.credential)
    third = tenant!("https://three.example")

    for nowhere <- [elsewhere, third.network, UUIDv7.generate()] do
      log = logged(fn -> assert {204, nil} = beats(ctx.host, [door(%{org_id: nowhere})]) end)

      assert declared(ctx.host) == %{}
      assert events(ctx.host) == []
      assert presence(ctx.host) == [%{"kind" => "vmrunner", "port" => @door, "org_id" => nowhere}]
      assert log =~ "advertised vmrunner for organization #{nowhere}"
      assert log =~ ctx.host.id
    end
  end

  # The lines that say what a heartbeat left out.
  defp left_out(fun),
    do:
      fun
      |> logged()
      |> String.split("\n")
      |> Enum.filter(&(&1 =~ "where it may not be declared"))

  test "what is left out is logged when it changes, and not on every beat", ctx do
    [nowhere, elsewhere] = for _ <- 1..2, do: network!(ctx.one.credential)
    beat = fn services -> left_out(fn -> assert {204, nil} = beats(ctx.host, services) end) end
    first = [door(%{org_id: nowhere})]

    assert [line] = beat.(first)
    assert line =~ "node #{ctx.host.id} advertised vmrunner for organization #{nowhere}, where"
    assert beat.(first) == []
    assert beat.(first) == []

    # Another organization, and then the first again: each is a change.
    assert [line] = beat.([door(%{org_id: elsewhere})])
    assert line =~ "organization #{elsewhere}"
    assert [_line] = beat.(first)

    # One more left out is a change, said whole; the same two the other way
    # round is none.
    relay = %{kind: "egress", port: 8443, org_id: elsewhere}
    assert [line] = beat.([relay | first])

    assert line =~
             "advertised egress for organization #{elsewhere}, vmrunner for organization #{nowhere}, where"

    assert beat.(first ++ [relay]) == []

    # A beat that leaves out nothing says nothing, and what is left out after
    # it is news; so it is after a beat that advertises nothing at all.
    for between <- [[door(%{org_id: ctx.one.network})], []] do
      assert beat.(between) == []
      assert [_line] = beat.(first)
      assert beat.(first) == []
    end
  end

  test "what one node leaves out is news though another left out the same", ctx do
    other = join!(ctx.one, machine_enrollment!(ctx.one))
    services = [door(%{org_id: network!(ctx.one.credential)})]

    for host <- [ctx.host, other] do
      assert [line] = left_out(fn -> assert {204, nil} = beats(host, services) end)
      assert line =~ "node #{host.id} advertised"
    end

    for host <- [ctx.host, other],
        do: assert(left_out(fn -> assert {204, nil} = beats(host, services) end) == [])
  end

  test "what is left out is said when a place ends, though the heartbeat is the same", ctx do
    services = [door(%{org_id: ctx.two.network})]
    beat = fn -> left_out(fn -> assert {204, nil} = beats(ctx.host, services) end) end
    assert beat.() == []

    Repo.update_all(
      from(g in NodeGrant,
        where: g.node_id == ^ctx.host.id and g.organization_id == ^ctx.two.network
      ),
      set: [status: :inactive]
    )

    assert [line] = beat.()
    assert line =~ "organization #{ctx.two.network}"
    assert beat.() == []
  end

  test "a heartbeat that leaves out hundreds writes one line, which names twenty", ctx do
    services = for port <- 1..300, do: door(%{port: port, org_id: UUIDv7.generate()})
    beat = fn -> left_out(fn -> assert {204, nil} = beats(ctx.host, services) end) end

    assert [line] = beat.()
    assert length(String.split(line, "vmrunner for organization ")) == 21
    assert line =~ " and 280 more, where"
    assert beat.() == []
  end

  test "a service left out does not keep what comes after it from being declared", ctx do
    nowhere = door(%{org_id: UUIDv7.generate()})
    assert {204, nil} = beats(ctx.host, [nowhere, %{kind: "egress", port: 8443}])
    assert declared(ctx.host) == %{}

    assert declared(ctx.host, "egress") ==
             %{ctx.one.network => :declared, ctx.two.network => :declared}
  end

  test "a port that is none is refused, whichever organization the entry names, or none", ctx do
    refused = {422, %{"error" => "invalid_request"}}
    third = tenant!("https://three.example")

    # The last three are past what the column holds.
    for port <- [-1, 0, 65_536, 70_000, 2 ** 31, 2 ** 63, -(2 ** 31) - 1],
        member <- [
          %{},
          %{org_id: nil},
          %{org_id: ctx.one.network},
          %{org_id: ctx.two.network},
          %{org_id: third.network},
          %{org_id: UUIDv7.generate()},
          %{org_id: "acme"}
        ] do
      entry = door(Map.put(member, :port, port))
      assert beats(ctx.host, [entry]) == refused, inspect(entry)
      assert declared(ctx.host) == %{}
    end

    for port <- [1, 65_535],
        do: assert({204, nil} = beats(ctx.host, [door(%{port: port, org_id: UUIDv7.generate()})]))

    # What comes before it in the heartbeat is declared, and what comes after
    # it is not, as it is where the entry names no organization.
    nowhere = door(%{port: 0, org_id: UUIDv7.generate()})
    relay = %{kind: "egress", port: 8443}
    assert beats(ctx.host, [nowhere, relay]) == refused
    assert declared(ctx.host, "egress") == %{}
    assert beats(ctx.host, [relay, nowhere]) == refused
    assert map_size(declared(ctx.host, "egress")) == 2
  end

  test "a member that is no id is refused as a heartbeat whose services cannot be read", ctx do
    {status, answer} = beats(ctx.host, "none")
    assert {status, answer} == {422, %{"error" => "invalid_request"}}

    for member <- [
          "",
          "acme",
          String.slice(ctx.one.network, 0, 35),
          ctx.one.network <> "0",
          String.replace(ctx.one.network, "-", ""),
          "{#{String.slice(ctx.one.network, 0, 34)}}",
          <<0::128>>,
          7,
          true,
          [ctx.one.network],
          %{id: ctx.one.network}
        ] do
      assert {422, %{"error" => "invalid_request"}} == beats(ctx.host, [door(%{org_id: member})]),
             inspect(member)

      assert declared(ctx.host) == %{}
      assert Repo.get_by(NodePresence, node_id: ctx.host.id) == nil
    end
  end

  ## It can only narrow

  describe "on a device that is one tenant's server and a person's laptop in the other" do
    setup ctx do
      host = join!(ctx.one, machine_enrollment!(ctx.one))
      assert {200, _attached} = attach(host, person_enrollment!(ctx.two))
      run_jobs()
      {:ok, host: host}
    end

    test "a door that names no organization is declared where a server's may be", ctx do
      assert {204, nil} = beats(ctx.host, [door()])
      assert declared(ctx.host) == %{ctx.one.network => :declared}
    end

    test "a door that names the organization where it is a person's is declared nowhere, " <>
           "and the heartbeat is taken as it was",
         ctx do
      log =
        logged(fn -> assert {204, nil} = beats(ctx.host, [door(%{org_id: ctx.two.network})]) end)

      assert declared(ctx.host) == %{}
      assert events(ctx.host) == []
      assert log =~ "advertised vmrunner for organization #{ctx.two.network}"

      assert {204, nil} = beats(ctx.host, [door(%{org_id: ctx.one.network})])
      assert declared(ctx.host) == %{ctx.one.network => :declared}
    end
  end

  test "a kind no owner of the device may declare is refused, named or not", ctx do
    laptop = join!(ctx.one, person_enrollment!(ctx.one))
    refused = {422, %{"error" => "kind_refused", "detail" => %{"kind" => "vmrunner"}}}

    assert beats(laptop, [door()]) == refused
    assert beats(laptop, [door(%{org_id: ctx.one.network})]) == refused
    assert beats(laptop, [door(%{org_id: ctx.two.network})]) == refused
    assert declared(laptop) == %{}
  end

  test "of two services one of which names an organization, each is declared where it says",
       ctx do
    services = [door(%{org_id: ctx.two.network}), %{kind: "egress", port: 8443}]
    assert {204, nil} = beats(ctx.host, services)
    assert declared(ctx.host) == %{ctx.two.network => :declared}

    assert declared(ctx.host, "egress") ==
             %{ctx.one.network => :declared, ctx.two.network => :declared}
  end

  test "the member is any kind's: a relay for one organization alone", ctx do
    assert {204, nil} = beats(ctx.host, [%{kind: "egress", port: 8443, org_id: ctx.one.network}])
    assert declared(ctx.host, "egress") == %{ctx.one.network => :declared}
  end

  ## Where it is in an organization by a link

  # A device that is in an organization by a link takes no service there, so
  # it is not among the places a heartbeat declares into
  # (`SixnetWeb.Api.LinkGuestTakesNoServiceTest`). Naming that organization
  # is naming one where the door would not have been declared.
  describe "on a device that tenant one exports to another of its organizations" do
    setup ctx do
      tenant = ctx.one
      consumer = network!(tenant.credential)
      slug = Repo.get!(Network, consumer).slug

      call!(tenant.credential, :put, "/networks/#{tenant.network}/policy", 200, %{
        policy:
          ~s({"tagOwners":{"tag:shared":["*"]},"exports":[{"to":"#{slug}","dst":["tag:shared"],"ip":["tcp:5432"]}]})
      })

      tags = "/networks/#{tenant.network}/nodes/#{ctx.host.id}/tags"
      call!(tenant.credential, :put, tags, 200, %{tags: ["tag:shared"]}, acting(tenant.person))

      %{"link" => %{"id" => link}, "token" => token} =
        call!(tenant.credential, :post, "/networks/#{tenant.network}/links", 201, %{
          consumer_slug: slug
        })

      call!(tenant.credential, :post, "/networks/#{consumer}/links/accept", 200, %{token: token})
      settle()

      # It is there, and by the link.
      assert %NodeGrant{status: :active, link_id: ^link} = guest!(ctx.host.id, consumer)
      {:ok, consumer: consumer}
    end

    test "a door that names no organization is declared where the device has its own place, " <>
           "and not where it is by the link",
         ctx do
      assert {204, nil} = beats(ctx.host, [door()])

      assert declared(ctx.host) ==
               %{ctx.one.network => :declared, ctx.two.network => :declared}
    end

    test "a door that names the organization it is in by the link is declared nowhere, the " <>
           "heartbeat is taken and a line is logged",
         ctx do
      log =
        logged(fn -> assert {204, nil} = beats(ctx.host, [door(%{org_id: ctx.consumer})]) end)

      assert declared(ctx.host) == %{}
      assert events(ctx.host) == []
      assert log =~ "advertised vmrunner for organization #{ctx.consumer}"
      assert log =~ ctx.host.id

      assert presence(ctx.host) == [
               %{"kind" => "vmrunner", "port" => @door, "org_id" => ctx.consumer}
             ]

      # And one that names where it has its own place is declared there alone.
      assert {204, nil} = beats(ctx.host, [door(%{org_id: ctx.one.network})])
      assert declared(ctx.host) == %{ctx.one.network => :declared}
    end

    # A runner's door is kept out of such an organization twice over: the
    # device is no machine of its own there. A relay is kept out by the place
    # being the link's and by nothing else.
    test "a relay that names the organization it is in by the link is declared nowhere either",
         ctx do
      relay = %{kind: "egress", port: 8443}
      assert {204, nil} = beats(ctx.host, [relay])

      assert declared(ctx.host, "egress") ==
               %{ctx.one.network => :declared, ctx.two.network => :declared}

      named = Map.put(relay, :org_id, ctx.consumer)
      log = logged(fn -> assert {204, nil} = beats(ctx.host, [%{named | port: 8444}]) end)

      assert log =~ "advertised egress for organization #{ctx.consumer}"

      assert Repo.all(
               from(s in NodeService,
                 where: s.node_id == ^ctx.host.id and s.port == 8444,
                 select: s.organization_id
               )
             ) == []
    end
  end

  ## What a tenant is told

  # Every change the tenants were told of since the last time this was asked,
  # less the moment of each.
  defp told do
    receive do
      {:resource_changed, %Sixnet.Events{} = event} ->
        [event |> Map.from_struct() |> Map.delete(:occurred_at) | told()]
    after
      200 -> []
    end
  end

  # One `presence` change of the device, to each tenant that holds it: what a
  # change of its version or of an address sends.
  defp its_presence_changed(ctx) do
    for tenant <- [ctx.one, ctx.two] do
      %{
        organization_id: tenant.network,
        table: "node_presence",
        operation: "update",
        id: ctx.host.id,
        source: "overlay_presence",
        metadata: %{}
      }
    end
  end

  test "a beat whose member is not what the last beat's was tells each tenant once that the " <>
         "device's presence changed, as any change of what it reports does, and nothing else",
       ctx do
    assert {204, nil} = beats(ctx.host, [door()])
    Sixnet.Events.subscribe(ctx.one.network)
    Sixnet.Events.subscribe(ctx.two.network)
    _ = told()

    # A beat that says what the last one said tells nobody, with the member
    # or without.
    assert {204, nil} = beats(ctx.host, [door()])
    assert told() == []

    # The first that carries the member.
    assert {204, nil} = beats(ctx.host, [door(%{org_id: ctx.one.network})])
    assert Enum.sort(told()) == Enum.sort(its_presence_changed(ctx))
    assert {204, nil} = beats(ctx.host, [door(%{org_id: ctx.one.network})])
    assert told() == []

    # One that names another organization, as after a change of home.
    assert {204, nil} = beats(ctx.host, [door(%{org_id: ctx.two.network})])
    assert Enum.sort(told()) == Enum.sort(its_presence_changed(ctx))

    # And one that no longer says.
    assert {204, nil} = beats(ctx.host, [door()])
    assert Enum.sort(told()) == Enum.sort(its_presence_changed(ctx))
    assert {204, nil} = beats(ctx.host, [door()])
    assert told() == []
  end

  ## Nothing is withdrawn

  for {here, there} <- @sides do
    test "a door an earlier heartbeat declared in tenant #{there}'s stays as it is, declared " <>
           "or approved, when the door names tenant #{here}'s",
         ctx do
      here = ctx[unquote(here)]
      there = ctx[unquote(there)]

      assert {204, nil} = beats(ctx.host, [door()])
      [%{"id" => id}] = services(there, ctx.host)
      standing = %{here.network => :declared, there.network => :declared}
      assert declared(ctx.host) == standing
      before = events(ctx.host)

      assert {204, nil} = beats(ctx.host, [door(%{org_id: here.network})])
      assert declared(ctx.host) == standing
      assert events(ctx.host) == before

      call!(there.credential, :put, "/networks/#{there.network}/services/#{id}/approval", 200)
      assert {204, nil} = beats(ctx.host, [door(%{org_id: here.network})])
      assert declared(ctx.host) == %{here.network => :declared, there.network => :approved}

      # Removed by its tenant, it is not declared there again by a door that
      # names the other.
      call!(there.credential, :delete, "/networks/#{there.network}/services/#{id}", 200)
      assert {204, nil} = beats(ctx.host, [door(%{org_id: here.network})])
      assert declared(ctx.host) == %{here.network => :declared}
    end
  end
end
