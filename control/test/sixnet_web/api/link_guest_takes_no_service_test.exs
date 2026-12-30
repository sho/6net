defmodule SixnetWeb.Api.LinkGuestTakesNoServiceTest do
  @moduledoc """
  docs/policy.md, "Links between organisations": what the consumer's devices
  may reach on a device that is there by a link is "what both allow: the
  consumer's rule, cut down to the protocols and ports of the provider's
  export", and an export's `ip` is "the most that organisation may be
  allowed".

  So nothing the consumer does alone opens another port of that device: not
  an Allow of a refused connection, not a service put on it, not the approval
  of a listener its heartbeat advertised, not a path asked for to a service
  that stands on it. A device that is in an organisation by a link takes no
  service there.

  And "the link goes one way. The provider's devices are given nothing in the
  consumer": such a device is given no path there either, by a person or by
  the platform.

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
  alias Sixnet.Overlay.OrgLink
  alias Sixnet.Overlay.OrgLinks
  alias Sixnet.Overlay.OwnerReach
  alias Sixnet.Overlay.ReachGrant
  alias Sixnet.Overlay.ReachGrantEvent
  alias Sixnet.Overlay.Render.Store
  alias Sixnet.Overlay.Services
  alias Sixnet.Overlay.UserGrantWorker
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
    refused!(ctx, ctx.laptop, host, port)

    %{"refusals" => [%{"id" => id}]} =
      call!(ctx.cred, :get, "/networks/#{ctx.acme}/refusals", 200, %{}, acting(ctx.ada))

    id
  end

  # A connection from one device to another's port in the consumer that was
  # refused, as the source reports it.
  defp refused!(ctx, source, destination, port) do
    at = DateTime.utc_now()

    edge = %{
      side: :source,
      source_address: address!(ctx.acme, source),
      destination_address: address!(ctx.acme, destination),
      protocol: :tcp,
      port: port,
      count: 1,
      first_seen_at: at,
      last_seen_at: at
    }

    {:ok, %{recorded: 1}} =
      Overlay.record_refusals(Repo.get!(Node, source), %{edges: [edge], overflow: 0})

    :ok
  end

  # The refused connections the consumer lists to a person, by the two devices.
  defp listed(ctx, person) do
    %{"refusals" => refusals} =
      call!(ctx.cred, :get, "/networks/#{ctx.acme}/refusals", 200, %{}, acting(person))

    Map.new(refusals, &{{&1["source_node_id"], &1["destination_node_id"]}, &1})
  end

  # The paths a node holds in the consumer, ended or not.
  defp held(ctx, node) do
    Repo.all(
      from(r in ReachGrant,
        join: s in NodeService,
        on: s.id == r.service_id,
        where: r.grantee_node_id == ^node and r.organization_id == ^ctx.acme,
        select: {r.basis, s.kind, s.port, r.status}
      )
    )
  end

  defp in_a_day, do: DateTime.utc_now() |> DateTime.add(86_400) |> DateTime.to_iso8601()

  defp reach(ctx, status, attrs),
    do: call!(ctx.cred, :post, "/networks/#{ctx.acme}/reach", status, attrs, acting(ctx.ada))

  defp explicit(node, service),
    do: %{node_id: node, service_id: service, expires_at: in_an_hour()}

  # The same path asked of `Sixnet.Overlay.grant_reach/2`, which no route
  # calls.
  defp asked(node, service) do
    %{
      grantee_node_id: node,
      service_id: service,
      basis: :explicit,
      expires_at: DateTime.add(DateTime.utc_now(), 3600)
    }
  end

  defp manager(ctx), do: Actor.new(:user, id: ctx.ada, network_id: ctx.acme, role: :manage)

  defp operator(node, service) do
    %{node_id: node, service_id: service, basis: "machine_operator", basis_ref: UUIDv7.generate()}
  end

  # The rules in a node's World that let the address open a connection.
  defp opens_from(node, address) do
    render(node)
    Enum.filter(Store.latest_world(node).rendered["filters"], &(&1["src"] == "#{address}/128"))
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

  test "the list of refused connections says the same as the page: one to it cannot be allowed",
       ctx do
    box = node!(ctx.acme, %{machine_id: machine!(ctx.cred, ctx.acme)})
    for host <- [ctx.phone, ctx.server, box], do: refused!(ctx, ctx.laptop, host, 8080)

    listed = listed(ctx, ctx.ada)
    assert %{"can_allow" => false} = listed[{ctx.laptop, ctx.phone}]
    assert %{"can_allow" => false} = listed[{ctx.laptop, ctx.server}]
    # The consumer's own server, to the same person: it can.
    assert %{"can_allow" => true} = listed[{ctx.laptop, box}]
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

  # A kind the tenant defined is a kind like any other here, whatever its
  # reach: the door asks how the device comes to be there before it asks
  # where a kind may be declared.
  for reach <- ~w(open owner gateway) do
    test "a service of a kind the tenant defined, reach #{reach}, is refused there too", ctx do
      name = "mine_#{unquote(reach)}"
      call!(ctx.cred, :put, "/service-kinds/#{name}", 200, %{reach: unquote(reach)})
      events = Repo.aggregate(NodeServiceEvent, :count)

      for host <- [ctx.phone, ctx.server] do
        path = "/networks/#{ctx.acme}/nodes/#{host}/services/9090"

        assert %{"error" => "node_not_active"} =
                 call!(ctx.cred, :put, path, 409, %{kind: name, approve: true}, acting(ctx.ada))

        assert in_consumer(ctx, host) == @both_allow
      end

      assert Repo.aggregate(NodeServiceEvent, :count) == events
    end
  end

  test "a service of a kind the tenant defined stands where the device has its own place", ctx do
    call!(ctx.cred, :put, "/service-kinds/mine", 200, %{reach: "open"})
    path = "/networks/#{ctx.partner}/nodes/#{ctx.server}/services/9090"

    assert %{"kind" => "mine", "state" => "approved"} =
             call!(ctx.cred, :put, path, 200, %{kind: "mine", approve: true}, acting(ctx.ops))

    assert in_consumer(ctx, ctx.server) == @both_allow
  end

  # What a kind's definition refuses is refused before the device is asked
  # about, as a word that is no kind is: nothing is written either way.
  test "a retired kind of the tenant's, or one on another port than its own, is refused there by its own word",
       ctx do
    call!(ctx.cred, :put, "/service-kinds/gone", 200, %{reach: "open"})
    call!(ctx.cred, :delete, "/service-kinds/gone", 200)
    call!(ctx.cred, :put, "/service-kinds/fixed", 200, %{reach: "open", port: 9100})
    events = Repo.aggregate(NodeServiceEvent, :count)
    path = "/networks/#{ctx.acme}/nodes/#{ctx.server}/services/9090"

    assert %{"error" => "kind_retired"} =
             call!(ctx.cred, :put, path, 409, %{kind: "gone"}, acting(ctx.ada))

    assert %{"error" => "kind_port"} =
             call!(ctx.cred, :put, path, 422, %{kind: "fixed"}, acting(ctx.ada))

    assert Repo.aggregate(NodeServiceEvent, :count) == events
    assert in_consumer(ctx, ctx.server) == @both_allow
  end

  # The place a link made is the link's for good, standing or ended: the doors
  # ask whose it is, not whether the link still stands.
  test "a service is refused on a device whose link was revoked: its place there is still the link's",
       ctx do
    # A listener the phone's heartbeat declared there before the rule.
    beat = %{version: "0.4.1", services: [%{kind: "api", port: 8081}]}
    credential = node_credential!(ctx.phone)
    before_the_rule(ctx, ctx.phone, fn -> beat(ctx.partner, ctx.phone, credential, beat) end)

    listeners =
      from(s in NodeService,
        where: s.node_id in ^[ctx.phone, ctx.server] and s.organization_id == ^ctx.acme,
        select: {s.id, s.port, s.status}
      )

    assert [{copy, 8081, :declared}] = Repo.all(listeners)

    call!(ctx.cred, :delete, "/networks/#{ctx.partner}/links/#{ctx.link}", 200)
    settle()
    events = Repo.aggregate(NodeServiceEvent, :count)

    for host <- [ctx.phone, ctx.server] do
      assert %NodeGrant{status: :inactive} = guest!(host, ctx.acme)
      path = "/networks/#{ctx.acme}/nodes/#{host}/services/9090"

      assert %{"error" => "node_not_active"} =
               call!(ctx.cred, :put, path, 409, %{kind: "api", approve: true}, acting(ctx.ada))

      # What asks before a declaration is written, which does not ask whether
      # the node holds an address there, says so too.
      assert {:error, :node_not_active} =
               Services.declarable(Repo.get!(Node, host), %{
                 kind: :api,
                 port: 9090,
                 organization_id: ctx.acme
               })
    end

    # And the listener that stood there is not approved.
    approval = "/networks/#{ctx.acme}/services/#{copy}/approval"

    assert %{"error" => "node_not_active"} =
             call!(ctx.cred, :put, approval, 409, %{}, acting(ctx.ada))

    assert Repo.aggregate(NodeServiceEvent, :count) == events
    assert [{^copy, 8081, :declared}] = Repo.all(listeners)
  end

  test "what asks whether a declaration would be refused says the same as the door", ctx do
    for host <- [ctx.phone, ctx.server] do
      node = Repo.get!(Node, host)
      asked = %{kind: :api, port: 9090}

      assert {:error, :node_not_active} =
               Services.declarable(node, Map.put(asked, :organization_id, ctx.acme))

      assert :ok = Services.declarable(node, Map.put(asked, :organization_id, ctx.partner))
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

  describe "a device that is there by a link is given no path" do
    test "one asked for it, to a service of the consumer's own, is refused and nothing is written",
         ctx do
      service = service!(ctx.cred, ctx.acme, ctx.laptop, 7070)
      events = Repo.aggregate(ReachGrantEvent, :count)

      for host <- [ctx.phone, ctx.server] do
        assert %{"error" => "node_not_active"} = reach(ctx, 409, explicit(host, service))
        assert %{"error" => "node_not_active"} = reach(ctx, 409, operator(host, service))
        assert held(ctx, host) == []
      end

      # The writer beside that door refuses it too.
      for host <- [ctx.phone, ctx.server] do
        assert {:error, :node_not_active} =
                 Overlay.grant_reach(manager(ctx), asked(host, service))
      end

      assert Repo.aggregate(ReachGrantEvent, :count) == events

      # One of the consumer's own servers is given the same path.
      box = node!(ctx.acme, %{machine_id: machine!(ctx.cred, ctx.acme)})
      assert %{"basis" => "explicit"} = reach(ctx, 201, explicit(box, service))
    end

    test "with its link revoked it is still given none, and none is given to a service on it",
         ctx do
      api = allowed_before!(ctx)
      own = service!(ctx.cred, ctx.acme, ctx.laptop, 7070)
      box = node!(ctx.acme, %{machine_id: machine!(ctx.cred, ctx.acme)})

      call!(ctx.cred, :delete, "/networks/#{ctx.partner}/links/#{ctx.link}", 200)
      settle()
      assert %NodeGrant{status: :inactive} = guest!(ctx.phone, ctx.acme)
      events = Repo.aggregate(ReachGrantEvent, :count)

      # Held by it, and to a service on it: both are refused with the same word.
      assert %{"error" => "node_not_active"} = reach(ctx, 409, explicit(ctx.phone, own))
      assert %{"error" => "node_not_active"} = reach(ctx, 409, explicit(box, api))

      assert {:error, :node_not_active} = Overlay.grant_reach(manager(ctx), asked(ctx.phone, own))
      assert {:error, :node_not_active} = Overlay.grant_reach(manager(ctx), asked(box, api))

      assert Repo.aggregate(ReachGrantEvent, :count) == events
    end

    # A network the provider exports to as well, with a device of ada's and no
    # gateway yet.
    defp late!(ctx) do
      late = network!(ctx.cred)
      slug = Repo.get!(Network, late).slug
      call!(ctx.cred, :put, "/networks/#{late}/members/#{ctx.ada}", 200)
      own = node!(late, %{user_id: ctx.ada})

      exports =
        for to <- [ctx.acme_slug, slug],
            do: ~s({"to":"#{to}","dst":["#{@export_tag}"],"ip":["tcp:5432"]})

      call!(ctx.cred, :put, "/networks/#{ctx.partner}/policy", 200, %{
        policy: ~s({"tagOwners":{"#{@export_tag}":["*"]},"exports":[#{Enum.join(exports, ",")}]})
      })

      %{"token" => token} =
        call!(ctx.cred, :post, "/networks/#{ctx.partner}/links", 201, %{consumer_slug: slug})

      call!(ctx.cred, :post, "/networks/#{late}/links/accept", 200, %{token: token})
      settle()

      for host <- [ctx.phone, ctx.server] do
        assert %NodeGrant{status: :active, link_id: link} = guest!(host, late)
        assert is_binary(link)
      end

      {late, own}
    end

    defp paths_in(network) do
      Repo.all(
        from(r in ReachGrant,
          where: r.organization_id == ^network,
          select: {r.grantee_node_id, r.basis, r.status}
        )
      )
    end

    test "a gateway approved after the link gives it none, and the consumer's own device its own",
         ctx do
      {late, own} = late!(ctx)

      # The approval derives the platform's paths for every active place there.
      gateway_fixture(Actor.new(:user, id: ctx.ada, network_id: late, role: :manage))

      assert [{own, :platform_default, :active}] == paths_in(late)
    end

    test "the gateway placed there by the minute's job gives it none either", ctx do
      {late, own} = late!(ctx)
      assert Grants.gateway_service(late) == nil
      assert late in Enum.map(Grants.networks_without_gateway(), & &1.id)

      assert :ok = perform_job(Sixnet.Overlay.GatewayPlacementWorker, %{})

      assert %NodeService{kind: :gateway, status: :approved} = Grants.gateway_service(late)
      assert [{own, :platform_default, :active}] == paths_in(late)
    end

    # A link's place is brought back by the link's sweep, which derives
    # nothing for it. The two derivations any other place is given when it is
    # made or brought back are asked here as well: neither opens it a path,
    # and neither stops at the path it would be refused.
    test "its place brought back is given none, by the sweep or by a derivation", ctx do
      actor = Actor.system(:overlay_membership, network_id: ctx.acme)
      {:ok, _ended} = Grants.deactivate(actor, guest!(ctx.phone, ctx.acme), "membership ended")

      assert %{made: 1} = OrgLinks.sweep(Actor.system(:link_sweep))

      # The owner joins the consumer, with a device of their own there that
      # serves `ssh` to their other devices. Their reconcile has not run.
      call!(ctx.cred, :put, "/networks/#{ctx.acme}/members/#{ctx.ops}", 200)
      tablet = node!(ctx.acme, %{user_id: ctx.ops})
      put = "/networks/#{ctx.acme}/nodes/#{tablet}/services/22"
      call!(ctx.cred, :put, put, 200, %{kind: "ssh", approve: true}, acting(ctx.ops))

      # Back, and still the link's.
      link = ctx.link
      assert %NodeGrant{status: :active, link_id: ^link} = place = guest!(ctx.phone, ctx.acme)
      assert held(ctx, ctx.phone) == []

      assert {:ok, []} = Grants.derive_platform_defaults(Actor.system(:test), place)
      assert {:ok, []} = OwnerReach.for_grant(Actor.system(:test), place, [])
      assert held(ctx, ctx.phone) == []
      assert in_consumer(ctx, ctx.phone) == @both_allow
    end

    test "it is no end of the paths its owner's devices are given in the consumer", ctx do
      call!(ctx.cred, :put, "/networks/#{ctx.acme}/members/#{ctx.ops}", 200)
      [tablet, spare] = for _ <- 1..2, do: node!(ctx.acme, %{user_id: ctx.ops})
      put = "/networks/#{ctx.acme}/nodes/#{tablet}/services/22"
      call!(ctx.cred, :put, put, 200, %{kind: "ssh", approve: true}, acting(ctx.ops))

      # The owner's other device there by its own place is given the path;
      # the one there by a link is not.
      assert {:same_owner, :ssh, 22, :active} in held(ctx, spare)
      assert held(ctx, ctx.phone) == []
    end

    test "an Allow of a connection it was refused opens nothing, from it alone or from all its owner's",
         ctx do
      call!(ctx.cred, :put, "/networks/#{ctx.acme}/members/#{ctx.ops}", 200)
      tablet = node!(ctx.acme, %{user_id: ctx.ops})
      refused!(ctx, ctx.phone, ctx.laptop, 7070)
      refused!(ctx, ctx.phone, tablet, 7071)
      events = for table <- [NodeServiceEvent, ReachGrantEvent], do: Repo.aggregate(table, :count)

      # To another person's device, as that person; to its owner's own device
      # there, as its owner.
      for {person, destination, choice} <- [
            {ctx.ada, ctx.laptop, %{reach: "this_machine", expires_at: in_an_hour()}},
            {ctx.ops, tablet, %{reach: "all_my_machines"}}
          ] do
        assert %{"id" => id, "can_allow" => false} = listed(ctx, person)[{ctx.phone, destination}]
        page = "/networks/#{ctx.acme}/refusals/#{id}"
        assert %{"kinds" => []} = call!(ctx.cred, :get, page, 200, %{}, acting(person))

        assert %{"error" => "not_allowable"} =
                 call!(
                   ctx.cred,
                   :post,
                   "#{page}/allow",
                   409,
                   Map.put(choice, :kind, "api"),
                   acting(person)
                 )
      end

      assert events ==
               for(
                 table <- [NodeServiceEvent, ReachGrantEvent],
                 do: Repo.aggregate(table, :count)
               )

      assert held(ctx, ctx.phone) == []
    end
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
    # A service that is not for others keeps a policy's rules off its port
    # where it stands on a device of the network's own
    # (`Sixnet.Overlay.Policy.Compiler.shut_port/1`). No door writes one on a
    # device that is there by a link, so the row is made here.
    for kind <- [:vmrunner, :site_runtime], status <- [:declared, :approved] do
      test "a #{status} #{kind} on the exported port shuts nothing, and its removal opens nothing",
           ctx do
        id = put_before!(ctx, ctx.server, 5432, %{kind: "api"})

        Repo.update_all(from(s in NodeService, where: s.id == ^id),
          set: [kind: unquote(kind), status: unquote(status)]
        )

        assert in_consumer(ctx, ctx.server).admitted == @both_allow.admitted

        assert %{"allowed" => true, "basis" => "acl_policy", "reach_grant_id" => nil} =
                 check(ctx, ctx.server, 5432)

        call!(
          ctx.cred,
          :delete,
          "/networks/#{ctx.acme}/services/#{id}",
          200,
          %{},
          acting(ctx.ada)
        )

        settle()

        assert %{paths: [], admitted: admitted} = in_consumer(ctx, ctx.server)
        assert admitted == @both_allow.admitted
      end
    end

    # The ceiling is asked of the place and not of the kind, so a service of a
    # kind the tenant defined is under it as the nine are, and the report
    # lists it by its word. A kind whose reach is `gateway` was never one a
    # door wrote here: it is declared only on a server the network owns.
    for reach <- ~w(open owner) do
      test "a service of a kind the tenant defined, reach #{reach}, opens nothing and is listed",
           ctx do
        name = "mine_#{unquote(reach)}"
        call!(ctx.cred, :put, "/service-kinds/#{name}", 200, %{reach: unquote(reach)})
        path = "/networks/#{ctx.acme}/nodes/#{ctx.server}/services/9090"

        %{"id" => id, "kind" => ^name, "state" => "approved"} =
          before_the_rule(ctx, ctx.server, fn ->
            call!(ctx.cred, :put, path, 200, %{kind: name, approve: true}, acting(ctx.ada))
          end)

        settle()

        assert in_consumer(ctx, ctx.server).admitted == @both_allow.admitted
        refute Enum.any?(config(ctx.server)["services"], &(&1["org"] == ctx.acme_slug))
        assert %{"allowed" => false} = check(ctx, ctx.server, 9090)

        assert [%{service_id: ^id, kind: ^name, port: 9090, status: :approved}] =
                 OrgLinks.guest_services()

        assert capture_io(fn -> Release.link_guest_services_report() end) =~
                 "    #{name} 9090, approved (service #{id}): "
      end
    end

    # A withdrawn service keeps its port, and the port takes a service again
    # under the same kind or, with `rekind`, another. Either is a service put
    # on the device, and is refused as one.
    test "a withdrawn service there is not put back, under its own kind or another", ctx do
      call!(ctx.cred, :put, "/service-kinds/mine", 200, %{reach: "open"})
      call!(ctx.cred, :put, "/service-kinds/other", 200, %{reach: "open"})
      path = "/networks/#{ctx.acme}/nodes/#{ctx.server}/services/9090"

      %{"id" => id} =
        before_the_rule(ctx, ctx.server, fn ->
          call!(ctx.cred, :put, path, 200, %{kind: "mine", approve: true}, acting(ctx.ada))
        end)

      call!(ctx.cred, :delete, "/networks/#{ctx.acme}/services/#{id}", 200, %{}, acting(ctx.ada))
      events = Repo.aggregate(NodeServiceEvent, :count)

      for body <- [%{kind: "mine"}, %{kind: "other", rekind: true}, %{kind: "api", rekind: true}] do
        assert %{"error" => "node_not_active"} =
                 call!(ctx.cred, :put, path, 409, body, acting(ctx.ada))
      end

      # Another kind without `rekind` is refused by the port's own word, as
      # on any device.
      assert %{"error" => "port_taken", "kind" => "mine", "withdrawn" => true} =
               call!(ctx.cred, :put, path, 409, %{kind: "api"}, acting(ctx.ada))

      assert Repo.aggregate(NodeServiceEvent, :count) == events
      assert %NodeService{status: :removed} = Repo.get!(NodeService, id)
      assert in_consumer(ctx, ctx.server).admitted == @both_allow.admitted
    end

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

  describe "paths written before the rule" do
    # A path the phone was given to a service on ada's laptop, and the
    # platform's own from the phone to the consumer's gateway, as a gateway's
    # approval wrote one for every active place.
    defp held_before!(ctx) do
      service = service!(ctx.cred, ctx.acme, ctx.laptop, 7070)

      before_the_rule(ctx, ctx.phone, fn ->
        reach(ctx, 201, explicit(ctx.phone, service))

        {:ok, [_to_the_gateway]} =
          Grants.derive_platform_defaults(Actor.system(:test), guest!(ctx.phone, ctx.acme))
      end)

      service
    end

    defp check_from(ctx, source, destination, port) do
      query = URI.encode_query(%{from: source, to: destination, port: port})
      call!(ctx.cred, :get, "/networks/#{ctx.acme}/check?#{query}", 200)
    end

    test "a path a linked device holds opens nothing, to a device or to the gateway", ctx do
      service = held_before!(ctx)
      settle()

      # The rows stand as they were written.
      standing = [{:explicit, :api, 7070, :active}, {:platform_default, :gateway, 443, :active}]
      assert Enum.sort(held(ctx, ctx.phone)) == standing

      # No World lets its address there open a connection.
      at = guest_address(guest!(ctx.phone, ctx.acme))
      for node <- [ctx.phone, ctx.laptop, gateway(ctx)], do: assert(opens_from(node, at) == [])
      assert %{"allowed" => false} = check_from(ctx, ctx.phone, ctx.laptop, 7070)
      assert %{"allowed" => false} = check_from(ctx, ctx.phone, gateway(ctx), 443)

      # What both allow is as it was, and so is its way to its own gateway.
      assert in_consumer(ctx, ctx.phone) == @both_allow
      home = address!(ctx.partner, ctx.phone)
      assert [%{"port_ranges" => [[443, 443]]}] = opens_from(ctx.phone, home)

      # Asked for again, the path is refused and stays as it is.
      events = Repo.aggregate(ReachGrantEvent, :count)
      later = %{explicit(ctx.phone, service) | expires_at: in_a_day()}
      assert %{"error" => "node_not_active"} = reach(ctx, 409, later)
      assert Repo.aggregate(ReachGrantEvent, :count) == events
    end

    test "a path to a service on a linked device is not opened again, extended or added to",
         ctx do
      api = put_before!(ctx, ctx.server, 9090, %{kind: "api"})
      other = node!(ctx.acme, %{user_id: ctx.ada})
      events = Repo.aggregate(ReachGrantEvent, :count)

      later = %{explicit(ctx.laptop, api) | expires_at: in_a_day()}

      for asked <- [explicit(other, api), operator(other, api), later] do
        assert %{"error" => "node_not_active"} = reach(ctx, 409, asked)
      end

      # The writer beside that door refuses it too.
      assert {:error, :node_not_active} = Overlay.grant_reach(manager(ctx), asked(other, api))

      assert Repo.aggregate(ReachGrantEvent, :count) == events
      assert held(ctx, other) |> Enum.filter(&match?({_basis, :api, 9090, _status}, &1)) == []
    end

    test "a refused connection it made stays listed while a path it holds stands", ctx do
      held_before!(ctx)
      refused!(ctx, ctx.phone, ctx.laptop, 7070)

      assert %{"id" => id, "can_allow" => false} = listed(ctx, ctx.ada)[{ctx.phone, ctx.laptop}]
      page = "/networks/#{ctx.acme}/refusals/#{id}"

      assert %{"open" => nil, "kinds" => []} =
               call!(ctx.cred, :get, page, 200, %{}, acting(ctx.ada))
    end

    # The two paths `held_before!/1` leaves, and no edge for either: in the
    # phone's World, the far ends' or `check`. Asked for again, the path is
    # refused.
    defp stands_and_opens_nothing!(ctx, service, place) do
      assert %NodeGrant{status: ^place, link_id: link} = guest = guest!(ctx.phone, ctx.acme)
      assert link

      assert Enum.sort(held(ctx, ctx.phone)) ==
               [{:explicit, :api, 7070, :active}, {:platform_default, :gateway, 443, :active}]

      for node <- [ctx.phone, ctx.laptop, gateway(ctx)],
          do: assert(opens_from(node, guest_address(guest)) == [])

      for {host, port} <- [{ctx.laptop, 7070}, {gateway(ctx), 443}],
          do: assert(%{"allowed" => false} = check_from(ctx, ctx.phone, host, port))

      assert %{"error" => "node_not_active"} = reach(ctx, 409, explicit(ctx.phone, service))
    end

    defp unlink!(ctx, link) do
      call!(ctx.cred, :delete, "/networks/#{ctx.partner}/links/#{link}", 200)
      settle()
    end

    defp link_again!(ctx) do
      %{"link" => %{"id" => link}, "token" => token} =
        call!(ctx.cred, :post, "/networks/#{ctx.partner}/links", 201, %{
          consumer_slug: ctx.acme_slug
        })

      call!(ctx.cred, :post, "/networks/#{ctx.acme}/links/accept", 200, %{token: token})
      settle()
      link
    end

    # The end of a place by a link ends the place, and no path the device holds
    # there. None opens anything, whatever the place is.
    test "a path a linked device holds stands and opens nothing, as links end and are made",
         ctx do
      service = held_before!(ctx)
      settle()
      stands_and_opens_nothing!(ctx, service, :active)

      unlink!(ctx, ctx.link)
      stands_and_opens_nothing!(ctx, service, :inactive)

      link = link_again!(ctx)
      stands_and_opens_nothing!(ctx, service, :active)
      assert in_consumer(ctx, ctx.phone) == @both_allow

      unlink!(ctx, link)
      stands_and_opens_nothing!(ctx, service, :inactive)
    end

    test "nor does one once the provider no longer exports the device", ctx do
      service = held_before!(ctx)
      path = "/networks/#{ctx.partner}/nodes/#{ctx.phone}/tags"
      call!(ctx.cred, :put, path, 200, %{tags: []}, acting(ctx.ops))
      settle()
      stands_and_opens_nothing!(ctx, service, :inactive)
    end

    for place <- [:active, :inactive] do
      test "such a path ends when the place, #{place}, becomes the device's own", ctx do
        service = held_before!(ctx)
        if unquote(place) == :inactive, do: unlink!(ctx, ctx.link)
        settle()
        stands_and_opens_nothing!(ctx, service, unquote(place))

        call!(ctx.cred, :put, "/networks/#{ctx.acme}/members/#{ctx.ops}", 200)
        assert :ok = perform_job(UserGrantWorker, %{user_id: ctx.ops})
        settle()

        # The way to the gateway is the device's own now, opened afresh.
        assert %NodeGrant{status: :active, link_id: nil} = own = guest!(ctx.phone, ctx.acme)

        assert Enum.sort(held(ctx, ctx.phone)) ==
                 [{:explicit, :api, 7070, :revoked}, {:platform_default, :gateway, 443, :active}]

        assert ["granted", "revoked", "granted"] = to_the_gateway(ctx, ctx.phone)

        at = guest_address(own)
        assert opens_from(ctx.laptop, at) == []
        assert [%{"port_ranges" => [[443, 443]]}] = opens_from(gateway(ctx), at)
        assert %{"allowed" => false} = check_from(ctx, ctx.phone, ctx.laptop, 7070)
        assert %{"allowed" => true} = check_from(ctx, ctx.phone, gateway(ctx), 443)
      end

      test "such a path ends with the device's node, its place #{place}", ctx do
        held_before!(ctx)
        if unquote(place) == :inactive, do: unlink!(ctx, ctx.link)
        settle()
        at = guest_address(guest!(ctx.phone, ctx.acme))

        call!(ctx.cred, :delete, "/nodes/#{ctx.phone}", 200)
        settle()

        assert Enum.sort(held(ctx, ctx.phone)) ==
                 [{:explicit, :api, 7070, :revoked}, {:platform_default, :gateway, 443, :revoked}]

        for node <- [ctx.laptop, gateway(ctx)], do: assert(opens_from(node, at) == [])
      end

      test "such a path is ended by its id, its place #{place}, but the platform's", ctx do
        held_before!(ctx)
        if unquote(place) == :inactive, do: unlink!(ctx, ctx.link)

        ended =
          for %{basis: basis, path_id: id} <- OrgLinks.guest_held_paths(), into: %{} do
            path = "/networks/#{ctx.acme}/reach/#{id}"
            conn = call(ctx.cred, :delete, path, %{}, acting(ctx.ada))
            {basis, {conn.status, Jason.decode!(conn.resp_body)["error"]}}
          end

        assert ended == %{explicit: {200, nil}, platform_default: {409, "platform_path"}}

        assert Enum.sort(held(ctx, ctx.phone)) ==
                 [{:explicit, :api, 7070, :revoked}, {:platform_default, :gateway, 443, :active}]
      end
    end

    # What was written of the node's path to the consumer's gateway, in order.
    defp to_the_gateway(ctx, node) do
      Repo.all(
        from(event in ReachGrantEvent,
          join: path in ReachGrant,
          on: path.id == event.reach_grant_id,
          where: path.grantee_node_id == ^node and path.organization_id == ^ctx.acme,
          where: path.basis == :platform_default,
          order_by: event.seq,
          select: event.kind
        )
      )
    end

    test "a device its owner brings into the consumer is given no path to a service on it", ctx do
      ssh = put_before!(ctx, ctx.phone, 22, %{kind: "ssh"})

      call!(ctx.cred, :put, "/networks/#{ctx.acme}/members/#{ctx.ops}", 200)
      tablet = node!(ctx.acme, %{user_id: ctx.ops})

      to_the_phone = &match?({_basis, :ssh, 22, _status}, &1)
      assert Enum.filter(held(ctx, tablet), to_the_phone) == []

      # Nor when the paths of that service are derived again.
      service = Repo.get!(NodeService, ssh)
      causation = [causation_id: Services.approval_event_id(service)]
      assert {:ok, []} = OwnerReach.for_service(Actor.system(:test), service, causation)
      assert Enum.filter(held(ctx, tablet), to_the_phone) == []
    end

    # No call of `/api/v1` can meet this: each holds the lock a place is made
    # under from before it asks about the place until it has written. A
    # declaration made beside them can, for a node with no place yet, and it
    # asks again once it has that lock.
    test "a place made by a link after a declaration asked about it: the declaration is refused, and nothing is written",
         ctx do
      late = node!(ctx.partner, %{machine_id: machine!(ctx.cred, ctx.partner)})
      consumer = Repo.get!(Network, ctx.acme)
      actor = Actor.system(:test, network_id: ctx.acme)
      test = self()
      handler = {__MODULE__, :a_place_made_late, System.unique_integer([:positive])}

      # The link's place for the node, made straight after the declaration
      # has asked whether the node is there by a link, and found no place.
      :telemetry.attach(
        handler,
        [:sixnet, :repo, :query],
        fn _event, _measure, %{query: query}, _config ->
          if self() == test and query =~ ~s("link_id" IS NULL) and
               query =~ "node_grants" and not Process.get(handler, false) do
            Process.put(handler, true)

            send(
              test,
              {handler,
               Grants.ensure_link_guest(actor, late, consumer, ctx.link, {"late", "partner"})}
            )
          end
        end,
        nil
      )

      declared =
        Services.declare(actor, Repo.get!(Node, late), %{
          organization_id: ctx.acme,
          kind: :api,
          port: 9090,
          destination: nil
        })

      :telemetry.detach(handler)
      assert_received {^handler, {:ok, %NodeGrant{link_id: link}}}
      assert link == ctx.link
      assert declared == {:error, :node_not_active}
      refute Repo.exists?(from(s in NodeService, where: s.node_id == ^late))

      settle()
      assert admits(late, guest_address(guest!(late, ctx.acme))) == []
      refute Enum.any?(config(late)["services"], &(&1["org"] == ctx.acme_slug))
    end
  end

  describe "a relay written before the rule" do
    # An approved `egress` on the server's 8443 in the consumer.
    defp relay_before!(ctx) do
      path = "/networks/#{ctx.acme}/nodes/#{ctx.server}/services/8443"
      body = %{kind: "egress", approve: true}

      before_the_rule(ctx, ctx.server, fn ->
        %{"id" => id} = call!(ctx.cred, :put, path, 200, body, acting(ctx.ada))
        id
      end)
    end

    # A relay on a server of the consumer's own.
    defp own_relay!(ctx) do
      box = node!(ctx.acme, %{machine_id: machine!(ctx.cred, ctx.acme)})
      service!(ctx.cred, ctx.acme, box, 8443, "egress")
    end

    defp exits(ctx),
      do: call!(ctx.cred, :get, "/networks/#{ctx.acme}/exits", 200, %{}, acting(ctx.ada))

    defp exit!(ctx, status, id) do
      path = "/networks/#{ctx.acme}/exit"
      call!(ctx.cred, :put, path, status, %{service_id: id}, acting(ctx.ada))
    end

    defp selections, do: Repo.aggregate(Sixnet.Overlay.OrgEgressEvent, :count)

    # A service, and a device on the network's map, as the tenant is shown
    # them.
    defp shown(ctx, service),
      do: call!(ctx.cred, :get, "/networks/#{ctx.acme}/services/#{service}", 200)

    defp on_the_map(ctx, node) do
      %{"machines" => machines} = call!(ctx.cred, :get, "/networks/#{ctx.acme}/map", 200)
      Enum.find(machines, &(&1["node_id"] == node))
    end

    defp allow_host(ctx, host) do
      path = "/networks/#{ctx.acme}/exit/allowed-hosts"
      call!(ctx.cred, :put, path, 200, %{hosts: [host]}, acting(ctx.ada))
    end

    defp admission(relay_node, source_address) do
      ask = %{source_address: source_address, host: "example.com", port: 443}
      Overlay.admit_egress(Repo.get!(Node, relay_node), ask)
    end

    # A case of the consumer's that starts, and the paths it is given to the
    # relay the consumer selected.
    defp case_starts(ctx) do
      id = UUIDv7.generate()
      path = "/networks/#{ctx.acme}/subjects/#{id}"
      call!(ctx.cred, :put, path, 200, %{kind: "runtime", label: "run"})
      node = node!(ctx.acme, %{case_runtime_id: id})
      run = Repo.get!(Sixnet.Subjects.Subject, id)
      until = DateTime.add(DateTime.utc_now(), 3600)
      scope = Actor.system(:test, network_id: ctx.acme)
      {node, Grants.derive_for_runtime_start(scope, run, expires_at: until)}
    end

    test "is not an exit: it cannot be selected and is not offered", ctx do
      relay = relay_before!(ctx)
      own = own_relay!(ctx)
      before = selections()

      assert %{"error" => "service_not_selectable"} = exit!(ctx, 409, relay)
      assert selections() == before

      assert %{
               "selected_service_id" => nil,
               "exits" => [%{"service_id" => ^own, "state" => "approved", "selected" => false}]
             } = exits(ctx)

      # The consumer's own relay is selected as ever.
      assert %{"selected_service_id" => ^own} = exit!(ctx, 200, own)
      assert %{"exits" => [%{"service_id" => ^own, "selected" => true}]} = exits(ctx)

      # With the link revoked the device's place there is still the link's.
      call!(ctx.cred, :delete, "/networks/#{ctx.partner}/links/#{ctx.link}", 200)
      settle()
      assert %NodeGrant{status: :inactive} = guest!(ctx.server, ctx.acme)
      assert %{"error" => "service_not_selectable"} = exit!(ctx, 409, relay)
      assert %{"exits" => [%{"service_id" => ^own}]} = exits(ctx)
    end

    test "one selected before the rule gives a case no path once its link is revoked", ctx do
      relay = relay_before!(ctx)
      before_the_rule(ctx, ctx.server, fn -> exit!(ctx, 200, relay) end)
      call!(ctx.cred, :delete, "/networks/#{ctx.partner}/links/#{ctx.link}", 200)
      settle()

      assert %{"selected_service_id" => ^relay, "exits" => []} = exits(ctx)
      assert {_node, {:ok, []}} = case_starts(ctx)
      assert %{"error" => "service_not_selectable"} = exit!(ctx, 409, relay)

      ask = %{source_address: address!(ctx.acme, gateway(ctx)), host: "example.com", port: 443}

      assert {:ok, %{decision: :refuse, reason: "not_selected"}} ==
               Overlay.admit_egress(Repo.get!(Node, ctx.server), ask)
    end

    test "one selected before the rule stays the selection, and is no exit", ctx do
      relay = relay_before!(ctx)
      own = own_relay!(ctx)
      before_the_rule(ctx, ctx.server, fn -> exit!(ctx, 200, relay) end)
      settle()

      # The selection is as the consumer made it, and none of the exits on
      # offer answers to it.
      assert %{
               "selected_service_id" => ^relay,
               "exits" => [%{"service_id" => ^own, "selected" => false}]
             } = exits(ctx)

      assert config(ctx.laptop)["egress"] == nil

      # Nor is it said to be the selected one where a service or a device is
      # shown.
      refute shown(ctx, relay)["selected_for_egress"]
      refute on_the_map(ctx, ctx.server)["selected_egress"]

      # A case that starts is given no path to it, and is not failed for it.
      {node, given} = case_starts(ctx)
      assert given == {:ok, []}
      assert held(ctx, node) == [{:platform_default, :gateway, 443, :active}]

      # Naming it again is refused as naming it first is, and the selection
      # stays as it was made.
      before = selections()
      assert %{"error" => "service_not_selectable"} = exit!(ctx, 409, relay)
      assert selections() == before
      assert %{"selected_service_id" => ^relay} = exits(ctx)

      # The consumer selects another, and cannot go back. Its own relay named
      # again is the decision already made: 200, and nothing written.
      assert %{"selected_service_id" => ^own} = exit!(ctx, 200, own)
      before = selections()
      assert %{"selected_service_id" => ^own} = exit!(ctx, 200, own)
      assert selections() == before
      assert %{"error" => "service_not_selectable"} = exit!(ctx, 409, relay)
      assert {_node, {:ok, [%ReachGrant{basis: :org_egress_selection}]}} = case_starts(ctx)

      %NodeService{node_id: box} = Repo.get!(NodeService, own)
      assert shown(ctx, own)["selected_for_egress"]
      assert on_the_map(ctx, box)["selected_egress"]
    end

    # Naming the selection again writes nothing and is refused only for a
    # relay on a device that is there by a link. On a node of the
    # organisation's own it is the decision already made, though the node is
    # no longer one a relay could be selected on.
    test "the selection named again is answered as ever on a node of the organisation's own",
         ctx do
      box = node!(ctx.acme, %{machine_id: machine!(ctx.cred, ctx.acme)})
      own = service!(ctx.cred, ctx.acme, box, 8443, "egress")
      assert %{"selected_service_id" => ^own} = exit!(ctx, 200, own)

      Repo.update_all(from(n in Node, where: n.id == ^box), set: [status: :revoked])
      before = selections()
      assert %{"selected_service_id" => ^own} = exit!(ctx, 200, own)
      assert selections() == before

      # Cleared, it is named for the first time and is refused as any relay
      # on such a node is.
      call!(ctx.cred, :delete, "/networks/#{ctx.acme}/exit", 200, %{}, acting(ctx.ada))
      assert %{"error" => "service_not_selectable"} = exit!(ctx, 409, own)
    end

    # The relay asks the control plane about each connection it is handed
    # (`Sixnet.Overlay.Egress`), and is answered as the organisation's relay
    # only where it is one.
    test "one selected before the rule is answered as no relay of the organisation's", ctx do
      relay = relay_before!(ctx)
      own = own_relay!(ctx)
      before_the_rule(ctx, ctx.server, fn -> exit!(ctx, 200, relay) end)
      settle()

      {run, {:ok, []}} = case_starts(ctx)
      facts = Repo.aggregate(Sixnet.Overlay.EgressFact, :count)

      # The platform's own traffic, for which the gateway's path stands with
      # no expiry, and a case's.
      for source <- [gateway(ctx), run] do
        ask = %{source_address: address!(ctx.acme, source), host: "example.com", port: 443}

        assert {:ok, %{decision: :refuse, reason: "not_selected"}} ==
                 Overlay.admit_egress(Repo.get!(Node, ctx.server), ask)
      end

      assert Repo.aggregate(Sixnet.Overlay.EgressFact, :count) == facts

      # A relay of the consumer's own is answered as its relay.
      exit!(ctx, 200, own)
      %NodeService{node_id: box} = Repo.get!(NodeService, own)
      ask = %{source_address: address!(ctx.acme, gateway(ctx)), host: "example.com", port: 443}

      assert {:ok, %{decision: :admit, fact_id: _}} =
               Overlay.admit_egress(Repo.get!(Node, box), ask)
    end

    # The relay's second boundary (`Sixnet.Overlay.Egress`): a source is
    # admitted on a path that stands, and a device that is there by a link is
    # given none.
    test "a case that is there by a link is not admitted to the organisation's relay", ctx do
      own = own_relay!(ctx)
      exit!(ctx, 200, own)
      allow_host(ctx, "example.com")
      %NodeService{node_id: box} = Repo.get!(NodeService, own)

      # A case of the provider's, exported to the consumer, with a path to the
      # relay written before the rule.
      id = UUIDv7.generate()
      subject = "/networks/#{ctx.partner}/subjects/#{id}"
      call!(ctx.cred, :put, subject, 200, %{kind: "runtime", label: "run"})
      guest = node!(ctx.partner, %{case_runtime_id: id})
      tags = "/networks/#{ctx.partner}/nodes/#{guest}/tags"
      call!(ctx.cred, :put, tags, 200, %{tags: [@export_tag]}, acting(ctx.ops))
      settle()
      assert %NodeGrant{status: :active, link_id: link} = guest!(guest, ctx.acme)
      assert is_binary(link)

      before_the_rule(ctx, guest, fn -> reach(ctx, 201, explicit(guest, own)) end)
      assert held(ctx, guest) == [{:explicit, :egress, 8443, :active}]

      assert {:ok, %{decision: :refuse, reason: "no_reach_grant"}} =
               admission(box, address!(ctx.acme, guest))

      # A case of the consumer's own, on the path its start gave it, is
      # admitted to the same host.
      {run, {:ok, [%ReachGrant{}]}} = case_starts(ctx)
      assert {:ok, %{decision: :admit}} = admission(box, address!(ctx.acme, run))

      # With its link revoked the guest's address there is no source at all.
      call!(ctx.cred, :delete, "/networks/#{ctx.partner}/links/#{ctx.link}", 200)
      settle()

      assert {:ok, %{decision: :refuse, reason: "unknown_source"}} =
               admission(box, address!(ctx.acme, guest))
    end

    # Whose a place is, is asked of the node's place in the organisation the
    # relay is in. A box of the consumer's own that the consumer exports to
    # another network is there by a link, and here in its own right.
    test "the organisation's own relay on a box it exports elsewhere is its exit as ever", ctx do
      own = own_relay!(ctx)
      %NodeService{node_id: box} = Repo.get!(NodeService, own)
      elsewhere = network!(ctx.cred)
      slug = Repo.get!(Network, elsewhere).slug

      call!(ctx.cred, :put, "/networks/#{ctx.acme}/policy", 200, %{
        policy:
          ~s({"tagOwners":{"#{@export_tag}":["*"]},"exports":[{"to":"#{slug}","dst":["#{@export_tag}"],"ip":["tcp:5432"]}]})
      })

      tags = "/networks/#{ctx.acme}/nodes/#{box}/tags"
      call!(ctx.cred, :put, tags, 200, %{tags: [@export_tag]}, acting(ctx.ada))

      %{"token" => token} =
        call!(ctx.cred, :post, "/networks/#{ctx.acme}/links", 201, %{consumer_slug: slug})

      call!(ctx.cred, :post, "/networks/#{elsewhere}/links/accept", 200, %{token: token})
      settle()
      assert %NodeGrant{status: :active, link_id: link} = guest!(box, elsewhere)
      assert is_binary(link)

      # Selected, and named again.
      assert %{"selected_service_id" => ^own} = exit!(ctx, 200, own)
      assert %{"selected_service_id" => ^own} = exit!(ctx, 200, own)

      assert %{"exits" => [%{"service_id" => ^own, "selected" => true}]} = exits(ctx)
      assert shown(ctx, own)["selected_for_egress"]
      assert on_the_map(ctx, box)["selected_egress"]

      # A case that starts is given its path, and the relay is answered as
      # the organisation's.
      assert {_run, {:ok, [%ReachGrant{basis: :org_egress_selection}]}} = case_starts(ctx)
      assert {:ok, %{decision: :admit}} = admission(box, address!(ctx.acme, gateway(ctx)))
    end

    test "one selected before the rule is cleared as ever", ctx do
      relay = relay_before!(ctx)
      before_the_rule(ctx, ctx.server, fn -> exit!(ctx, 200, relay) end)

      assert %{"selected_service_id" => nil} =
               call!(ctx.cred, :delete, "/networks/#{ctx.acme}/exit", 200, %{}, acting(ctx.ada))

      assert %{"selected_service_id" => nil, "exits" => []} = exits(ctx)
    end
  end

  # Whose a place is, is read off `node_grants.link_id` for as long as the
  # row stands. So the row it names stays.
  describe "a link that has guest places" do
    test "cannot be deleted, standing or revoked", ctx do
      link = Repo.get!(OrgLink, ctx.link)

      refused = fn ->
        assert_raise Ecto.ConstraintError,
                     ~r/"node_grants_link_id_fkey" \(foreign_key_constraint\)/,
                     fn ->
                       Repo.delete(link)
                     end

        assert %Postgrex.Error{postgres: %{code: :foreign_key_violation}} =
                 catch_error(Repo.delete_all(from(l in OrgLink, where: l.id == ^ctx.link)))
      end

      refused.()

      call!(ctx.cred, :delete, "/networks/#{ctx.partner}/links/#{ctx.link}", 200)
      settle()
      assert %OrgLink{status: :revoked} = Repo.get!(OrgLink, ctx.link)

      for host <- [ctx.phone, ctx.server] do
        assert %NodeGrant{status: :inactive, link_id: link_id} = guest!(host, ctx.acme)
        assert link_id == ctx.link
      end

      refused.()
      assert Repo.get!(OrgLink, ctx.link)
    end

    test "is all the database keeps: one that made no place is not held", ctx do
      other = network!(ctx.cred)
      slug = Repo.get!(Network, other).slug

      %{"link" => %{"id" => pending}} =
        call!(ctx.cred, :post, "/networks/#{ctx.partner}/links", 201, %{consumer_slug: slug})

      refute Repo.exists?(from(g in NodeGrant, where: g.link_id == ^pending))
      assert {1, nil} = Repo.delete_all(from(l in OrgLink, where: l.id == ^pending))
    end

    # Links end by status. A network's deletion would take its links with it
    # (`org_links.provider_org_id`, `consumer_org_id`), so that is asked too.
    test "and nothing in lib deletes a link, or a network" do
      named = ~r/\bOrgLink\b|\borg_links\b|\bNetwork\b(?!\.ref)|\bnetworks\b/

      deletes =
        for file <- Path.wildcard("lib/**/*.ex"),
            source = File.read!(file),
            [{at, length}] <-
              Regex.scan(~r/\bdelete(_all)?!?\(|\bDELETE\s+FROM\b|\bTRUNCATE\b/, source,
                return: :index,
                capture: :first
              ),
            statement = statement(source, at, length),
            statement =~ named,
            do: {file, statement}

      assert deletes == []

      # The scan does find one: it is asked of a delete that is there.
      assert statement("Repo.delete_all(from(l in OrgLink, where: l.id == ^id))\nnext", 5, 11) =~
               named

      assert Enum.any?(Path.wildcard("lib/**/*.ex"), &(File.read!(&1) =~ ~r/\bdelete_all\(/))
    end

    # A call with its arguments, to the bracket that closes it; a statement of
    # SQL to the end of its line and the two after.
    defp statement(source, at, length) do
      rest = binary_part(source, at, byte_size(source) - at)

      if String.ends_with?(binary_part(source, at, length), "(") do
        rest
        |> String.graphemes()
        |> Enum.reduce_while({0, []}, fn char, {depth, seen} ->
          depth = depth + if(char == "(", do: 1, else: 0) - if(char == ")", do: 1, else: 0)

          if depth == 0 and char == ")",
            do: {:halt, {0, seen}},
            else: {:cont, {depth, [char | seen]}}
        end)
        |> elem(1)
        |> Enum.reverse()
        |> Enum.join()
      else
        rest |> String.split("\n") |> Enum.take(3) |> Enum.join("\n")
      end
    end
  end

  describe "the report" do
    defp written do
      for table <- [NodeServiceEvent, ReachGrantEvent, NodeGrantEvent, Oban.Job],
          do: Repo.aggregate(table, :count)
    end

    defp report, do: capture_io(fn -> Release.link_guest_services_report() end)

    test "has a line of totals under each heading where no such row stands", ctx do
      # The provider's own service on its own device is not one, nor is the
      # path the provider's gateway holds to it, nor the device's own to its
      # own gateway.
      service!(ctx.cred, ctx.partner, ctx.phone, 8443)

      assert OrgLinks.guest_services() == []
      assert OrgLinks.guest_held_paths() == []

      assert report() ==
               """
               Services on devices that are there by a link:
               0 services on devices that are there by a link (0 approved), in 0 networks: \
               0 paths to them, 0 drawn today

               Paths held by devices that are there by a link:
               0 paths held by devices that are there by a link, in 0 networks: 0 drawn today
               """
    end

    test "lists each service with its paths, says which are drawn today, and writes nothing",
         ctx do
      api = allowed_before!(ctx)
      credential = node_credential!(ctx.phone)
      beat = %{version: "0.4.1", services: [%{kind: "api", port: 8081}]}
      before_the_rule(ctx, ctx.phone, fn -> beat(ctx.partner, ctx.phone, credential, beat) end)
      db = put_before!(ctx, ctx.server, 9091, %{kind: "db", destination: "10.0.0.5:5432"})
      own = service!(ctx.cred, ctx.acme, ctx.laptop, 7070)
      before_the_rule(ctx, ctx.phone, fn -> reach(ctx, 201, explicit(ctx.phone, own)) end)

      # And a path the server holds to the phone's service: listed under the
      # service, once.
      before_the_rule(ctx, ctx.phone, fn ->
        before_the_rule(ctx, ctx.server, fn -> reach(ctx, 201, explicit(ctx.server, api)) end)
      end)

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

      until = fn service, node ->
        from(r in ReachGrant, where: r.service_id == ^service and r.grantee_node_id == ^node)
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
                 paths: [%{open?: true}, %{open?: true}, %{open?: true}]
               },
               %{port: 8081, status: :declared, paths: []},
               %{
                 port: 9091,
                 kind: "db",
                 paths: [%{basis: :explicit}, %{basis: :platform_default}]
               }
             ] =
               Enum.sort_by(OrgLinks.guest_services(), & &1.port)

      # A service's paths by basis, then by the label of the device that
      # holds each.
      to_the_api =
        [{laptop, ctx.laptop}, {server, ctx.server}]
        |> Enum.sort()
        |> Enum.map(fn {label, node} ->
          "      explicit from #{label} (node #{node}), until #{until.(api, node)}, drawn today"
        end)

      of_phone =
        [
          "  #{phone} (node #{ctx.phone}), there by a link from #{ctx.partner_slug}, its place there active",
          "    api 8080, approved (service #{api}): 3 paths, 3 drawn today"
        ] ++
          to_the_api ++
          [
            "      platform_default from #{door} (node #{gateway(ctx)}), no expiry, drawn today",
            "    api 8081, declared (service #{copy}): no paths"
          ]

      of_server = [
        "  #{server} (node #{ctx.server}), there by a link from #{ctx.partner_slug}, its place there active",
        "    db 9091, approved (service #{db}): 2 paths, 2 drawn today",
        "      explicit from #{laptop} (node #{ctx.laptop}), until #{until.(db, ctx.laptop)}, drawn today",
        "      platform_default from #{door} (node #{gateway(ctx)}), no expiry, drawn today"
      ]

      # In the order of the devices' labels there.
      devices =
        [{phone, of_phone}, {server, of_server}]
        |> Enum.sort_by(&elem(&1, 0))
        |> Enum.flat_map(&elem(&1, 1))

      # Each device was given the platform's path to the consumer's gateway
      # when its service was approved, and the phone a path to ada's laptop.
      [door_service] =
        Repo.all(
          from(s in NodeService,
            where: s.organization_id == ^ctx.acme and s.kind == :gateway,
            select: s.id
          )
        )

      path = fn service, node ->
        Repo.get_by!(ReachGrant, service_id: service, grantee_node_id: node).id
      end

      to_the_door = fn node ->
        "    platform_default to gateway 443 on #{door} " <>
          "(node #{gateway(ctx)}, service #{door_service}), no expiry, " <>
          "path #{path.(door_service, node)}, drawn today"
      end

      held_by_phone = [
        "  #{phone} (node #{ctx.phone}), there by a link from #{ctx.partner_slug}, " <>
          "its place there active: 2 paths, 2 drawn today",
        "    explicit to api 7070 on #{laptop} (node #{ctx.laptop}, service #{own}), " <>
          "until #{until.(own, ctx.phone)}, path #{path.(own, ctx.phone)}, drawn today",
        to_the_door.(ctx.phone)
      ]

      held_by_server = [
        "  #{server} (node #{ctx.server}), there by a link from #{ctx.partner_slug}, " <>
          "its place there active: 1 path, 1 drawn today",
        to_the_door.(ctx.server)
      ]

      holders =
        [{phone, held_by_phone}, {server, held_by_server}]
        |> Enum.sort_by(&elem(&1, 0))
        |> Enum.flat_map(&elem(&1, 1))

      network = "network #{ctx.acme} (#{ctx.acme_slug}), tenant #{tenant}"

      assert report() ==
               Enum.join(
                 ["Services on devices that are there by a link:", network] ++
                   devices ++
                   [
                     "3 services on devices that are there by a link (2 approved), in 1 networks: " <>
                       "5 paths to them, 5 drawn today",
                     "",
                     "Paths held by devices that are there by a link:",
                     network
                   ] ++
                   holders ++
                   [
                     "3 paths held by devices that are there by a link, in 1 networks: " <>
                       "3 drawn today",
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
                 "5 paths to them, 0 drawn today"

      assert report() =~
               "3 paths held by devices that are there by a link, in 1 networks: 0 drawn today"
    end

    test "leaves out a service that was removed and a path that was revoked", ctx do
      api = allowed_before!(ctx)
      db = put_before!(ctx, ctx.server, 9091, %{kind: "db", destination: "10.0.0.5:5432"})
      own = service!(ctx.cred, ctx.acme, ctx.laptop, 7070)

      %{"id" => held} =
        before_the_rule(ctx, ctx.phone, fn -> reach(ctx, 201, explicit(ctx.phone, own)) end)

      [to_the_api] =
        Repo.all(
          from(r in ReachGrant,
            where: r.service_id == ^api and r.grantee_node_id == ^ctx.laptop,
            select: r.id
          )
        )

      settle()

      assert [%{service_id: ^api, paths: [_, _]}, %{service_id: ^db, paths: [_, _]}] =
               Enum.sort_by(OrgLinks.guest_services(), & &1.port)

      assert [:explicit, :platform_default, :platform_default] =
               OrgLinks.guest_held_paths() |> Enum.map(& &1.basis) |> Enum.sort()

      # The consumer removes the server's service, revokes the laptop's path to
      # the phone's and the path the phone holds.
      for path <- ["services/#{db}", "reach/#{to_the_api}", "reach/#{held}"] do
        call!(ctx.cred, :delete, "/networks/#{ctx.acme}/#{path}", 200, %{}, acting(ctx.ada))
      end

      assert [%{service_id: ^api, paths: [%{basis: :platform_default}]}] =
               OrgLinks.guest_services()

      assert [%{basis: :platform_default}, %{basis: :platform_default}] =
               OrgLinks.guest_held_paths()

      assert report() =~
               "1 services on devices that are there by a link (1 approved), in 1 networks: " <>
                 "1 paths to them, 1 drawn today"

      assert report() =~
               "2 paths held by devices that are there by a link, in 1 networks: 2 drawn today"
    end

    test "says of a relay that it is the network's selected exit", ctx do
      relay = relay_before!(ctx)
      api = put_before!(ctx, ctx.phone, 9090, %{kind: "api"})

      assert [
               %{service_id: ^api, selected_exit?: false},
               %{service_id: ^relay, selected_exit?: false}
             ] =
               Enum.sort_by(OrgLinks.guest_services(), & &1.kind)

      refute report() =~ "selected exit"

      before_the_rule(ctx, ctx.server, fn -> exit!(ctx, 200, relay) end)

      assert [
               %{service_id: ^api, selected_exit?: false},
               %{service_id: ^relay, selected_exit?: true}
             ] =
               Enum.sort_by(OrgLinks.guest_services(), & &1.kind)

      assert report() =~
               "    egress 8443, approved, the network's selected exit (service #{relay}): "

      assert report() =~ "    api 9090, approved (service #{api}): "

      assert report() =~
               "2 services on devices that are there by a link " <>
                 "(2 approved, 1 a network's selected exit), in 1 networks: "

      # Another network's selection of a relay of its own is not this one's.
      call!(ctx.cred, :delete, "/networks/#{ctx.acme}/exit", 200, %{}, acting(ctx.ada))
      refute report() =~ "selected exit"
    end

    test "gives the `basis_ref` of a path that has one", ctx do
      api = service!(ctx.cred, ctx.acme, ctx.laptop, 7070)
      body = operator(ctx.server, api)
      before_the_rule(ctx, ctx.server, fn -> reach(ctx, 201, body) end)

      assert %{path_id: path, basis_ref: ref} =
               Enum.find(OrgLinks.guest_held_paths(), &(&1.basis == :machine_operator))

      assert ref == body.basis_ref
      assert report() =~ ", no expiry, path #{path}, basis_ref #{ref}, drawn today\n"
    end

    test "shows five paths of a service and counts the rest, and every path of a device", ctx do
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

      # And seven paths the phone holds: the platform's to the gateway, and
      # one to each of six services of the consumer's own.
      before_the_rule(ctx, ctx.phone, fn ->
        for port <- 7070..7075 do
          own = service!(ctx.cred, ctx.acme, ctx.laptop, port)
          reach(ctx, 201, explicit(ctx.phone, own))
        end
      end)

      [of_services, of_paths] =
        report() |> String.split("\n\n") |> Enum.map(&String.split(&1, "\n", trim: true))

      assert Enum.at(of_services, 3) =~
               "api 9090, approved (service #{api}): 7 paths, 7 drawn today"

      assert Enum.count(of_services, &(&1 =~ ~r/^      explicit from /)) == 5
      assert Enum.at(of_services, -2) == "      and 2 more"

      assert Enum.at(of_paths, 2) =~ "its place there active: 7 paths, 7 drawn today"
      assert Enum.count(of_paths, &(&1 =~ ~r/^    explicit to api 707\d on /)) == 6
      assert Enum.at(of_paths, -2) =~ "    platform_default to gateway 443 on "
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
