defmodule SixnetWeb.Api.PlaceChangesHandsTest do
  @moduledoc """
  docs/policy.md, "Links between organisations": a person's device is in an
  organisation in its own right while the person is a member there. While they
  are not, it is there by a link whose export names it, if there is one.

  It has one place there, which moves from the one to the other: the address
  stays, the name says whose it is, and nothing that was opened under the one
  stands under the other.

  A machine's device has no owner who joins or leaves, and is left where the
  link put it.
  """

  use SixnetWeb.ConnCase, async: true
  use Oban.Testing, repo: Sixnet.Repo

  import Ecto.Query
  import ExUnit.CaptureIO
  import ExUnit.CaptureLog
  import Sixnet.OrgLinkFixtures
  import Sixnet.OverlayFixtures
  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.NetworkPolicy
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaim
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeGrantEvent
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.Nodes
  alias Sixnet.Overlay.OrgLinks
  alias Sixnet.Overlay.ReachGrant
  alias Sixnet.Overlay.ReachGrants
  alias Sixnet.Overlay.Render.Store
  alias Sixnet.Overlay.Renders
  alias Sixnet.Overlay.Services
  alias Sixnet.Overlay.UserGrantWorker
  alias Sixnet.Overlay.UserGrants
  alias Sixnet.Release
  alias Sixnet.Repo

  @theirs "its owner is a member"

  # `ops` is in the provider alone. The provider exports their phone, and a
  # machine's server, to the consumer on tcp 5432, and the consumer lets ada
  # reach what the link brings there.
  setup do
    ctx = linked!()
    phone = node!(ctx.partner, %{user_id: ctx.ops_id})
    tag!(ctx, phone)
    settle()

    [server] = ctx.hosts

    Map.merge(ctx, %{
      phone: phone,
      server: server,
      ops: ctx.ops_id,
      own_name: Repo.get!(Node, phone).name,
      link_name: "#{Repo.get!(Node, phone).name}.#{ctx.partner_org.slug}"
    })
  end

  defp joins!(ctx, network \\ nil) do
    joined!(ctx, network)
    reconciled!(ctx)
  end

  defp joined!(ctx, network \\ nil),
    do: call!(ctx.cred, :put, "/networks/#{network || ctx.acme}/members/#{ctx.ops}", 200)

  defp reconciled!(ctx), do: assert(:ok = perform_job(UserGrantWorker, %{user_id: ctx.ops}))

  # The removal reconciles before it answers.
  defp left!(ctx, network \\ nil) do
    answer = call(ctx.cred, :delete, "/networks/#{network || ctx.acme}/members/#{ctx.ops}")
    assert answer.status in 200..299
  end

  defp sweep, do: OrgLinks.sweep(Actor.system(:link_sweep))

  defp revoke_link!(ctx) do
    call!(ctx.cred, :delete, "/networks/#{ctx.partner}/links/#{ctx.link_id}", 200)
    settle()
  end

  # The kinds of the events of the device's place in the consumer, in order,
  # with the reason or the link each names.
  defp story(ctx, node \\ nil) do
    %NodeGrant{id: id} = grant(node || ctx.phone, ctx.acme)

    Repo.all(from(e in NodeGrantEvent, where: e.node_grant_id == ^id, order_by: e.seq, select: e))
    |> Enum.map(fn
      %{kind: "deactivated", payload: %{"reason" => reason}} -> {:ended, reason}
      %{kind: "tags_set", payload: %{"tags" => tags}} -> {:tags, tags}
      %{kind: kind, payload: %{"link_id" => nil}} -> {kind, :own}
      %{kind: kind, payload: %{"link_id" => _link}} -> {kind, :link}
      %{kind: kind} -> {kind, nil}
    end)
  end

  defp check(ctx, host \\ nil, port \\ 5432) do
    query = URI.encode_query(%{from: ctx.ada_laptop, to: host || ctx.phone, port: port})
    call!(ctx.cred, :get, "/networks/#{ctx.acme}/check?#{query}", 200)
  end

  defp entry(ctx, node \\ nil),
    do: call!(ctx.cred, :get, "/networks/#{ctx.acme}/nodes/#{node || ctx.phone}", 200)

  # In the consumer in its own right, as a tenant and a device see it.
  defp own!(ctx) do
    settle()
    place = guest!(ctx.phone, ctx.acme)
    assert %NodeGrant{status: :active, link_id: nil} = place
    assert place.dns_label == ctx.own_name
    assert %{"status" => "active", "dns_label" => label} = entry(ctx)
    assert label == ctx.own_name

    # The `link:` rule is about what the link brings, and it is not that.
    assert %{"allowed" => false} = check(ctx)
    assert admits(ctx.phone, guest_address(place)) |> from_the_laptop(ctx) == []
    place
  end

  # There by the link, and reached as both organisations allow.
  defp the_links!(ctx, link \\ nil) do
    settle()
    link = link || ctx.link_id
    place = guest!(ctx.phone, ctx.acme)
    assert %NodeGrant{status: :active, link_id: ^link} = place
    assert %{"status" => "active", "dns_label" => label} = entry(ctx)
    assert label == place.dns_label
    assert %{"allowed" => true} = check(ctx)

    assert [%{"port_ranges" => [[5432, 5432]]}] =
             ctx.phone |> admits(guest_address(place)) |> from_the_laptop(ctx)

    place
  end

  defp from_the_laptop(filters, ctx) do
    from = guest_address(guest!(ctx.ada_laptop, ctx.acme))
    Enum.filter(filters, &(&1["src"] == "#{from}/128"))
  end

  # Nothing stands on the device in the consumer, and it holds nothing there.
  defp opened(ctx, node \\ nil) do
    node = node || ctx.phone

    services =
      Repo.all(
        from(s in NodeService,
          where: s.node_id == ^node and s.organization_id == ^ctx.acme and s.status != :removed,
          select: s.id
        )
      )

    paths =
      Repo.all(
        from(r in ReachGrant,
          join: s in NodeService,
          on: s.id == r.service_id,
          where: r.organization_id == ^ctx.acme and r.status == :active,
          where: r.grantee_node_id == ^node or s.node_id == ^node,
          select: {r.basis, r.grantee_node_id == ^node, s.kind}
        )
      )

    {length(services), Enum.sort(paths)}
  end

  defp put_service(ctx, status, port, kind) do
    path = "/networks/#{ctx.acme}/nodes/#{ctx.phone}/services/#{port}"
    call!(ctx.cred, :put, path, status, %{kind: kind, approve: true}, acting(ctx.ops))
  end

  defp open_path(ctx, status, from, service) do
    attrs = %{node_id: from, service_id: service, expires_at: in_an_hour()}
    call!(ctx.cred, :post, "/networks/#{ctx.acme}/reach", status, attrs, acting(ctx.ada_id))
  end

  # A connection the source reports as refused in the consumer.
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

    %{"refusals" => listed} = refusals_shown(ctx)
    Enum.find(listed, &(&1["port"] == port))["id"]
  end

  defp refusal(ctx, id), do: Enum.find(refusals_shown(ctx)["refusals"], &(&1["id"] == id))

  # As the device's owner is shown them, who is the one who may open it.
  defp refusals_shown(ctx),
    do: call!(ctx.cred, :get, "/networks/#{ctx.acme}/refusals", 200, %{}, acting(ctx.ops))

  defp consumer(ctx), do: Repo.get!(Network, ctx.acme)

  test "the scene: the phone is in the consumer by the link", ctx do
    assert the_links!(ctx).dns_label == ctx.link_name
    assert story(ctx) == [{"granted", :link}]
  end

  describe "the owner joins the consumer" do
    test "the device is there in its own right, at the same address and under its own name",
         ctx do
      %{host_index: index, id: id} = the_links!(ctx)

      joins!(ctx)

      assert %NodeGrant{id: ^id, host_index: ^index} = own!(ctx)
      assert story(ctx) == [{"granted", :link}, {:ended, @theirs}, {"reactivated", :own}]

      # Once, however often it is asked, and by whoever asks.
      reconciled!(ctx)
      assert {:ok, %{ensured: [], ended: []}} = UserGrants.reconcile(ctx.ops)
      assert %{made: 0, ended: 0, refused: 0, failed: 0} = sweep()
      assert :ok = OrgLinks.sync_provider(Actor.system(:test), ctx.partner)
      assert length(story(ctx)) == 3
    end

    test "it has the paths any device there in its own right has", ctx do
      assert opened(ctx) == {0, []}
      joins!(ctx)
      assert opened(ctx) == {0, [{:platform_default, true, :gateway}]}
      settle()

      # It takes a service, and a path to it is opened and drawn.
      %{"id" => id} = put_service(ctx, 200, 22, "ssh")
      open_path(ctx, 201, ctx.ada_laptop, id)
      settle()
      assert %{"allowed" => true} = check(ctx, ctx.phone, 22)
    end

    test "while it is not reconciled the link's place stands, and is asked for by the reconcile alone",
         ctx do
      joined!(ctx)
      the_links!(ctx)
      assert_enqueued(worker: UserGrantWorker, args: %{user_id: ctx.ops})
      reconciled!(ctx)
      own!(ctx)
    end

    test "the grant a registration owes there does it too", ctx do
      joined!(ctx)
      job = %{node_id: ctx.phone, organization_id: ctx.acme, registered_event_id: nil}
      assert :ok = perform_job(Sixnet.Overlay.GrantWorker, job)
      own!(ctx)
    end

    test "a place whose link was revoked comes back as the device's own", ctx do
      %{host_index: index} = the_links!(ctx)
      revoke_link!(ctx)
      assert %NodeGrant{status: :inactive} = grant(ctx.phone, ctx.acme)

      joins!(ctx)

      assert %NodeGrant{host_index: ^index} = own!(ctx)

      assert story(ctx) ==
               [{"granted", :link}, {:ended, "link revoked"}, {"reactivated", :own}]
    end

    test "a name another device has by then is not taken from it", ctx do
      node =
        granted_node_fixture(
          Actor.system(:test, network_id: ctx.acme),
          %{machine_id: machine!(ctx.cred, ctx.acme)},
          name: ctx.own_name
        )

      assert {_node, %NodeGrant{dns_label: taken}} = node
      assert taken == ctx.own_name

      joins!(ctx)
      assert grant(ctx.phone, ctx.acme).dns_label == "#{ctx.own_name}-2"
    end

    test "every service and path on a link's place is withdrawn as it goes", ctx do
      # Rows no door writes, on a link's place as they would stand there.
      %NodeGrant{id: id} = grant(ctx.phone, ctx.acme)
      row = from(g in NodeGrant, where: g.id == ^id)
      Repo.update_all(row, set: [link_id: nil])
      %{"id" => service} = put_service(ctx, 200, 22, "ssh")
      open_path(ctx, 201, ctx.ada_laptop, service)
      Repo.update_all(row, set: [link_id: ctx.link_id])
      assert {1, [_ | _]} = opened(ctx)

      joins!(ctx)

      # The gateway's path is the place's own and is new.
      assert opened(ctx) == {0, [{:platform_default, true, :gateway}]}
      assert %{"allowed" => false} = check(ctx, ctx.phone, 22)
    end

    test "a consumer with no gateway changes nothing until it has one", ctx do
      gateway = Grants.gateway_service(ctx.acme)
      actor = Actor.system(:test, network_id: ctx.acme)
      {:ok, _gone} = Services.remove(actor, gateway, "moved")

      joined!(ctx)
      Repo.delete_all(Oban.Job)
      # The sweep queues nobody for a network their reconcile would pass over.
      assert %{made: 0, ended: 0} = sweep()
      refute_enqueued(worker: UserGrantWorker)
      assert story(ctx) == [{"granted", :link}]
    end
  end

  describe "the owner leaves the consumer" do
    setup ctx do
      joins!(ctx)
      own!(ctx)
      :ok
    end

    test "the device is there by the link when the removal has answered", ctx do
      %{host_index: index, id: id} = own!(ctx)

      left!(ctx)

      # Before any job has run.
      assert %NodeGrant{id: ^id, host_index: ^index, status: :active} = grant(ctx.phone, ctx.acme)
      assert the_links!(ctx).dns_label == ctx.link_name

      assert Enum.drop(story(ctx), 3) ==
               [{:ended, "membership ended"}, {"reactivated", :link}]

      reconciled!(ctx)
      assert %{made: 0, ended: 0, refused: 0} = sweep()
      assert length(story(ctx)) == 5
    end

    test "nothing opened while it was its own is left, and coming back brings none of it", ctx do
      %{"id" => service} = put_service(ctx, 200, 22, "ssh")
      open_path(ctx, 201, ctx.ada_laptop, service)

      left!(ctx)

      assert opened(ctx) == {0, []}
      the_links!(ctx)
      assert %{"allowed" => false} = check(ctx, ctx.phone, 22)

      # Nor is anything opened on it now.
      assert %{"error" => "node_not_active"} = put_service(ctx, 409, 22, "ssh")
      assert %{"error" => _refused} = open_path(ctx, 409, ctx.ada_laptop, service)
      assert opened(ctx) == {0, []}

      joins!(ctx)
      own!(ctx)
      assert opened(ctx) == {0, [{:platform_default, true, :gateway}]}
    end

    # The gateway leases what its directory lists and nothing else, and closes
    # what it has leased once the directory no longer has it.
    test "the gateway's directory has its service while it is its own, and not after", ctx do
      %NodeService{node_id: gateway} = Grants.gateway_service(ctx.acme)

      directory = fn ->
        settle()
        for entry <- Store.latest_config(gateway).rendered["leasable"], do: entry["id"]
      end

      %{"id" => service} = put_service(ctx, 200, 8080, "api")
      assert service in directory.()

      before = emptied_queue()
      left!(ctx)
      assert gateway in queued_since(before)
      refute service in directory.()

      # Nor when it is its owner's own again.
      joins!(ctx)
      refute service in directory.()
    end

    test "and joins and leaves again: one place, one address, a name for each", ctx do
      %{host_index: index} = own!(ctx)

      for _ <- 1..2 do
        left!(ctx)
        assert %NodeGrant{host_index: ^index, dns_label: name} = the_links!(ctx)
        assert name == ctx.link_name
        joins!(ctx)
        assert %NodeGrant{host_index: ^index} = own!(ctx)
      end

      places = from(g in NodeGrant, where: g.node_id == ^ctx.phone)
      assert Repo.aggregate(where(places, organization_id: ^ctx.acme), :count) == 1
    end

    test "with no export that names it, it has no place there, until one does", ctx do
      path = "/networks/#{ctx.partner}/nodes/#{ctx.phone}/tags"
      call!(ctx.cred, :put, path, 200, %{tags: []}, acting(ctx.ops))

      left!(ctx)
      assert %NodeGrant{status: :inactive, link_id: nil} = grant(ctx.phone, ctx.acme)
      assert %{made: 0} = sweep()

      # The provider's own sync gives it the link's.
      tag!(ctx, ctx.phone)
      the_links!(ctx)

      assert Enum.drop(story(ctx), 3) ==
               [{:ended, "membership ended"}, {"reactivated", :link}]
    end

    test "with its link revoked, it has no place there", ctx do
      revoke_link!(ctx)
      own!(ctx)

      assert capture_log(fn -> left!(ctx) end) == ""
      assert %NodeGrant{status: :inactive, link_id: nil} = grant(ctx.phone, ctx.acme)
    end

    test "and the provider before it: no export names it, and it has no place there", ctx do
      other = network!(ctx.cred)
      gateway_fixture(Actor.new(:user, id: ctx.ada_id, network_id: other, role: :manage))
      joins!(ctx, other)

      left!(ctx, ctx.partner)
      # Its own place in the consumer is not the link's to end.
      own!(ctx)

      left!(ctx)
      assert %NodeGrant{status: :inactive} = grant(ctx.phone, ctx.acme)
      assert %NodeGrant{status: :active} = grant(ctx.phone, other)
      assert %{made: 0} = sweep()
    end

    test "their last membership ends: the device is let go, and no link has it", ctx do
      left!(ctx)
      left!(ctx, ctx.partner)

      assert %Node{status: :revoked} = Repo.get!(Node, ctx.phone)
      assert %NodeGrant{status: :inactive} = grant(ctx.phone, ctx.acme)
      assert %{made: 0} = sweep()
    end

    test "a place an administrator ended is nobody's: not the link's then, nor its own again",
         ctx do
      actor = Actor.system(:test, network_id: ctx.acme)
      {:ok, _ended} = Grants.deactivate(actor, grant(ctx.phone, ctx.acme), "an admin's decision")
      story = story(ctx)

      stands = fn ->
        assert %{made: 0, ended: 0, refused: 0} = sweep()
        assert :ok = OrgLinks.sync_provider(Actor.system(:test), ctx.partner)
        assert report() == "nothing changes hands\n"
        assert %NodeGrant{status: :inactive, link_id: nil} = grant(ctx.phone, ctx.acme)
        assert story(ctx) == story
      end

      reconciled!(ctx)
      stands.()
      left!(ctx)
      stands.()
      joins!(ctx)
      stands.()

      # Claimed since, it is as a device that has had no place there.
      later = DateTime.add(DateTime.utc_now(), 3600)
      claims = from(c in NodeClaim, where: c.node_id == ^ctx.phone and is_nil(c.ended_at))
      assert {1, _} = Repo.update_all(claims, set: [claimed_at: later])
      left!(ctx)
      assert %{made: 1} = sweep()
      the_links!(ctx)
    end

    test "a provider whose exports cannot be read does not hold them there", ctx do
      policy = Repo.get_by!(NetworkPolicy, organization_id: ctx.partner)

      Repo.update_all(from(p in NetworkPolicy, where: p.id == ^policy.id),
        set: [parsed_policy: %{"exports" => [%{"to" => ctx.acme_org.slug}]}]
      )

      log = capture_log(fn -> left!(ctx) end)
      assert log =~ "link=#{ctx.link_id}: the provider's exports could not be read"
      assert log =~ "node=#{ctx.phone} network=#{ctx.acme}: "
      assert log =~ "no place there until the links' sweep can read"

      # By ids alone: no name, and nothing of the provider's policy.
      for word <- [ctx.acme_org.slug, ctx.partner_org.slug, ctx.own_name, "exports\" =>"],
          do: refute(log =~ word)

      assert %NodeGrant{status: :inactive} = grant(ctx.phone, ctx.acme)
      refute Sixnet.Subjects.live_membership(ctx.acme, ctx.ops)

      # And the sweep does it when they can be.
      Repo.update_all(from(p in NetworkPolicy, where: p.id == ^policy.id),
        set: [parsed_policy: policy.parsed_policy]
      )

      assert %{made: 1} = sweep()
      the_links!(ctx)
    end

    test "a second link that names it takes it when the first does not", ctx do
      second = second_link!(ctx)

      # Named by both: the first of them in the order of their ids.
      left!(ctx)
      assert grant(ctx.phone, ctx.acme).link_id == Enum.min([ctx.link_id, second.id])
      joins!(ctx)

      # Named by the other of them alone, which is read all the same.
      path = "/networks/#{ctx.partner}/nodes/#{ctx.phone}/tags"
      call!(ctx.cred, :put, path, 200, %{tags: []}, acting(ctx.ops))
      left!(ctx)
      assert %NodeGrant{status: :active, dns_label: name} = place = grant(ctx.phone, ctx.acme)
      assert place.link_id == second.id
      assert name == "#{ctx.own_name}.#{second.slug}"
      joins!(ctx)

      revoke_link!(ctx)
      left!(ctx)
      assert grant(ctx.phone, ctx.acme).link_id == second.id
    end

    test "a second link takes it when the first cannot be read, and nothing waits", ctx do
      second = second_link!(ctx)

      Repo.update_all(from(p in NetworkPolicy, where: p.organization_id == ^ctx.partner),
        set: [parsed_policy: %{"exports" => [%{"to" => ctx.acme_org.slug}]}]
      )

      log = capture_log(fn -> left!(ctx) end)
      assert grant(ctx.phone, ctx.acme).link_id == second.id
      assert log =~ "link=#{ctx.link_id}: the provider's exports could not be read"
      refute log =~ "no place there"
    end

    test "a provider that is closed gives it no place, until it reopens", ctx do
      call!(ctx.cred, :put, "/networks/#{ctx.partner}/closure", 200)

      left!(ctx)
      assert %NodeGrant{status: :active} = grant(ctx.phone, ctx.partner)
      assert %NodeGrant{status: :inactive, link_id: nil} = grant(ctx.phone, ctx.acme)
      assert %{made: 0} = sweep()

      call!(ctx.cred, :delete, "/networks/#{ctx.partner}/closure", 200)
      sweep()
      the_links!(ctx)
    end

    # What a removal reads of the exports is of the person's devices alone. The
    # sweep reads the whole provider, and would make or end what differs.
    test "it has the place the whole of the provider's export says, whatever the export names",
         ctx do
      # A device is named by a handle first: `cam` is a person with a device in
      # the provider, and the name of the phone there.
      cam = UUIDv7.generate()
      call!(ctx.cred, :put, "/people/#{cam}", 200, %{label: "cam", handle: "cam"})
      call!(ctx.cred, :put, "/networks/#{ctx.partner}/members/#{cam}", 200)
      cams = node!(ctx.partner, %{user_id: cam})
      name_there = from(g in NodeGrant, where: g.id == ^grant(ctx.phone, ctx.partner).id)

      for {label, exported, names_it?} <- [
            {ctx.own_name, "*", true},
            {ctx.own_name, "tag:shared-db", true},
            {ctx.own_name, "autogroup:member", true},
            {ctx.own_name, "user:#{ctx.ops}", true},
            {ctx.own_name, "ops@partner.test", true},
            {ctx.own_name, "group:them", true},
            {ctx.own_name, "here", true},
            {ctx.own_name, address!(ctx.partner, ctx.phone), true},
            {ctx.own_name, ctx.own_name, true},
            {ctx.own_name, "user:#{cam}", false},
            {ctx.own_name, "another", false},
            {"cam", "cam", false}
          ] do
        Repo.update_all(name_there, set: [dns_label: label])

        policy = %{
          groups: %{"group:them": ["ops@partner.test"]},
          hosts: %{here: address!(ctx.partner, ctx.phone)},
          tagOwners: %{"tag:shared-db": ["*"]},
          exports: [%{to: ctx.acme_org.slug, dst: [exported], ip: ["tcp:5432"]}]
        }

        call!(ctx.cred, :put, "/networks/#{ctx.partner}/policy", 200, %{
          policy: Jason.encode!(policy)
        })

        joins!(ctx)
        left!(ctx)
        assert %NodeGrant{} = place = grant(ctx.phone, ctx.acme)
        assert {exported, place.status == :active} == {exported, names_it?}
        assert %{made: 0, ended: 0, refused: 0, failed: 0} = sweep()
        assert grant(ctx.phone, ctx.acme) == place
      end

      assert %NodeGrant{status: :active} = grant(cams, ctx.acme)
    end

    # Another organisation the owner is in, which exports everything to the
    # consumer.
    defp second_link!(ctx) do
      provider = network!(ctx.cred)
      gateway_fixture(Actor.new(:user, id: ctx.ada_id, network_id: provider, role: :manage))
      joins!(ctx, provider)

      call!(ctx.cred, :put, "/networks/#{provider}/policy", 200, %{
        policy: ~s({"exports":[{"to":"#{ctx.acme_org.slug}","dst":["*"],"ip":["tcp:5432"]}]})
      })

      %{"link" => %{"id" => id}, "token" => token} =
        call!(ctx.cred, :post, "/networks/#{provider}/links", 201, %{
          consumer_slug: ctx.acme_org.slug
        })

      call!(ctx.cred, :post, "/networks/#{ctx.acme}/links/accept", 200, %{token: token})
      %{id: id, slug: Repo.get!(Network, provider).slug}
    end
  end

  describe "a name a device has had as its own" do
    setup ctx do
      joins!(ctx)
      own!(ctx)
      :ok
    end

    defp named!(ctx, name, owner) do
      actor = Actor.system(:test, network_id: ctx.acme)
      {_node, place} = granted_node_fixture(actor, %{user_id: owner}, name: name)
      place
    end

    test "is not given to another device, and is its own again when its place is", ctx do
      left!(ctx)
      assert grant(ctx.phone, ctx.acme).dns_label == ctx.link_name

      assert named!(ctx, ctx.own_name, ctx.ada_id).dns_label == "#{ctx.own_name}-2"
      assert named!(ctx, ctx.own_name, ctx.ada_id).dns_label == "#{ctx.own_name}-3"

      joins!(ctx)
      assert grant(ctx.phone, ctx.acme).dns_label == ctx.own_name
    end

    test "is kept for it where its place, the link's since, has ended", ctx do
      left!(ctx)
      revoke_link!(ctx)

      assert %NodeGrant{status: :inactive, link_id: link, dns_label: name} =
               grant(ctx.phone, ctx.acme)

      assert {link, name} == {ctx.link_id, ctx.link_name}

      assert named!(ctx, ctx.own_name, ctx.ada_id).dns_label == "#{ctx.own_name}-2"

      joins!(ctx)
      assert grant(ctx.phone, ctx.acme).dns_label == ctx.own_name
    end

    test "is the one it had, though the device has been renamed", ctx do
      left!(ctx)
      node = Repo.get!(Node, ctx.phone)

      {:ok, _renamed} =
        Nodes.rename(Actor.system(:test, network_id: ctx.partner), node, "renamed")

      joins!(ctx)
      assert grant(ctx.phone, ctx.acme).dns_label == ctx.own_name
    end

    test "is each device's, of two a person has under one name", ctx do
      actor = Actor.system(:test, network_id: ctx.partner)
      {tablet, _place} = granted_node_fixture(actor, %{user_id: ctx.ops}, name: ctx.own_name)
      tag!(ctx, tablet.id)
      reconciled!(ctx)

      names = fn -> for id <- [ctx.phone, tablet.id], do: grant(id, ctx.acme).dns_label end
      assert names.() == [ctx.own_name, "#{ctx.own_name}-2"]

      # The second is the first to come back.
      left!(ctx)
      slug = ctx.partner_org.slug
      assert names.() == ["#{ctx.own_name}.#{slug}", "#{ctx.own_name}-2.#{slug}"]
      joined!(ctx)

      for id <- [tablet.id, ctx.phone] do
        node = Repo.get!(Node, id)
        assert {:ok, _own} = Grants.ensure(Actor.system(:test), node, consumer(ctx))
      end

      assert names.() == [ctx.own_name, "#{ctx.own_name}-2"]
    end
  end

  # What a hand-over queues is what changes the World and the config of every
  # node it touches, so that none waits for the reconciler.
  describe "once the queue is empty, every node has what a render would give it now," do
    for policy? <- [true, false] do
      test "in a network with #{if policy?, do: "a", else: "no"} policy, after each move", ctx do
        ada = "ada@acme.test"

        if unquote(policy?) do
          # The laptop reaches the phone by each of its names.
          call!(ctx.cred, :put, "/networks/#{ctx.acme}/policy", 200, %{
            policy:
              Jason.encode!(%{
                grants: [
                  %{src: [ada], dst: ["link:#{ctx.partner_org.slug}/*"], ip: ["tcp:5432"]},
                  %{src: [ada], dst: [ctx.own_name], ip: ["tcp:7000"]}
                ]
              })
          })
        else
          call!(ctx.cred, :delete, "/networks/#{ctx.acme}/policy", 200)
        end

        settle()
        emptied_queue()

        own = fn ->
          joins!(ctx)
          %{"id" => id} = put_service(ctx, 200, 22, "ssh")
          open_path(ctx, 201, ctx.ada_laptop, id)
        end

        for {move, link_id} <- [
              {own, nil},
              {fn -> left!(ctx) end, ctx.link_id},
              {fn -> joins!(ctx) end, nil},
              {fn -> left!(ctx) end, ctx.link_id},
              {fn -> revoke_link(ctx) end, ctx.link_id},
              {own, nil},
              {fn -> left!(ctx) end, nil},
              {fn -> link_again!(ctx) end, :another},
              {fn -> joins!(ctx) end, nil}
            ] do
          move.()
          Oban.drain_queue(queue: :overlay, with_recursion: true, with_safety: false)

          place = grant(ctx.phone, ctx.acme)

          if link_id == :another,
            do: assert(place.link_id),
            else: assert(place.link_id == link_id)

          assert Renders.stale_node_ids(slack_seconds: 0) == []
          everyone = Repo.all(from(g in NodeGrant, distinct: true, select: g.node_id))
          had = documents(everyone)
          for node <- everyone, do: render(node)
          assert documents(everyone) == had

          for node <- [ctx.phone, ctx.ada_laptop, Grants.gateway_service(ctx.acme).node_id],
              do: assert({%{}, %{}} = had[node])
        end
      end
    end

    defp revoke_link(ctx),
      do: call!(ctx.cred, :delete, "/networks/#{ctx.partner}/links/#{ctx.link_id}", 200)

    defp link_again!(ctx) do
      %{"token" => token} =
        call!(ctx.cred, :post, "/networks/#{ctx.partner}/links", 201, %{
          consumer_slug: ctx.acme_org.slug
        })

      call!(ctx.cred, :post, "/networks/#{ctx.acme}/links/accept", 200, %{token: token})
    end

    # The newest World and config of each node. A render that would change
    # neither writes neither.
    defp documents(nodes) do
      Map.new(nodes, fn node ->
        {node, {document(Store.latest_world(node)), document(Store.latest_config(node))}}
      end)
    end

    defp document(nil), do: nil
    defp document(revision), do: Map.take(revision, [:id, :rendered])
  end

  describe "the sweep repairs what a reconcile missed" do
    test "a link's place of a member's device: it queues the owner's reconcile, once", ctx do
      joined!(ctx)
      Repo.delete_all(Oban.Job)

      for _ <- 1..2, do: assert(%{made: 0, ended: 0, refused: 0} = sweep())
      assert [_one] = all_enqueued(worker: UserGrantWorker)
      assert story(ctx) == [{"granted", :link}]

      reconciled!(ctx)
      own!(ctx)

      Repo.delete_all(Oban.Job)
      sweep()
      assert all_enqueued(worker: UserGrantWorker) == []
    end

    test "and one whose link has gone", ctx do
      revoke_link!(ctx)
      joined!(ctx)
      Repo.delete_all(Oban.Job)

      sweep()
      assert_enqueued(worker: UserGrantWorker, args: %{user_id: ctx.ops})
      reconciled!(ctx)
      own!(ctx)
    end

    test "nobody is queued for a closed network, whatever membership it still has", ctx do
      joined!(ctx)
      Repo.delete_all(Oban.Job)
      network = from(n in Network, where: n.id == ^ctx.acme)
      Repo.update_all(network, set: [closed_at: DateTime.utc_now()])

      sweep()
      assert all_enqueued(worker: UserGrantWorker) == []

      Repo.update_all(network, set: [closed_at: nil])
      sweep()
      assert [_one] = all_enqueued(worker: UserGrantWorker)
    end

    test "a member's device that is exported and has no place there is asked for no guest", ctx do
      joined!(ctx)
      tablet = node!(ctx.partner, %{user_id: ctx.ops})
      tag!(ctx, tablet)

      assert grant(tablet, ctx.acme) == nil
      assert %{made: 0, refused: 0} = sweep()
      assert grant(tablet, ctx.acme) == nil

      # Nor by a caller that read them as no member before they were one.
      actor = Actor.system(:test)

      assert {:ok, :already_member} =
               Grants.ensure_link_guest(
                 actor,
                 tablet,
                 consumer(ctx),
                 ctx.link_id,
                 {"tablet", "partner"}
               )
    end

    test "a closed consumer's is left until it reopens", ctx do
      joined!(ctx)
      call!(ctx.cred, :put, "/networks/#{ctx.acme}/closure", 200)
      Repo.delete_all(Oban.Job)

      sweep()
      reconciled!(ctx)
      assert story(ctx) == [{"granted", :link}]

      # A reopen restores the membership, and reconciles as it does.
      call!(ctx.cred, :delete, "/networks/#{ctx.acme}/closure", 200)
      own!(ctx)
    end
  end

  describe "tags" do
    @readers [:node, :nodes, :check, :rule]

    test "are the owner's: while the place is the link's no reader sees them, and they return",
         ctx do
      joins!(ctx)
      set_tags!(ctx, ["tag:theirs"])
      rule_for_the_tag!(ctx)
      assert tags_seen(ctx) == Map.new(@readers, &{&1, true})

      left!(ctx)
      settle()
      assert grant(ctx.phone, ctx.acme).tags == ["tag:theirs"]
      assert tags_seen(ctx) == Map.new(@readers, &{&1, false})

      # Nor may any be set there meanwhile.
      path = "/networks/#{ctx.acme}/nodes/#{ctx.phone}/tags"
      call!(ctx.cred, :put, path, 404, %{tags: []}, acting(ctx.ada_id))

      joins!(ctx)
      settle()
      assert tags_seen(ctx) == Map.new(@readers, &{&1, true})
      refute Enum.any?(story(ctx), &match?({:tags, []}, &1))
    end

    test "set under an earlier claim do not return with it", ctx do
      joins!(ctx)
      set_tags!(ctx, ["tag:theirs"])
      left!(ctx)

      # The device is claimed again while the place is the link's.
      later = DateTime.add(DateTime.utc_now(), 3600)
      claims = from(c in NodeClaim, where: c.node_id == ^ctx.phone and is_nil(c.ended_at))
      assert {1, _} = Repo.update_all(claims, set: [claimed_at: later])

      # No reader and no report has them as the device's now.
      refute Enum.any?(Grants.tagged_under_an_earlier_claim(), &(&1.network.id == ctx.acme))

      joins!(ctx)
      assert %NodeGrant{link_id: nil, tags: []} = grant(ctx.phone, ctx.acme)
      assert Enum.take(story(ctx), -2) == [{:tags, []}, {"reactivated", :own}]
    end

    defp set_tags!(ctx, tags) do
      path = "/networks/#{ctx.acme}/nodes/#{ctx.phone}/tags"
      call!(ctx.cred, :put, path, 200, %{tags: tags}, acting(ctx.ada_id))
    end

    # The consumer lets ada reach the tag on 6000, beside the link's rule.
    defp rule_for_the_tag!(ctx) do
      call!(ctx.cred, :put, "/networks/#{ctx.acme}/policy", 200, %{
        policy: """
        {
          "tagOwners": { "tag:theirs": ["*"] },
          "grants": [
            { "src": ["ada@acme.test"], "dst": ["link:#{ctx.partner_org.slug}/*"], "ip": ["tcp:5432"] },
            { "src": ["ada@acme.test"], "dst": ["tag:theirs"], "ip": ["tcp:6000"] }
          ]
        }
        """
      })

      settle()
    end

    # Whether each reader of a place's tags has the tag: the two reads of a
    # node, the policy's tester behind `check`, and the compiled filters.
    defp tags_seen(ctx) do
      %{"nodes" => nodes} = call!(ctx.cred, :get, "/networks/#{ctx.acme}/nodes", 200)
      listed = Enum.find(nodes, &(&1["node_id"] == ctx.phone))
      place = guest!(ctx.phone, ctx.acme)

      ports =
        for filter <- ctx.phone |> admits(guest_address(place)) |> from_the_laptop(ctx),
            [port, _last] <- filter["port_ranges"] || [],
            do: port

      %{
        node: entry(ctx)["tags"] == ["tag:theirs"],
        nodes: listed["tags"] == ["tag:theirs"],
        check: check(ctx, ctx.phone, 6000)["allowed"],
        rule: 6000 in ports
      }
    end
  end

  describe "a machine's device" do
    test "stays where the link put it, whoever joins", ctx do
      joins!(ctx)
      assert %{made: 0, ended: 0} = sweep()
      assert story(ctx, ctx.server) == [{"granted", :link}]
      settle()
      assert %{"allowed" => true} = check(ctx, ctx.server)
    end

    test "with a place of its own there that has ended is given none by a link", ctx do
      Repo.update_all(from(g in NodeGrant, where: g.id == ^grant(ctx.server, ctx.acme).id),
        set: [link_id: nil, status: :inactive]
      )

      actor = Actor.system(:test)
      assert %{made: 0} = sweep()

      assert {:ok, :already_member} =
               Grants.ensure_link_guest(
                 actor,
                 ctx.server,
                 consumer(ctx),
                 ctx.link_id,
                 {"server", "partner"}
               )
    end

    # No door makes a second place for a device that is in the organisation by
    # a link: there is one row for the two.
    test "is given no place of its own beside the link's", ctx do
      actor = Actor.new(:user, id: ctx.ada_id, network_id: ctx.acme, role: :manage)

      for node <- [ctx.server, ctx.phone] do
        assert {:error, %Ecto.Changeset{}} =
                 Overlay.grant_address(actor, Repo.get!(Node, node), consumer(ctx))
      end
    end
  end

  describe "the report of what changes hands" do
    defp report, do: capture_io(fn -> Release.link_place_report() end)

    test "is one line where nothing does, and lists a device nowhere it stays", ctx do
      assert report() == "nothing changes hands\n"

      joins!(ctx)
      assert report() == "nothing changes hands\n"
      left!(ctx)
      assert report() == "nothing changes hands\n"
    end

    test "names each place, and the paths of a `link:` rule that stop, and writes nothing", ctx do
      joined!(ctx)
      settle()
      Repo.delete_all(Oban.Job)
      %NodeGrant{} = place = guest!(ctx.phone, ctx.acme)
      from = guest_address(guest!(ctx.ada_laptop, ctx.acme))
      events = grant_events()

      assert report() == """
             Places by a link that become the device's own, as its owner is a member:
             network #{ctx.acme} (#{ctx.acme_org.slug}), tenant #{ctx.acme_org.tenant_id}
               #{ctx.link_name} (node #{ctx.phone}), by a link from #{ctx.partner_org.slug}: 1 path by `link:` rules stops
                 #{from}/128 -> #{guest_address(place)}/128 tcp 5432
             1 places change hands, in 1 networks
             """

      assert grant_events() == events
      assert Repo.aggregate(Oban.Job, :count) == 0
    end

    # The path is not there while the claim is lapsed, and does not come back
    # at the renewal: the place is the device's own by then.
    test "names the paths that stop where a claim on either device has lapsed", ctx do
      joined!(ctx)
      settle()
      said = report()
      assert said =~ "1 path by `link:` rules stops"

      expire = fn node, body ->
        call!(ctx.cred, :put, "/nodes/#{node}/claim-expiry", 200, body)["claim_lapsed"]
      end

      for node <- [ctx.phone, ctx.ada_laptop] do
        assert expire.(node, %{expires_at: "2020-01-01T00:00:00Z", shorten: true})
        assert %{"allowed" => false} = check(ctx)
        assert {node, report()} == {node, said}
        refute expire.(node, %{expires_at: nil})
      end

      assert %{"allowed" => true} = check(ctx)
    end

    test "names one that has ended and comes back, and one that becomes a link's", ctx do
      revoke_link!(ctx)
      joined!(ctx)

      assert report() == """
             Places by a link that have ended and come back as the device's own, as its owner is a member:
             network #{ctx.acme} (#{ctx.acme_org.slug}), tenant #{ctx.acme_org.tenant_id}
               #{ctx.link_name} (node #{ctx.phone})
             1 places change hands, in 1 networks
             """
    end

    test "names one that becomes a link's, which the sweep then does", ctx do
      joins!(ctx)
      path = "/networks/#{ctx.partner}/nodes/#{ctx.phone}/tags"
      call!(ctx.cred, :put, path, 200, %{tags: []}, acting(ctx.ops))
      left!(ctx)

      # The export names it again, and nothing has synced that.
      Repo.update_all(from(g in NodeGrant, where: g.id == ^grant(ctx.phone, ctx.partner).id),
        set: [tags: ["tag:shared-db"]]
      )

      assert report() == """
             Places of a device's own that have ended and become a link's, as its owner is no member:
             network #{ctx.acme} (#{ctx.acme_org.slug}), tenant #{ctx.acme_org.tenant_id}
               #{ctx.own_name} (node #{ctx.phone}), by a link from #{ctx.partner_org.slug}
             1 places change hands, in 1 networks
             """

      sweep()
      assert report() == "nothing changes hands\n"
    end

    test "says which link or policy could not be read", ctx do
      joined!(ctx)

      for {network, broken} <- [
            {ctx.partner, %{"exports" => [%{"to" => ctx.acme_org.slug}]}},
            {ctx.acme, %{"grants" => [%{"src" => 1}]}}
          ] do
        policies = from(p in NetworkPolicy, where: p.organization_id == ^network)
        assert {1, _} = Repo.update_all(policies, set: [parsed_policy: broken])
      end

      said = report()
      assert said =~ "UNREAD: link #{ctx.link_id}: "
      assert said =~ "#{ctx.link_name} (node #{ctx.phone}), by a link from "
      assert said =~ "UNREAD: the network's policy could not be read"
    end
  end

  # What selects a relay, shows it, admits through it or starts a case with it
  # asks whether the relay's node, or the case's, is there by a link, and holds
  # no lock while it does. Those nodes are machines' and cases'.
  test "a refused connection to it can be allowed while it is there in its own right", ctx do
    id = refused!(ctx, ctx.ada_laptop, ctx.phone, 8080)
    path = "/networks/#{ctx.acme}/refusals/#{id}/allow"
    allow = %{reach: "this_machine", kind: "api", expires_at: in_an_hour()}

    assert %{"can_allow" => false} = refusal(ctx, id)

    assert %{"error" => "not_allowable"} =
             call!(ctx.cred, :post, path, 409, allow, acting(ctx.ops))

    joins!(ctx)
    assert %{"can_allow" => true} = refusal(ctx, id)
    call!(ctx.cred, :post, path, 200, allow, acting(ctx.ops))
    assert {1, paths} = opened(ctx)
    assert {:explicit, false, :api} in paths

    # What the Allow opened goes with the place.
    left!(ctx)
    the_links!(ctx)
    assert opened(ctx) == {0, []}

    id = refused!(ctx, ctx.ada_laptop, ctx.phone, 9090)
    assert %{"can_allow" => false} = refusal(ctx, id)
  end

  test "a person's device serves no relay, so no relay's place changes hands" do
    refute :egress in Services.user_kinds()
  end

  test "a path is refused at an end that is a link's, whichever writer asks", ctx do
    service = Grants.gateway_service(ctx.acme)
    actor = Actor.system(:test, network_id: ctx.acme)

    assert {:error, :node_not_active} = ReachGrants.grant_default(actor, ctx.phone, service)

    attrs = %{
      grantee_node_id: ctx.phone,
      service_id: service.id,
      basis: :explicit,
      expires_at: DateTime.add(DateTime.utc_now(), 3600)
    }

    assert {:error, :node_not_active} = ReachGrants.grant(actor, attrs)
  end
end
