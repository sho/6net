defmodule SixnetWeb.Api.DeviceApprovalTest do
  @moduledoc """
  `PUT` and `DELETE /networks/:network_id/device-approval`, and `GET
  /networks/:network_id/waiting`: a network in which a person's device has a
  place of its own only once somebody has decided so. And `GET
  /networks/:network_id/removed`, the devices a network has taken out.
  """

  use SixnetWeb.ConnCase, async: true
  use Oban.Testing, repo: Sixnet.Repo

  import Ecto.Query
  import Sixnet.OrgLinkFixtures
  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.Overlay.ClaimExpirySweeper
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.GrantWorker
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaim
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeGrantEvent
  alias Sixnet.Overlay.Nodes
  alias Sixnet.Overlay.OrgLinks
  alias Sixnet.Overlay.PlaceStanding
  alias Sixnet.Overlay.Render.Store
  alias Sixnet.Overlay.UserGrants
  alias Sixnet.Overlay.UserGrantWorker
  alias Sixnet.Repo

  # A World rendered with no login origin says so.
  @moduletag :capture_log

  defp asks!(cred, network), do: approval!(cred, :put, network)
  defp stops!(cred, network), do: approval!(cred, :delete, network)

  defp approval!(cred, verb, network),
    do: call!(cred, verb, "/networks/#{network}/device-approval", 200)

  defp waiting(cred, network) do
    %{"waiting" => devices} = call!(cred, :get, "/networks/#{network}/waiting", 200)
    devices
  end

  defp waiting_ids(cred, network),
    do: for(device <- waiting(cred, network), do: device["node_id"])

  defp removed(cred, network) do
    %{"removed" => devices} = call!(cred, :get, "/networks/#{network}/removed", 200)
    devices
  end

  defp removed_ids(cred, network),
    do: for(device <- removed(cred, network), do: device["node_id"])

  defp place(cred, verb, network, node, enrollment, status, person) do
    body = %{enrollment_id: enrollment}
    call!(cred, verb, "/networks/#{network}/nodes/#{node}/place", status, body, acting(person))
  end

  defp member(cred, verb, network, person),
    do: call!(cred, verb, "/networks/#{network}/members/#{person}", 200)

  defp join!(cred, network, person) do
    path = "/networks/#{network}/members/#{person}/enrollments"
    %{"enrollment" => material} = call!(cred, :post, path, 201, %{label: "laptop"})
    {register!(material).id, material["enrollment_id"]}
  end

  defp row(network, node), do: Repo.get_by(NodeGrant, node_id: node, organization_id: network)

  defp story(network, node) do
    %NodeGrant{id: id} = row(network, node)
    events = from(e in NodeGrantEvent, where: e.node_grant_id == ^id, order_by: e.seq)
    for event <- Repo.all(events), do: event.kind
  end

  # As a tenant sees it: listed there, or not there at all.
  defp in?(cred, network, node) do
    %{"nodes" => nodes} = call!(cred, :get, "/networks/#{network}/nodes", 200)
    listed = Enum.any?(nodes, &(&1["node_id"] == node))
    call!(cred, :get, "/networks/#{network}/nodes/#{node}", if(listed, do: 200, else: 404))
    listed
  end

  # Everything that gives a person's device a place, asked for at once.
  defp reconciled!(people, places \\ []) do
    for person <- people, do: assert(:ok = perform_job(UserGrantWorker, %{user_id: person}))

    for {network, node} <- places do
      args = %{node_id: node, organization_id: network, registered_event_id: UUIDv7.generate()}
      assert :ok = perform_job(GrantWorker, args)
    end

    sweep()
  end

  defp sweep, do: OrgLinks.sweep(Actor.system(:link_sweep))

  # The people whose reconcile is queued, each run as the queue would.
  defp run_queued do
    for %{args: %{"user_id" => person} = args} <- all_enqueued(worker: UserGrantWorker) do
      assert :ok = perform_job(UserGrantWorker, args)
      person
    end
  end

  describe "a laptop of a person's in a network that asks and one that does not" do
    setup do
      platform!()
      cred = credential!()
      [home, work] = [network!(cred), network!(cred)]
      for network <- [home, work], do: place_gateway!(cred, network)
      asks!(cred, work)
      person = member!(cred, home)
      member(cred, :put, work, person)
      {laptop, enrollment} = join!(cred, home, person)
      reconciled!([person], [{home, laptop}, {work, laptop}])

      %{
        cred: cred,
        home: home,
        work: work,
        person: person,
        laptop: laptop,
        enrollment: enrollment
      }
    end

    test "waits in the one and is in the other as before", ctx do
      %{cred: cred, home: home, work: work, laptop: laptop} = ctx
      assert in?(cred, home, laptop)
      refute in?(cred, work, laptop)
      assert row(work, laptop) == nil

      assert [device] = waiting(cred, work)

      assert %{"registered_at" => registered_at} =
               call!(cred, :get, "/networks/#{home}/nodes/#{laptop}", 200)

      assert device == %{
               "node_id" => laptop,
               "name" => Repo.get!(Node, laptop).name,
               "owner" => %{"kind" => "user", "id" => ctx.person, "name" => "Person"},
               "registered_at" => registered_at,
               "enrollment_id" => ctx.enrollment,
               "claim_expires_at" => nil,
               "claim_lapsed" => false
             }

      assert waiting(cred, home) == []

      # It has no place to be taken out of, and waits on.
      place(cred, :delete, work, laptop, ctx.enrollment, 404, ctx.person)
      assert waiting(cred, work) == [device]

      # Its World and its networks are those it is in, and nobody is told of it
      # where it is not.
      settle()
      %{rendered: world} = Store.latest_world(laptop)
      %Network{overlay_prefix: prefix} = Repo.get!(Network, work)
      refute Jason.encode!(world) =~ prefix |> to_string() |> String.replace("::/80", "")
      assert %{"network_ids" => [^home]} = call!(cred, :get, "/nodes/#{laptop}", 200)
      %{"machines" => machines} = call!(cred, :get, "/networks/#{work}/map", 200)
      refute Enum.any?(machines, &(&1["node_id"] == laptop))
    end

    test "is in once it is let in, by whom, and is then as any other", ctx do
      %{cred: cred, work: work, laptop: laptop, person: person} = ctx
      owner = member!(cred, work)

      for _twice <- 1..2 do
        assert %{"status" => "active"} =
                 place(cred, :put, work, laptop, ctx.enrollment, 200, owner)
      end

      assert in?(cred, work, laptop)
      assert waiting(cred, work) == []
      assert story(work, laptop) == ["granted"]

      %{"events" => events} =
        call!(cred, :get, "/networks/#{work}/timeline?node_id=#{laptop}", 200)

      assert %{"actor" => actor} = Enum.find(events, &(&1["ledger"] == "node_grant_events"))
      assert owner in Map.values(actor)

      # A run of anything else leaves it in, and its person's leaving ends it.
      reconciled!([person], [{work, laptop}])
      assert in?(cred, work, laptop)
      member(cred, :delete, work, person)
      refute in?(cred, work, laptop)
      assert waiting(cred, work) == []

      # On their return it waits again, and is given back what it had.
      address = fn -> row(work, laptop).host_index end
      had = address.()
      member(cred, :put, work, person)
      reconciled!([person], [{work, laptop}])
      refute in?(cred, work, laptop)
      assert waiting_ids(cred, work) == [laptop]
      place(cred, :put, work, laptop, ctx.enrollment, 200, owner)
      assert in?(cred, work, laptop)
      assert address.() == had
    end

    test "is refused where the claim is another, and waits again under a new one", ctx do
      %{cred: cred, work: work, laptop: laptop, person: person} = ctx

      assert %{"error" => "claim_changed"} =
               place(cred, :put, work, laptop, UUIDv7.generate(), 409, person)

      place(cred, :put, work, laptop, ctx.enrollment, 200, person)

      # Another tenant has it too, so it is live when this one lets it go.
      other = credential!()
      theirs = network!(other)
      claimed!(laptop, theirs, member!(other, theirs))
      call!(cred, :delete, "/nodes/#{laptop}", 200)
      assert waiting(cred, work) == []

      claimed!(laptop, work, person)
      reconciled!([person], [{work, laptop}])
      refute in?(cred, work, laptop)
      assert [%{"node_id" => ^laptop, "enrollment_id" => nil}] = waiting(cred, work)
      assert waiting(other, theirs) == []

      assert %{"error" => "claim_changed"} =
               place(cred, :put, work, laptop, ctx.enrollment, 409, person)

      assert %{"status" => "active"} = place(cred, :put, work, laptop, nil, 200, person)
    end

    test "does not wait once it is taken out, and stays out when nothing asks any more", ctx do
      %{cred: cred, work: work, laptop: laptop, person: person} = ctx
      place(cred, :put, work, laptop, ctx.enrollment, 200, person)
      place(cred, :delete, work, laptop, ctx.enrollment, 200, person)
      assert waiting(cred, work) == []
      assert removed_ids(cred, work) == [laptop]

      stops!(cred, work)
      reconciled!([person], [{work, laptop}])
      refute in?(cred, work, laptop)
      assert waiting(cred, work) == []
      assert removed_ids(cred, work) == [laptop]
    end

    test "is listed where it was taken out, as it was where it waited", ctx do
      %{cred: cred, home: home, work: work, laptop: laptop, person: person} = ctx
      assert [device] = waiting(cred, work)
      assert removed(cred, work) == []

      # From a network that asks for no approval as from one that does.
      place(cred, :put, work, laptop, ctx.enrollment, 200, person)

      for network <- [home, work] do
        place(cred, :delete, network, laptop, ctx.enrollment, 200, person)
        assert removed(cred, network) == [device]
        assert waiting(cred, network) == []
      end

      # Its claim says there what it says on the other list.
      at = DateTime.utc_now() |> DateTime.add(-60) |> DateTime.to_iso8601()
      body = %{expires_at: at, shorten: true}
      call!(cred, :put, "/nodes/#{laptop}/claim-expiry", 200, body)
      assert [%{"claim_lapsed" => true}] = removed(cred, home)
      call!(cred, :put, "/nodes/#{laptop}/claim-expiry", 200, %{expires_at: nil})

      # One network lets it in, and the other has not.
      place(cred, :put, home, laptop, ctx.enrollment, 200, person)
      assert removed(cred, home) == []
      assert removed(cred, work) == [device]
    end

    test "is on the list of those taken out for as long as its person is a member", ctx do
      %{cred: cred, work: work, laptop: laptop, person: person} = ctx
      place(cred, :put, work, laptop, ctx.enrollment, 200, person)
      place(cred, :delete, work, laptop, ctx.enrollment, 200, person)

      member(cred, :delete, work, person)
      assert removed(cred, work) == []
      member(cred, :put, work, person)
      assert removed_ids(cred, work) == [laptop]
      assert waiting(cred, work) == []

      # Nobody is a member of a network that is closed.
      call!(cred, :put, "/networks/#{work}/closure", 200)
      assert removed(cred, work) == []
      call!(cred, :delete, "/networks/#{work}/closure", 200)
      assert removed_ids(cred, work) == [laptop]

      # Let go and claimed again, it is as one that was never there.
      call!(cred, :delete, "/nodes/#{laptop}", 200)
      assert removed(cred, work) == []
      {phone, _enrollment} = join!(cred, work, person)
      assert removed(cred, work) == []
      assert waiting_ids(cred, work) == [phone]
    end

    test "is behind one the tenant has had longer among those taken out", ctx do
      %{cred: cred, home: home, person: person} = ctx
      {phone, enrollment} = join!(cred, home, person)
      reconciled!([person], [{home, phone}])
      place(cred, :delete, home, phone, enrollment, 200, person)
      place(cred, :delete, home, ctx.laptop, ctx.enrollment, 200, person)
      assert removed_ids(cred, home) == [ctx.laptop, phone]
    end

    test "is on neither list where its person took it out and nothing else is kept", ctx do
      %{cred: cred, work: work, laptop: laptop, person: person} = ctx
      place(cred, :put, work, laptop, ctx.enrollment, 200, person)
      absence = "/networks/#{work}/nodes/#{laptop}/absence"
      body = %{enrollment_id: ctx.enrollment}
      call!(cred, :put, absence, 200, body, acting(person))

      # An instance that knows of no standings ends the place and writes none.
      assert {1, _} = Repo.delete_all(from(s in PlaceStanding, where: s.organization_id == ^work))
      assert {waiting(cred, work), removed(cred, work)} == {[], []}
      stops!(cred, work)
      assert removed(cred, work) == []
    end

    test "that was taken out is on neither list once the tenant lets it go, and waits anew",
         ctx do
      %{cred: cred, work: work, laptop: laptop, person: person} = ctx
      place(cred, :put, work, laptop, ctx.enrollment, 200, person)
      place(cred, :delete, work, laptop, ctx.enrollment, 200, person)

      # Another tenant has it too, so it is live when this one lets it go.
      other = credential!()
      theirs = network!(other)
      claimed!(laptop, theirs, member!(other, theirs))
      assert removed(other, theirs) == []
      call!(cred, :delete, "/nodes/#{laptop}", 200)
      assert {waiting(cred, work), removed(cred, work)} == {[], []}

      claimed!(laptop, work, person)
      assert {waiting_ids(cred, work), removed(cred, work)} == {[laptop], []}
    end

    test "is behind one the tenant has had longer, on either list", ctx do
      %{cred: cred, work: work, laptop: laptop, person: person} = ctx
      {tablet, enrollment} = join!(cred, ctx.home, person)
      earlier = DateTime.add(DateTime.utc_now(), -3600)
      claims = from(c in NodeClaim, where: c.node_id == ^tablet)
      assert {1, _} = Repo.update_all(claims, set: [claimed_at: earlier])
      assert waiting_ids(cred, work) == [tablet, laptop]

      for {node, id} <- [{laptop, ctx.enrollment}, {tablet, enrollment}],
          verb <- [:put, :delete],
          do: place(cred, verb, work, node, id, 200, person)

      assert removed_ids(cred, work) == [tablet, laptop]
    end

    test "is let in when the network stops asking, by what that call queued", ctx do
      %{cred: cred, work: work, laptop: laptop, person: person} = ctx
      emptied_queue()
      stops!(cred, work)
      assert waiting(cred, work) == []
      assert run_queued() == [person]
      assert in?(cred, work, laptop)

      # Asked for again when nothing asks, it queues nothing.
      emptied_queue()
      stops!(cred, work)
      assert run_queued() == []
    end

    test "with another device in already: that one stays in when the network asks", ctx do
      %{cred: cred, home: home, person: person} = ctx
      {phone, _enrollment} = join!(cred, home, person)
      reconciled!([person], [{home, phone}])
      assert Enum.all?([ctx.laptop, phone], &in?(cred, home, &1))
      events = fn -> Enum.map([ctx.laptop, phone], &story(home, &1)) end
      before = events.()
      emptied_queue()

      for _twice <- 1..2, do: assert(%{"device_approval" => true} = asks!(cred, home))
      assert run_queued() == []
      reconciled!([person], [{home, phone}])

      assert Enum.all?([ctx.laptop, phone], &in?(cred, home, &1))
      assert events.() == before
      assert waiting(cred, home) == []

      {tablet, _enrollment} = join!(cred, home, person)
      reconciled!([person], [{home, tablet}])
      refute in?(cred, home, tablet)
      assert waiting_ids(cred, home) == [tablet]
    end

    test "is behind one the tenant has had longer, and both are let in when nothing asks", ctx do
      %{cred: cred, work: work, person: person, laptop: laptop} = ctx

      # Another tenant had this one first, and has another name for it.
      other = credential!()
      theirs = network!(other)
      tablet = node!(theirs, %{user_id: member!(other, theirs)})
      colleague = member!(cred, work)
      claimed!(tablet, work, colleague)
      expires_at = "2999-01-01T00:00:00.000000Z"

      call!(cred, :put, "/nodes/#{tablet}/claim-expiry", 200, %{
        expires_at: expires_at,
        shorten: true
      })

      assert [%{"node_id" => ^laptop, "claim_expires_at" => nil}, second] = waiting(cred, work)
      assert %{"node_id" => ^tablet, "name" => "work laptop"} = second
      assert %{"claim_expires_at" => ^expires_at, "claim_lapsed" => false} = second
      refute Repo.get!(Node, tablet).name == "work laptop"

      emptied_queue()
      stops!(cred, work)
      assert Enum.sort(run_queued()) == Enum.sort([person, colleague])
      assert Enum.all?([laptop, tablet], &in?(cred, work, &1))
    end

    test "waits on when its claim lapses and when the claim is renewed", ctx do
      %{cred: cred, work: work, person: person, laptop: laptop} = ctx
      expiry = "/nodes/#{laptop}/claim-expiry"
      at = DateTime.utc_now() |> DateTime.add(-60) |> DateTime.to_iso8601()
      call!(cred, :put, expiry, 200, %{expires_at: at, shorten: true})
      {:ok, _swept} = ClaimExpirySweeper.sweep()
      reconciled!([person], [{work, laptop}])
      refute in?(cred, work, laptop)
      assert [%{"claim_lapsed" => true}] = waiting(cred, work)

      call!(cred, :put, expiry, 200, %{expires_at: nil})
      reconciled!([person], [{work, laptop}])
      refute in?(cred, work, laptop)
      assert [%{"claim_lapsed" => false}] = waiting(cred, work)
    end

    test "in no network at all has no World, and one once it is let in", ctx do
      %{cred: cred, work: work, person: person} = ctx
      member(cred, :delete, ctx.home, person)
      member(cred, :put, work, person)
      {tablet, enrollment} = join!(cred, work, person)
      reconciled!([person], [{work, tablet}])
      settle()
      assert Store.latest_world(tablet) == nil

      assert %{"status" => "active", "network_ids" => [], "control_closed" => false} =
               call!(cred, :get, "/nodes/#{tablet}", 200)

      place(cred, :put, work, tablet, enrollment, 200, person)
      settle()
      assert %{rendered: %{}} = Store.latest_world(tablet)
    end

    test "waits in none that is closed, and again when it reopens", ctx do
      %{cred: cred, work: work, laptop: laptop, person: person} = ctx
      call!(cred, :put, "/networks/#{work}/closure", 200)
      assert waiting(cred, work) == []

      assert %{"error" => "network_closed"} =
               place(cred, :put, work, laptop, ctx.enrollment, 409, person)

      # The setting is the network's, closed or not.
      assert %{"device_approval" => false} = stops!(cred, work)
      assert %{"device_approval" => true, "closed_at" => at} = asks!(cred, work)
      assert is_binary(at)

      assert %{"device_approval" => true} = call!(cred, :delete, "/networks/#{work}/closure", 200)
      reconciled!([person], [{work, laptop}])
      refute in?(cred, work, laptop)
      assert waiting_ids(cred, work) == [laptop]
    end

    test "is not let in where there is no gateway, and holds up none of its networks", ctx do
      %{cred: cred, laptop: laptop, person: person} = ctx
      bare = network!(cred)
      asks!(cred, bare)
      member(cred, :put, bare, person)
      assert waiting_ids(cred, bare) == [laptop]

      assert %{"error" => "no_gateway"} =
               place(cred, :put, bare, laptop, ctx.enrollment, 409, person)

      settle()
      assert %{rendered: %{}} = Store.latest_world(laptop)
    end

    test "is one tenant's to ask about", ctx do
      stranger = credential!()
      base = "/networks/#{ctx.work}"

      for {verb, path} <- [
            put: "/device-approval",
            delete: "/device-approval",
            get: "/waiting",
            get: "/removed"
          ] do
        assert %{"error" => "not_found"} = call!(stranger, verb, base <> path, 404)
      end

      assert %{"device_approval" => true} = call!(ctx.cred, :get, base, 200)
    end
  end

  describe "the network" do
    test "says whether it asks, wherever it is answered, and is otherwise as it was" do
      cred = credential!()
      network = network!(cred)
      base = "/networks/#{network}"
      plain = call!(cred, :get, base, 200)

      assert Map.keys(plain) ==
               ~w(closed_at device_approval gateway id name prefix slug)

      assert plain["device_approval"] == false
      assert asks!(cred, network) == %{plain | "device_approval" => true}
      assert call!(cred, :get, base, 200)["device_approval"]
      renamed = call!(cred, :put, base, 200, %{name: "Renamed"})
      assert renamed == %{plain | "device_approval" => true, "name" => "Renamed"}
      assert stops!(cred, network) == %{plain | "name" => "Renamed"}
    end
  end

  # What a call that gives no decision is answered for a device, and what the
  # list says of it, are one rule. Every way of having a place or none, at once.
  test "a device is on a list exactly where nothing but a decision gives it a place" do
    platform!()
    cred = credential!()
    network = network!(cred)
    place_gateway!(cred, network)

    person = fn -> member!(cred, network) end
    device = &node!(network, %{user_id: &1})
    actor = Actor.system(:test, network_id: network)
    ends = &(Grants.deactivate(actor, row(network, &1), &2) |> elem(0))

    [ada, bob, cat, dan, eve, fay] = for _ <- 1..6, do: person.()
    is_in = device.(ada)
    taken_out = device.(bob)
    place(cred, :delete, network, taken_out, nil, 200, bob)
    was_out = device.(cat)
    :ok = ends.(was_out, "membership ended")
    lapsed = device.(dan)
    :ok = ends.(lapsed, "membership ended")
    at = DateTime.utc_now() |> DateTime.add(-60) |> DateTime.to_iso8601()
    body = %{expires_at: at, shorten: true}
    call!(cred, :put, "/nodes/#{lapsed}/claim-expiry", 200, body)
    let_go = device.(eve)
    call!(cred, :delete, "/nodes/#{let_go}", 200)
    left = device.(fay)
    member(cred, :delete, network, fay)
    server = machine_node!(cred, network)
    old_server = machine_node!(cred, network)
    :ok = ends.(old_server, "an administrator's decision")
    asks!(cred, network)

    listed = waiting_ids(cred, network)
    assert Enum.sort(listed) == Enum.sort([was_out, lapsed])
    assert removed_ids(cred, network) == [taken_out]

    assert %{"claim_lapsed" => true} =
             Enum.find(waiting(cred, network), &(&1["node_id"] == lapsed))

    organization = Repo.get!(Network, network)

    for node <- [is_in, taken_out, was_out, lapsed, let_go, server, old_server] do
      asked = Grants.ensure(actor, Repo.get!(Node, node), organization)

      if node in listed or node in [taken_out, let_go],
        do: assert(asked == {:error, :obsolete}),
        else: assert({:ok, %NodeGrant{status: :active}} = asked)
    end

    assert waiting_ids(cred, network) == listed
    assert removed_ids(cred, network) == [taken_out]
    refute left in listed

    # And each is one a decision lets in.
    for {node, owner} <- [{taken_out, bob}, {was_out, cat}, {lapsed, dan}] do
      assert %{"status" => "active"} = place(cred, :put, network, node, nil, 200, owner)
    end

    assert waiting(cred, network) == []
    assert removed_ids(cred, network) == []
  end

  # An end need not name the claim it was decided under, nor need there be a
  # record of one. The list and `UserGrants.taken_out?/3` read each alike.
  test "a device whose place has ended is listed by what its end says" do
    platform!()
    cred = credential!()
    network = network!(cred)
    place_gateway!(cred, network)
    actor = Actor.system(:test, network_id: network)

    ended = fn reason ->
      node = node!(network, %{user_id: member!(cred, network)})
      :ok = Grants.deactivate(actor, row(network, node), reason) |> elem(0)
      node
    end

    claimed_since = fn node ->
      later = DateTime.add(DateTime.utc_now(), 3600)
      claims = from(c in NodeClaim, where: c.node_id == ^node)
      assert {1, _} = Repo.update_all(claims, set: [claimed_at: later])
      node
    end

    unrecorded = node!(network, %{user_id: member!(cred, network)})
    places = from(g in NodeGrant, where: g.node_id == ^unrecorded)
    assert {1, _} = Repo.update_all(places, set: [status: :inactive])

    decided = ended.("an administrator's decision")
    undone = ended.("an administrator's decision") |> claimed_since.()
    left = ended.("membership ended")

    for node <- [unrecorded, decided, undone, left] do
      taken_out? = UserGrants.taken_out?(node, network, row(network, node))
      assert taken_out? == node in [unrecorded, decided]
      assert taken_out? == node in removed_ids(cred, network)
    end

    asks!(cred, network)
    assert Enum.sort(waiting_ids(cred, network)) == Enum.sort([undone, left])
  end

  test "a machine's device has its place with nobody asked, and so has the gateway" do
    platform!()
    cred = credential!()
    network = network!(cred)
    asks!(cred, network)
    machine = machine!(cred, network)
    path = "/networks/#{network}/subjects/#{machine}/enrollments"
    %{"enrollment" => material} = call!(cred, :post, path, 201)
    %{id: server} = register!(material)
    reconciled!([], [{network, server}])

    assert in?(cred, network, server)

    assert %{"gateway" => %{"address" => _address}} =
             call!(cred, :get, "/networks/#{network}", 200)

    assert waiting(cred, network) == []
  end

  # The phone is a member's of the provider, exported to the consumer.
  describe "a device that is there by a link" do
    setup do
      ctx = linked!()
      phone = node!(ctx.partner, %{user_id: ctx.ops_id})
      tag!(ctx, phone)
      assert %NodeGrant{status: :active, link_id: link} = row(ctx.acme, phone)
      assert link == ctx.link_id
      asks!(ctx.cred, ctx.acme)
      Map.put(ctx, :phone, phone)
    end

    test "is no member's, and a link brings in another with nobody asked", ctx do
      assert waiting(ctx.cred, ctx.acme) == []
      other = node!(ctx.partner, %{user_id: ctx.ops_id})
      tag!(ctx, other)
      assert %NodeGrant{status: :active, link_id: link} = row(ctx.acme, other)
      assert link == ctx.link_id
    end

    test "keeps the link's place while it waits, and the sweep asks for no other", ctx do
      %{cred: cred, acme: acme, phone: phone, ops_id: ops} = ctx
      before = row(acme, phone)
      member(cred, :put, acme, ops)
      reconciled!([ops], [{acme, phone}])
      assert row(acme, phone) == before
      assert waiting_ids(cred, acme) == [phone]

      assert OrgLinks.link_places_of_members() == []
      emptied_queue()
      sweep()
      assert run_queued() == []

      # Let in, it is the device's own, and the link has none there.
      place(cred, :put, acme, phone, nil, 200, ops)
      assert %NodeGrant{status: :active, link_id: nil, host_index: index} = row(acme, phone)
      assert index == before.host_index
      assert waiting(cred, acme) == []
    end

    test "is out when the link ends, and waits on", ctx do
      %{cred: cred, acme: acme, phone: phone, ops_id: ops} = ctx
      member(cred, :put, acme, ops)
      call!(cred, :delete, "/networks/#{ctx.partner}/links/#{ctx.link_id}", 200)
      reconciled!([ops], [{acme, phone}])
      assert %NodeGrant{status: :inactive} = row(acme, phone)
      assert waiting_ids(cred, acme) == [phone]
    end

    test "is its person's from the sweep on once the network stops asking", ctx do
      %{cred: cred, acme: acme, phone: phone, ops_id: ops} = ctx
      member(cred, :put, acme, ops)
      reconciled!([ops])

      # It waits in another network too, which is nothing to this one.
      elsewhere = network!(cred)
      asks!(cred, elsewhere)
      member(cred, :put, elsewhere, ops)
      assert waiting_ids(cred, elsewhere) == [phone]

      stops!(cred, acme)
      assert [%{node_id: ^phone, owner_id: ^ops}] = OrgLinks.link_places_of_members()
      emptied_queue()
      sweep()
      assert run_queued() == [ops]
      assert %NodeGrant{status: :active, link_id: nil} = row(acme, phone)
    end
  end

  # Claimed for the person by the network's tenant, with no enrolment.
  defp claimed!(node, network, person) do
    actor = Actor.system(:test, network_id: network)
    attrs = %{name: "work laptop", user_id: person}
    {:ok, _node} = Nodes.claim(actor, Repo.get!(Node, node), attrs)
  end
end
