defmodule SixnetWeb.Api.LinkGuestTakesNoServiceTest do
  @moduledoc """
  docs/policy.md, "Links between organisations": what the consumer's devices
  may reach on a device that is there by a link is "what both allow: the
  consumer's rule, cut down to the protocols and ports of the provider's
  export", and an export's `ip` is "the most that organisation may be
  allowed".

  So nothing the consumer does alone opens another port of that device: not
  an Allow of a refused connection, not a service put on it, not the approval
  of a listener its heartbeat advertised. A device that is in an organisation
  by a link takes no service there.

  The second half is the same rule asked of rows that were written before the
  doors refused them: they stay as they are and render nothing, whatever
  becomes of the link, and `Sixnet.Release.link_guest_services_report/0`
  lists them.
  """

  use SixnetWeb.ConnCase, async: true
  use Oban.Testing, repo: Sixnet.Repo

  import Ecto.Query
  import ExUnit.CaptureIO

  import Sixnet.OrgLinkFixtures,
    only: [settle: 0, render: 1, guest!: 2, guest_address: 1, admits: 2]

  import Sixnet.OverlayFixtures
  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeGrantEvent
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.NodeServiceEvent
  alias Sixnet.Overlay.OrgLinks
  alias Sixnet.Overlay.ReachGrant
  alias Sixnet.Overlay.ReachGrantEvent
  alias Sixnet.Overlay.Render.Store
  alias Sixnet.Release
  alias Sixnet.Repo

  @export_tag "tag:shared"

  # The provider exports a person's phone and a server to the consumer on
  # tcp 5432, and the consumer's policy lets ada reach what the link brings.
  setup do
    platform!()
    cred = credential!()
    [acme, partner] = [network!(cred), network!(cred)]
    [acme_slug, partner_slug] = for id <- [acme, partner], do: Repo.get!(Network, id).slug
    [ada, ops] = [UUIDv7.generate(), UUIDv7.generate()]
    call!(cred, :put, "/people/#{ada}", 200, %{label: "ada", handle: "ada@acme.test"})
    call!(cred, :put, "/people/#{ops}", 200, %{label: "ops", handle: "ops@partner.test"})
    call!(cred, :put, "/networks/#{acme}/members/#{ada}", 200)
    call!(cred, :put, "/networks/#{partner}/members/#{ops}", 200)
    gateway_fixture(Actor.new(:user, id: ada, network_id: acme, role: :manage))
    gateway_fixture(Actor.new(:user, id: ops, network_id: partner, role: :manage))

    laptop = node!(acme, %{user_id: ada})
    phone = node!(partner, %{user_id: ops})
    server = node!(partner, %{machine_id: machine!(cred, partner)})

    call!(cred, :put, "/networks/#{partner}/policy", 200, %{
      policy:
        ~s({"tagOwners":{"#{@export_tag}":["*"]},"exports":[{"to":"#{acme_slug}","dst":["#{@export_tag}"],"ip":["tcp:5432"]}]})
    })

    for host <- [phone, server] do
      path = "/networks/#{partner}/nodes/#{host}/tags"
      call!(cred, :put, path, 200, %{tags: [@export_tag]}, acting(ops))
    end

    %{"link" => %{"id" => link}, "token" => token} =
      call!(cred, :post, "/networks/#{partner}/links", 201, %{consumer_slug: acme_slug})

    call!(cred, :post, "/networks/#{acme}/links/accept", 200, %{token: token})

    call!(cred, :put, "/networks/#{acme}/policy", 200, %{
      policy:
        ~s({"grants":[{"src":["ada@acme.test"],"dst":["link:#{partner_slug}/*"],"ip":["tcp:5432"]}]})
    })

    settle()

    %{
      cred: cred,
      acme: acme,
      acme_slug: acme_slug,
      partner: partner,
      partner_slug: partner_slug,
      link: link,
      ada: ada,
      ops: ops,
      laptop: laptop,
      phone: phone,
      server: server
    }
  end

  # What the consumer's network holds on a device, and what the device's World
  # admits to the address it has there.
  defp in_consumer(ctx, host) do
    for id <- [host, ctx.laptop], do: render(id)

    %{
      services:
        Repo.all(
          from(s in NodeService,
            where: s.node_id == ^host and s.organization_id == ^ctx.acme,
            select: {s.kind, s.port, s.status}
          )
        ),
      paths:
        Repo.all(
          from(r in ReachGrant,
            join: s in NodeService,
            on: s.id == r.service_id,
            where: s.node_id == ^host and r.organization_id == ^ctx.acme and r.status == :active,
            select: {r.basis, s.port}
          )
        ),
      admitted:
        host
        |> admits(guest_address(guest!(host, ctx.acme)))
        |> Enum.map(&{&1["protos"], &1["port_ranges"]})
    }
  end

  # The export and the consumer's rule, and nothing else.
  @both_allow %{services: [], paths: [], admitted: [{[6], [[5432, 5432]]}]}

  defp refused!(ctx, host, port) do
    at = DateTime.utc_now()

    edge = %{
      side: :source,
      source_address: address!(ctx.acme, ctx.laptop),
      destination_address: address!(ctx.acme, host),
      protocol: :tcp,
      port: port,
      count: 1,
      first_seen_at: at,
      last_seen_at: at
    }

    {:ok, %{recorded: 1}} =
      Overlay.record_refusals(Repo.get!(Node, ctx.laptop), %{edges: [edge], overflow: 0})

    %{"refusals" => [%{"id" => id}]} =
      call!(ctx.cred, :get, "/networks/#{ctx.acme}/refusals", 200, %{}, acting(ctx.ada))

    id
  end

  test "the scene: the consumer reaches the linked devices on the exported port alone", ctx do
    assert in_consumer(ctx, ctx.phone) == @both_allow
    assert in_consumer(ctx, ctx.server) == @both_allow
  end

  for kind <- ~w(api ssh desk) do
    test "an Allow of kind #{kind} in the consumer opens no other port of a person's device that is there by a link",
         ctx do
      id = refused!(ctx, ctx.phone, 8080)
      body = %{reach: "this_machine", kind: unquote(kind), expires_at: in_an_hour()}
      path = "/networks/#{ctx.acme}/refusals/#{id}/allow"

      assert %{"error" => "not_allowable"} =
               call!(ctx.cred, :post, path, 409, body, acting(ctx.ada))

      assert in_consumer(ctx, ctx.phone) == @both_allow
    end
  end

  test "the Allow page offers no kind for a device that is there by a link", ctx do
    id = refused!(ctx, ctx.phone, 8080)
    path = "/networks/#{ctx.acme}/refusals/#{id}"
    assert %{"kinds" => []} = call!(ctx.cred, :get, path, 200, %{}, acting(ctx.ada))
  end

  for {host, kind, extra} <- [
        {:phone, "api", %{}},
        {:phone, "ssh", %{}},
        {:server, "api", %{}},
        {:server, "db", %{destination: "10.0.0.5:5432"}}
      ] do
    test "a #{kind} put on the #{host} in the consumer is refused, and opens nothing", ctx do
      host = ctx[unquote(host)]
      body = Map.merge(%{kind: unquote(kind), approve: true}, unquote(Macro.escape(extra)))
      path = "/networks/#{ctx.acme}/nodes/#{host}/services/9090"

      assert %{"error" => "node_not_active"} =
               call!(ctx.cred, :put, path, 409, body, acting(ctx.ada))

      assert in_consumer(ctx, host) == @both_allow
    end
  end

  test "a linked device's heartbeat declares its listener where the device has its own place, and not in the consumer",
       ctx do
    beat = %{version: "0.4.1", services: [%{kind: "api", port: 8081}]}
    assert beat(ctx.partner, ctx.phone, node_credential!(ctx.phone), beat).status == 204

    assert [{:api, 8081, :declared}] ==
             Repo.all(
               from(s in NodeService,
                 where: s.node_id == ^ctx.phone and s.organization_id == ^ctx.partner,
                 select: {s.kind, s.port, s.status}
               )
             )

    assert in_consumer(ctx, ctx.phone) == @both_allow
  end

  test "the provider's own service on its own device is its own, as before", ctx do
    id = service!(ctx.cred, ctx.partner, ctx.phone, 8443)

    assert %{"state" => "approved"} =
             call!(ctx.cred, :get, "/networks/#{ctx.partner}/services/#{id}", 200)

    # The consumer is given what both allow and no more, and the provider's
    # gateway its path to the provider's service at the provider's address.
    assert in_consumer(ctx, ctx.phone) == @both_allow

    assert [%{"port_ranges" => [[8443, 8443]]}] =
             admits(ctx.phone, address!(ctx.partner, ctx.phone))
  end

  # A node has one place in an organisation. One that has its own place in
  # the consumer is not there by a link, whatever the provider exports.
  test "a device with its own place in the consumer takes a service there, exported or not",
       ctx do
    both = node!(ctx.partner, %{user_id: ctx.ops})
    call!(ctx.cred, :put, "/networks/#{ctx.acme}/members/#{ctx.ops}", 200)

    {:ok, _own} =
      Overlay.grant_address(
        Actor.system(:test, network_id: ctx.acme),
        Repo.get!(Node, both),
        Repo.get!(Network, ctx.acme)
      )

    tags = "/networks/#{ctx.partner}/nodes/#{both}/tags"
    call!(ctx.cred, :put, tags, 200, %{tags: [@export_tag]}, acting(ctx.ops))
    settle()

    assert %NodeGrant{status: :active, link_id: nil} = guest!(both, ctx.acme)

    put = "/networks/#{ctx.acme}/nodes/#{both}/services/9090"
    call!(ctx.cred, :put, put, 200, %{kind: "api", approve: true}, acting(ctx.ada))
    settle()

    held = in_consumer(ctx, both)
    assert held.services == [{:api, 9090, :approved}]
    assert {nil, [[9090, 9090]]} in held.admitted
    # The export gives the consumer nothing on it: `link:` names no device
    # that has its own place.
    refute {[6], [[5432, 5432]]} in held.admitted
  end

  test "a device whose only live place is by a link declares nothing, and is not refused", ctx do
    Repo.update_all(
      from(g in NodeGrant, where: g.node_id == ^ctx.phone and g.organization_id == ^ctx.partner),
      set: [status: :inactive]
    )

    advertised = [%{kind: "api", port: 8081, destination: nil}]
    assert {:ok, []} = Overlay.declare_advertised_services(Repo.get!(Node, ctx.phone), advertised)
    assert Repo.aggregate(from(s in NodeService, where: s.node_id == ^ctx.phone), :count) == 0
  end

  describe "rows written before the rule" do
    # Runs `write` with the host's place in the consumer read as one of the
    # consumer's own, which is how every door read it before the rule: none
    # of them asked how the device came to be there. So what `write` leaves
    # is what a release before the rule left, its events, its services and
    # its paths, and then the place is the link's again.
    defp before_the_rule(ctx, host, write) do
      %NodeGrant{id: id, link_id: link} = guest!(host, ctx.acme)
      place = from(g in NodeGrant, where: g.id == ^id)

      Repo.update_all(place, set: [link_id: nil])
      written = write.()
      Repo.update_all(place, set: [link_id: link])
      written
    end

    # An `api` on the phone's 8080 in the consumer, by an Allow: the service
    # approved, a path from ada's laptop that lasts an hour, and the gateway's
    # own path with no expiry.
    defp allowed_before!(ctx) do
      id = refused!(ctx, ctx.phone, 8080)
      body = %{reach: "this_machine", kind: "api", expires_at: in_an_hour()}
      path = "/networks/#{ctx.acme}/refusals/#{id}/allow"

      %{"service" => %{"id" => service}, "opened" => "now"} =
        before_the_rule(ctx, ctx.phone, fn ->
          call!(ctx.cred, :post, path, 200, body, acting(ctx.ada))
        end)

      service
    end

    defp put_before!(ctx, host, port, body) do
      path = "/networks/#{ctx.acme}/nodes/#{host}/services/#{port}"

      before_the_rule(ctx, host, fn ->
        %{"id" => id} =
          call!(ctx.cred, :put, path, 200, Map.put(body, :approve, true), acting(ctx.ada))

        reach = %{node_id: ctx.laptop, service_id: id, expires_at: in_an_hour()}
        call!(ctx.cred, :post, "/networks/#{ctx.acme}/reach", 201, reach, acting(ctx.ada))
        id
      end)
    end

    defp gateway(ctx), do: Grants.gateway_service(ctx.acme).node_id

    defp config(node) do
      render(node)
      Store.latest_config(node).rendered
    end

    defp check(ctx, host, port) do
      query = URI.encode_query(%{from: ctx.laptop, to: host, port: port})
      call!(ctx.cred, :get, "/networks/#{ctx.acme}/check?#{query}", 200)
    end

    test "an api an Allow put on a person's device opens nothing", ctx do
      service = allowed_before!(ctx)
      settle()

      # The rows stand as they were written.
      held = in_consumer(ctx, ctx.phone)
      assert held.services == [{:api, 8080, :approved}]
      assert Enum.sort(held.paths) == [explicit: 8080, platform_default: 8080]

      # The device admits what both allow, and is told of no service there.
      assert held.admitted == @both_allow.admitted
      refute Enum.any?(config(ctx.phone)["services"], &(&1["org"] == ctx.acme_slug))

      # The laptop has no edge to it but the policy's, and the gateway none.
      at = "#{guest_address(guest!(ctx.phone, ctx.acme))}/128"

      to_phone = fn node ->
        Enum.filter(Store.latest_world(node).rendered["filters"], &(&1["dst"] == at))
      end

      assert [%{"protos" => [6], "port_ranges" => [[5432, 5432]]}] = to_phone.(ctx.laptop)
      assert config(gateway(ctx))["leasable"] |> Enum.filter(&(&1["id"] == service)) == []
      assert to_phone.(gateway(ctx)) == []

      assert %{"allowed" => false, "reason" => "port_not_declared"} = check(ctx, ctx.phone, 8080)
      assert %{"allowed" => true, "basis" => "acl_policy"} = check(ctx, ctx.phone, 5432)
    end

    test "an api and a db put on a server open nothing", ctx do
      api = put_before!(ctx, ctx.server, 9090, %{kind: "api"})
      db = put_before!(ctx, ctx.server, 9091, %{kind: "db", destination: "10.0.0.5:5432"})
      settle()

      held = in_consumer(ctx, ctx.server)
      assert Enum.sort(held.services) == [{:api, 9090, :approved}, {:db, 9091, :approved}]

      assert Enum.sort(held.paths) ==
               [explicit: 9090, explicit: 9091, platform_default: 9090, platform_default: 9091]

      assert held.admitted == @both_allow.admitted
      refute Enum.any?(config(ctx.server)["services"], &(&1["org"] == ctx.acme_slug))
      assert Enum.filter(config(gateway(ctx))["leasable"], &(&1["id"] in [api, db])) == []

      for port <- [9090, 9091],
          do: assert(%{"allowed" => false} = check(ctx, ctx.server, port))
    end

    # The path is there and live, and the policy and the export allow the
    # port: the answer names what allowed it, which is not the path.
    test "check says the policy allowed the exported port, not a path to a service on it", ctx do
      put_before!(ctx, ctx.phone, 5432, %{kind: "api"})
      settle()

      assert %{"allowed" => true, "basis" => "acl_policy", "reach_grant_id" => nil} =
               check(ctx, ctx.phone, 5432)

      assert in_consumer(ctx, ctx.phone).admitted == @both_allow.admitted
    end

    test "a listener a heartbeat declared in the consumer is not approved there", ctx do
      beat = %{version: "0.4.1", services: [%{kind: "api", port: 8081}]}
      credential = node_credential!(ctx.phone)

      before_the_rule(ctx, ctx.phone, fn ->
        assert beat(ctx.partner, ctx.phone, credential, beat).status == 204
      end)

      [copy] =
        Repo.all(
          from(s in NodeService,
            where: s.node_id == ^ctx.phone and s.organization_id == ^ctx.acme,
            select: s.id
          )
        )

      approval = "/networks/#{ctx.acme}/services/#{copy}/approval"

      assert %{"error" => "node_not_active"} =
               call!(ctx.cred, :put, approval, 409, %{}, acting(ctx.ada))

      held = in_consumer(ctx, ctx.phone)
      assert held == %{@both_allow | services: [{:api, 8081, :declared}]}
      refute Enum.any?(config(ctx.phone)["services"], &(&1["org"] == ctx.acme_slug))

      # The next beat leaves the copy as it is and writes nothing.
      events = Repo.aggregate(NodeServiceEvent, :count)
      assert beat(ctx.partner, ctx.phone, credential, beat).status == 204
      assert Repo.aggregate(NodeServiceEvent, :count) == events

      # The consumer can take the copy away.
      call!(
        ctx.cred,
        :delete,
        "/networks/#{ctx.acme}/services/#{copy}",
        200,
        %{},
        acting(ctx.ada)
      )

      assert in_consumer(ctx, ctx.phone) == %{@both_allow | services: [{:api, 8081, :removed}]}
    end

    test "the refused connection stays listed, and its page says it is shut", ctx do
      allowed_before!(ctx)
      settle()

      assert %{"refusals" => [%{"id" => id, "port" => 8080}]} =
               call!(ctx.cred, :get, "/networks/#{ctx.acme}/refusals", 200, %{}, acting(ctx.ada))

      page = "/networks/#{ctx.acme}/refusals/#{id}"

      assert %{"open" => nil, "kinds" => []} =
               call!(ctx.cred, :get, page, 200, %{}, acting(ctx.ada))
    end

    test "a link revoked and made again brings nothing of them back", ctx do
      allowed_before!(ctx)
      settle()

      call!(ctx.cred, :delete, "/networks/#{ctx.partner}/links/#{ctx.link}", 200)
      settle()
      assert %NodeGrant{status: :inactive} = guest!(ctx.phone, ctx.acme)
      assert in_consumer(ctx, ctx.phone).admitted == []

      %{"token" => token} =
        call!(ctx.cred, :post, "/networks/#{ctx.partner}/links", 201, %{
          consumer_slug: ctx.acme_slug
        })

      call!(ctx.cred, :post, "/networks/#{ctx.acme}/links/accept", 200, %{token: token})
      settle()

      # The same place, back under the new link, and the rows as they were.
      assert %NodeGrant{status: :active} = guest!(ctx.phone, ctx.acme)
      held = in_consumer(ctx, ctx.phone)
      assert held.services == [{:api, 8080, :approved}]
      assert Enum.sort(held.paths) == [explicit: 8080, platform_default: 8080]
      assert held.admitted == @both_allow.admitted
    end

    test "an export narrowed to another port leaves the service's port shut", ctx do
      allowed_before!(ctx)
      settle()

      export = fn ip ->
        call!(ctx.cred, :put, "/networks/#{ctx.partner}/policy", 200, %{
          policy:
            ~s({"tagOwners":{"#{@export_tag}":["*"]},"exports":[{"to":"#{ctx.acme_slug}","dst":["#{@export_tag}"],"ip":["#{ip}"]}]})
        })

        settle()
        in_consumer(ctx, ctx.phone).admitted
      end

      # The consumer's rule is tcp 5432, so an export of another port leaves
      # nothing that both allow.
      assert export.("tcp:5433") == []
      assert export.("tcp:5432") == @both_allow.admitted
    end

    test "a tag taken off and put back brings nothing of them back", ctx do
      allowed_before!(ctx)
      settle()

      tag = fn tags ->
        path = "/networks/#{ctx.partner}/nodes/#{ctx.phone}/tags"
        call!(ctx.cred, :put, path, 200, %{tags: tags}, acting(ctx.ops))
        settle()
      end

      tag.([])
      assert %NodeGrant{status: :inactive} = guest!(ctx.phone, ctx.acme)
      assert in_consumer(ctx, ctx.phone).admitted == []

      tag.([@export_tag])
      assert %NodeGrant{status: :active} = guest!(ctx.phone, ctx.acme)
      assert in_consumer(ctx, ctx.phone).admitted == @both_allow.admitted
    end
  end

  describe "the report" do
    defp written do
      for table <- [NodeServiceEvent, ReachGrantEvent, NodeGrantEvent, Oban.Job],
          do: Repo.aggregate(table, :count)
    end

    defp report, do: capture_io(fn -> Release.link_guest_services_report() end)

    test "has one line to say where no such service stands", ctx do
      # The provider's own service on its own device is not one.
      service!(ctx.cred, ctx.partner, ctx.phone, 8443)

      assert OrgLinks.guest_services() == []

      assert report() ==
               "0 services on devices that are there by a link (0 approved), in 0 networks: " <>
                 "0 paths to them, 0 open today\n"
    end

    test "lists each service with its paths, says which are open today, and writes nothing",
         ctx do
      api = allowed_before!(ctx)
      credential = node_credential!(ctx.phone)
      beat = %{version: "0.4.1", services: [%{kind: "api", port: 8081}]}
      before_the_rule(ctx, ctx.phone, fn -> beat(ctx.partner, ctx.phone, credential, beat) end)
      db = put_before!(ctx, ctx.server, 9091, %{kind: "db", destination: "10.0.0.5:5432"})
      settle()

      [phone, server, laptop, door] =
        for node <- [ctx.phone, ctx.server, ctx.laptop, gateway(ctx)],
            do: guest!(node, ctx.acme).dns_label

      %Network{tenant_id: tenant} = Repo.get!(Network, ctx.acme)

      [copy] =
        Repo.all(
          from(s in NodeService,
            where: s.node_id == ^ctx.phone and s.port == 8081 and s.organization_id == ^ctx.acme,
            select: s.id
          )
        )

      until = fn service ->
        from(r in ReachGrant, where: r.service_id == ^service and r.basis == :explicit)
        |> Repo.one!()
        |> Map.fetch!(:expires_at)
        |> DateTime.to_iso8601()
      end

      before = written()

      assert [
               %{
                 port: 8080,
                 status: :approved,
                 place: :active,
                 paths: [%{open?: true}, %{open?: true}]
               },
               %{port: 8081, status: :declared, paths: []},
               %{
                 port: 9091,
                 kind: "db",
                 paths: [%{basis: :explicit}, %{basis: :platform_default}]
               }
             ] =
               Enum.sort_by(OrgLinks.guest_services(), & &1.port)

      of_phone = [
        "  #{phone} (node #{ctx.phone}), there by a link from #{ctx.partner_slug}, its place there active",
        "    api 8080, approved (service #{api}): 2 paths, 2 open today",
        "      explicit from #{laptop} (node #{ctx.laptop}), until #{until.(api)}, open today",
        "      platform_default from #{door} (node #{gateway(ctx)}), no expiry, open today",
        "    api 8081, declared (service #{copy}): no paths"
      ]

      of_server = [
        "  #{server} (node #{ctx.server}), there by a link from #{ctx.partner_slug}, its place there active",
        "    db 9091, approved (service #{db}): 2 paths, 2 open today",
        "      explicit from #{laptop} (node #{ctx.laptop}), until #{until.(db)}, open today",
        "      platform_default from #{door} (node #{gateway(ctx)}), no expiry, open today"
      ]

      # In the order of the devices' labels there.
      devices =
        [{phone, of_phone}, {server, of_server}]
        |> Enum.sort_by(&elem(&1, 0))
        |> Enum.flat_map(&elem(&1, 1))

      assert report() ==
               Enum.join(
                 ["network #{ctx.acme} (#{ctx.acme_slug}), tenant #{tenant}"] ++
                   devices ++
                   [
                     "3 services on devices that are there by a link (2 approved), in 1 networks: " <>
                       "4 paths to them, 4 open today",
                     ""
                   ],
                 "\n"
               )

      assert written() == before

      # With the link revoked the rows are still listed, and nothing is open.
      call!(ctx.cred, :delete, "/networks/#{ctx.partner}/links/#{ctx.link}", 200)

      assert report() =~ "its place there ended"

      assert report() =~
               "3 services on devices that are there by a link (2 approved), in 1 networks: " <>
                 "4 paths to them, 0 open today"
    end

    test "shows five paths of a service and counts the rest", ctx do
      api = put_before!(ctx, ctx.phone, 9090, %{kind: "api"})

      before_the_rule(ctx, ctx.phone, fn ->
        for _ <- 1..5 do
          reach = %{
            node_id: node!(ctx.acme, %{user_id: ctx.ada}),
            service_id: api,
            expires_at: in_an_hour()
          }

          call!(ctx.cred, :post, "/networks/#{ctx.acme}/reach", 201, reach, acting(ctx.ada))
        end
      end)

      lines = String.split(report(), "\n", trim: true)
      assert Enum.at(lines, 2) =~ "api 9090, approved (service #{api}): 7 paths, 7 open today"
      assert Enum.count(lines, &(&1 =~ ~r/^      explicit from /)) == 5
      assert Enum.at(lines, -2) == "      and 2 more"
    end
  end
end

defmodule SixnetWeb.Api.LinkGuestLeaseTest do
  @moduledoc """
  The lease the tenant's server asks the gateway with, for a service that was
  written on a linked device before the rule. Apart from the tests above
  because a lease is answered through the platform's one gateway, placed in a
  network as an enrolment places it.
  """

  use SixnetWeb.ConnCase, async: true
  use Oban.Testing, repo: Sixnet.Repo

  import Ecto.Query
  import Sixnet.OrgLinkFixtures, only: [settle: 0, guest!: 2]
  import SixnetWeb.ApiHelpers

  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Repo

  @export_tag "tag:shared"

  test "no lease is answered for a service on a server that is there by a link" do
    platform!()
    cred = credential!()
    [acme, partner] = [network!(cred), network!(cred)]
    ops = member!(cred, partner)
    for network <- [acme, partner], do: place_gateway!(cred, network)
    server = node!(partner, %{machine_id: machine!(cred, partner)})

    call!(cred, :put, "/networks/#{partner}/policy", 200, %{
      policy:
        ~s({"tagOwners":{"#{@export_tag}":["*"]},"exports":[{"to":"#{Repo.get!(Network, acme).slug}","dst":["#{@export_tag}"],"ip":["tcp:5432"]}]})
    })

    tags = "/networks/#{partner}/nodes/#{server}/tags"
    call!(cred, :put, tags, 200, %{tags: [@export_tag]}, acting(ops))

    %{"token" => token} =
      call!(cred, :post, "/networks/#{partner}/links", 201, %{
        consumer_slug: Repo.get!(Network, acme).slug
      })

    call!(cred, :post, "/networks/#{acme}/links/accept", 200, %{token: token})
    settle()

    # Written as a release before the rule wrote it: with the place read as
    # one of the consumer's own. Read so, the service is leased.
    %NodeGrant{id: id, link_id: link} = guest!(server, acme)
    assert is_binary(link)
    place = from(g in NodeGrant, where: g.id == ^id)
    Repo.update_all(place, set: [link_id: nil])

    put = "/networks/#{acme}/nodes/#{server}/services/9090"
    %{"id" => service} = call!(cred, :put, put, 200, %{kind: "api", approve: true})
    lease = "/networks/#{acme}/services/#{service}/lease-request"
    assert %{"bearer" => _bearer} = call!(cred, :get, lease, 200)

    # The place is the link's, and the same rows are leased to nobody.
    Repo.update_all(place, set: [link_id: link])
    assert %{"error" => "not_leasable"} = call!(cred, :get, lease, 409)
  end
end
