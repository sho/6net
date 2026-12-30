defmodule SixnetWeb.Api.NodePlaceTest do
  @moduledoc """
  `PUT` and `DELETE /networks/:network_id/nodes/:node_id/place`: one person's
  device in one network, let in and taken out by the tenant.

  A place taken out stays out, whatever would otherwise give it back, until it
  is put back or the device is joined anew.
  """

  use SixnetWeb.ConnCase, async: true
  use Oban.Testing, repo: Sixnet.Repo

  import Ecto.Query
  import Sixnet.OrgLinkFixtures
  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.Overlay.GrantWorker
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaim
  alias Sixnet.Overlay.NodeClaims
  alias Sixnet.Overlay.NodeEvent
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeGrantEvent
  alias Sixnet.Overlay.Nodes
  alias Sixnet.Overlay.OrgLinks
  alias Sixnet.Overlay.UserGrantWorker
  alias Sixnet.Overlay.WorldRevision
  alias Sixnet.Repo

  defp place_of(network, node), do: "/networks/#{network}/nodes/#{node}/place"

  defp place(ctx, verb, network, status, body \\ nil) do
    body = body || %{enrollment_id: ctx.enrollment}
    call!(ctx.cred, verb, place_of(network, ctx.laptop), status, body, acting(ctx.person))
  end

  defp row(ctx, network),
    do: Repo.get_by(NodeGrant, node_id: ctx.laptop, organization_id: network)

  # The kinds of the events of the device's place, with the reason of each end.
  defp story(ctx, network) do
    %NodeGrant{id: id} = row(ctx, network)

    Repo.all(from(e in NodeGrantEvent, where: e.node_grant_id == ^id, order_by: e.seq))
    |> Enum.map(&{&1.kind, &1.payload["reason"]})
  end

  defp in?(ctx, network) do
    %{"nodes" => nodes} = call!(ctx.cred, :get, "/networks/#{network}/nodes", 200)
    listed = Enum.any?(nodes, &(&1["node_id"] == ctx.laptop))
    status = if listed, do: 200, else: 404
    call!(ctx.cred, :get, "/networks/#{network}/nodes/#{ctx.laptop}", status)
    %{"network_ids" => ids} = call!(ctx.cred, :get, "/nodes/#{ctx.laptop}", 200)
    assert listed == network in ids
    listed
  end

  # Everything that gives a person's device a place, asked for at once.
  defp reconciled!(ctx, networks) do
    assert :ok = perform_job(UserGrantWorker, %{user_id: ctx.person})

    for network <- networks do
      args = %{
        node_id: ctx.laptop,
        organization_id: network,
        registered_event_id: UUIDv7.generate()
      }

      assert :ok = perform_job(GrantWorker, args)
    end

    OrgLinks.sweep(Actor.system(:link_sweep))
  end

  # The World the node was last given, as it is stored.
  defp world(node) do
    Repo.one!(
      from(w in WorldRevision,
        where: w.node_id == ^node,
        order_by: [desc: w.revision],
        limit: 1,
        select: w.rendered
      )
    )
    |> Jason.encode!()
  end

  # Gives the device a place in the network each time its lock is taken while
  # `fun` runs, which is after the networks it is in were read and locked.
  defp joining(ctx, network, fun) do
    key = NodeEvent.ledger_spec().lock_key.(ctx.laptop)

    place = %NodeGrant{
      node_id: ctx.laptop,
      organization_id: network,
      host_index: 999,
      dns_label: "laptop",
      status: :active
    }

    join = fn _event, _measured, %{params: params}, test ->
      if self() == test and params == [key], do: Repo.insert!(place, on_conflict: :nothing)
    end

    :ok = :telemetry.attach(key, [:sixnet, :repo, :query], join, self())
    fun.()
    :ok = :telemetry.detach(key)
  end

  defp member(ctx, verb, network),
    do: call!(ctx.cred, verb, "/networks/#{network}/members/#{ctx.person}", 200)

  defp join!(cred, network, person) do
    path = "/networks/#{network}/members/#{person}/enrollments"
    %{"enrollment" => material} = call!(cred, :post, path, 201, %{label: "laptop"})
    %{id: node} = register!(material)
    %{laptop: node, enrollment: material["enrollment_id"]}
  end

  describe "a person's laptop in two networks" do
    setup do
      platform!()
      cred = credential!()
      [home, work] = [network!(cred), network!(cred)]
      person = member!(cred, home)
      call!(cred, :put, "/networks/#{work}/members/#{person}", 200)

      ctx =
        Map.merge(
          %{cred: cred, home: home, work: work, person: person},
          join!(cred, home, person)
        )

      assert :ok = perform_job(UserGrantWorker, %{user_id: person})
      assert in?(ctx, home) and in?(ctx, work)
      Map.put(ctx, :server, machine_node!(cred, work))
    end

    test "is taken out of the one and stays in the other", ctx do
      service = service!(ctx.cred, ctx.work, ctx.laptop, 8080)

      # So that the server lets the laptop in.
      call!(ctx.cred, :post, "/networks/#{ctx.work}/reach", 201, %{
        node_id: ctx.laptop,
        service_id: service!(ctx.cred, ctx.work, ctx.server, 9000),
        expires_at: in_an_hour()
      })

      %{"address" => home} =
        call!(ctx.cred, :get, "/networks/#{ctx.home}/nodes/#{ctx.laptop}", 200)

      address = address!(ctx.work, ctx.laptop)
      settle()
      for node <- [ctx.laptop, ctx.server], do: assert(world(node) =~ address)

      assert place(ctx, :delete, ctx.work, 200) ==
               %{"network_id" => ctx.work, "node_id" => ctx.laptop, "status" => "removed"}

      refute in?(ctx, ctx.work)
      assert in?(ctx, ctx.home)

      assert %{"address" => ^home} =
               call!(ctx.cred, :get, "/networks/#{ctx.home}/nodes/#{ctx.laptop}", 200)

      # What was open on it there is closed, and it is still the tenant's.
      assert %{"state" => "removed"} =
               call!(ctx.cred, :get, "/networks/#{ctx.work}/services/#{service}", 200)

      assert %{"status" => "active", "claim_lapsed" => false} =
               call!(ctx.cred, :get, "/nodes/#{ctx.laptop}", 200)

      # It and the network's others are told.
      settle()
      for node <- [ctx.laptop, ctx.server], do: refute(world(node) =~ address)
    end

    test "stays out, whatever would give it a place, and is answered the same again", ctx do
      place(ctx, :delete, ctx.work, 200)
      ended = story(ctx, ctx.work)
      assert List.last(ended) == {"deactivated", "removed from the network"}

      reconciled!(ctx, [ctx.home, ctx.work])
      assert %{"status" => "removed"} = place(ctx, :delete, ctx.work, 200)

      # Nor does its person's membership ending and beginning again.
      member(ctx, :delete, ctx.work)
      member(ctx, :put, ctx.work)
      reconciled!(ctx, [ctx.home, ctx.work])

      refute in?(ctx, ctx.work)
      assert story(ctx, ctx.work) == ended
    end

    test "is put back at its address, with its name and tags and what is its person's", ctx do
      %{cred: cred, work: work, laptop: laptop} = ctx
      service!(cred, work, laptop, 8080)
      call!(cred, :put, "/networks/#{work}/nodes/#{laptop}/tags", 200, %{tags: ["tag:web"]})

      # The laptop reaches the person's other device as its owner's, and the
      # server by a path somebody opened.
      other = node!(work, %{user_id: ctx.person})
      service!(cred, work, other, 22, "ssh")

      call!(cred, :post, "/networks/#{work}/reach", 201, %{
        node_id: laptop,
        service_id: service!(cred, work, ctx.server, 9000),
        expires_at: in_an_hour()
      })

      reaches = fn ->
        for {to, port} <- [{other, 22}, {ctx.server, 9000}] do
          query = URI.encode_query(from: laptop, to: to, port: port)
          call!(cred, :get, "/networks/#{work}/check?#{query}", 200)["allowed"]
        end
      end

      entry = "/networks/#{work}/nodes/#{laptop}"
      before = call!(cred, :get, entry, 200)
      assert reaches.() == [true, true]
      place(ctx, :delete, work, 200)
      assert reaches.() == [false, false]

      for _twice <- 1..2 do
        assert place(ctx, :put, work, 200) ==
                 %{"network_id" => work, "node_id" => laptop, "status" => "active"}
      end

      after_it = call!(cred, :get, entry, 200)
      assert before["tags"] == ["tag:web"]
      for key <- ~w(address dns_label tags), do: assert(after_it[key] == before[key])
      assert reaches.() == [true, false]

      assert [{"deactivated", _reason}, {"reactivated", nil}] = Enum.take(story(ctx, work), -2)

      %{"services" => services} =
        call!(cred, :get, "/networks/#{work}/services?node_id=#{laptop}", 200)

      assert Enum.reject(services, &(&1["state"] == "removed")) == []

      # From here on it is as any device's: its person's leaving ends it, and
      # their return brings it back.
      member(ctx, :delete, ctx.work)
      refute in?(ctx, ctx.work)
      member(ctx, :put, ctx.work)
      reconciled!(ctx, [])
      assert in?(ctx, ctx.work)
    end

    test "is put where it is not yet, and only where its person is a member", ctx do
      third = network!(ctx.cred)
      place_gateway!(ctx.cred, third)
      assert %{"error" => "not_a_member"} = place(ctx, :put, third, 409)
      assert %{"error" => "not_found"} = place(ctx, :delete, third, 404)
      assert row(ctx, third) == nil

      member(ctx, :put, third)
      assert %{"error" => "not_found"} = place(ctx, :delete, third, 404)
      assert %{"status" => "active"} = place(ctx, :put, third, 200)
      assert in?(ctx, third)

      # A membership's end is not a decision about the device: there is
      # nothing to take out, and nobody to let in.
      member(ctx, :delete, third)
      assert %{"error" => "not_found"} = place(ctx, :delete, third, 404)
      assert %{"error" => "not_a_member"} = place(ctx, :put, third, 409)
    end

    test "is not put in a network that has no gateway", ctx do
      third = network!(ctx.cred)
      member(ctx, :put, third)
      assert %{"error" => "no_gateway"} = place(ctx, :put, third, 409)
      assert row(ctx, third) == nil

      # Nor is a place it has answered as active while the gateway is away.
      %{id: gateway} = Repo.one!(gateway_place(ctx.work))
      away = from(g in NodeGrant, where: g.id == ^gateway)
      {1, _} = Repo.update_all(away, set: [status: :inactive])
      assert %{"error" => "no_gateway"} = place(ctx, :put, ctx.work, 409)
      assert %NodeGrant{status: :active} = row(ctx, ctx.work)
    end

    @tag :capture_log
    test "is asked for again where the device joins another network meanwhile", ctx do
      third = network!(ctx.cred)
      at_work = row(ctx, ctx.work)

      for verb <- [:put, :delete] do
        joining(ctx, third, fn ->
          assert %{"error" => "retry"} = place(ctx, verb, ctx.work, 503)
        end)

        assert row(ctx, third) == nil
        assert row(ctx, ctx.work) == at_work
      end

      assert %{"status" => "removed"} = place(ctx, :delete, ctx.work, 200)
    end

    test "is taken out of a closed network, not put in one, and is out when it reopens", ctx do
      call!(ctx.cred, :put, "/networks/#{ctx.work}/closure", 200)
      assert %{"error" => "network_closed"} = place(ctx, :put, ctx.work, 409)
      assert %NodeGrant{status: :active} = row(ctx, ctx.work)
      assert %{"status" => "removed"} = place(ctx, :delete, ctx.work, 200)
      assert %{"error" => "network_closed"} = place(ctx, :put, ctx.work, 409)

      call!(ctx.cred, :delete, "/networks/#{ctx.work}/closure", 200)
      reconciled!(ctx, [ctx.work])
      refute in?(ctx, ctx.work)
    end

    test "may be in none, and is the tenant's still", ctx do
      for network <- [ctx.home, ctx.work], do: place(ctx, :delete, network, 200)

      assert %{"status" => "active", "network_ids" => [], "control_closed" => false} =
               call!(ctx.cred, :get, "/nodes/#{ctx.laptop}", 200)

      reconciled!(ctx, [ctx.home, ctx.work])
      refute in?(ctx, ctx.home) or in?(ctx, ctx.work)
      assert %{"status" => "active"} = place(ctx, :put, ctx.home, 200)
      assert in?(ctx, ctx.home)
    end

    test "is told of in the timeline, by whom", ctx do
      place(ctx, :delete, ctx.work, 200)
      place(ctx, :put, ctx.work, 200)

      %{"events" => events} =
        call!(ctx.cred, :get, "/networks/#{ctx.work}/timeline?node_id=#{ctx.laptop}", 200)

      person = ctx.person

      assert [%{"actor" => %{"kind" => "user"} = back}, %{"actor" => out}] =
               Enum.filter(
                 events,
                 &(&1["ledger"] == "node_grant_events" and
                     &1["type"] in ["deactivated", "reactivated"])
               )

      assert back == out
      assert Enum.any?(Map.values(back), &(&1 == person))
    end

    test "a reason the caller gives is not taken for one of the service's own", ctx do
      body = %{enrollment_id: ctx.enrollment, reason: "membership ended"}
      place(ctx, :delete, ctx.work, 200, body)
      reconciled!(ctx, [ctx.work])
      refute in?(ctx, ctx.work)
    end
  end

  describe "the claim a decision is about" do
    setup do
      platform!()
      cred = credential!()
      network = network!(cred)
      person = member!(cred, network)

      ctx =
        Map.merge(%{cred: cred, network: network, person: person}, join!(cred, network, person))

      assert :ok = perform_job(UserGrantWorker, %{user_id: person})
      ctx
    end

    test "is named by its enrolment, and no other is taken for it", ctx do
      for verb <- [:put, :delete], id <- [UUIDv7.generate(), nil] do
        assert %{"error" => "claim_changed"} =
                 place(ctx, verb, ctx.network, 409, %{enrollment_id: id})
      end

      for verb <- [:put, :delete], body <- [%{}, %{enrollment_id: "x"}, %{enrollment_id: 1}] do
        assert %{"error" => "invalid"} = place(ctx, verb, ctx.network, 422, body)
      end

      assert [{"granted", nil}] = story(ctx, ctx.network)
    end

    test "is null for one that no enrolment made", ctx do
      ctx = %{ctx | laptop: node!(ctx.network, %{user_id: ctx.person}), enrollment: nil}
      assert %{"status" => "removed"} = place(ctx, :delete, ctx.network, 200)
      assert %{"status" => "active"} = place(ctx, :put, ctx.network, 200)
    end

    test "is over once the tenant lets the device go", ctx do
      call!(ctx.cred, :delete, "/nodes/#{ctx.laptop}", 200)

      for verb <- [:put, :delete],
          body <- [nil, %{}],
          do: assert(%{"error" => "not_found"} = place(ctx, verb, ctx.network, 404, body))
    end

    test "is a person's: a machine's device and the gateway have no such place", ctx do
      server = %{ctx | laptop: machine_node!(ctx.cred, ctx.network), enrollment: nil}
      %{node_id: gateway} = Repo.one!(gateway_place(ctx.network))

      for verb <- [:put, :delete] do
        assert %{"error" => "not_a_persons_device"} = place(server, verb, ctx.network, 409)

        assert %{"error" => "not_found"} =
                 place(%{server | laptop: gateway}, verb, ctx.network, 404)
      end

      assert %NodeGrant{status: :active} = row(server, ctx.network)
    end

    test "is what a removal stands under, whatever the times of the two say", ctx do
      claimed_at!(ctx, ctx.network, 60)

      for _twice <- 1..2 do
        assert %{"status" => "removed"} = place(ctx, :delete, ctx.network, 200)
        reconciled!(ctx, [ctx.network])
        refute in?(ctx, ctx.network)
      end

      # Another tenant has the device too, so it is live still when this one
      # lets it go and claims it anew.
      other = credential!()
      theirs = network!(other)
      claimed!(ctx, theirs, member!(other, theirs))
      call!(ctx.cred, :delete, "/nodes/#{ctx.laptop}", 200)
      claimed!(ctx, ctx.network, ctx.person)
      claimed_at!(ctx, ctx.network, -60)

      reconciled!(ctx, [])
      assert in?(ctx, ctx.network)
    end

    test "is over with its places, and one made after has them, whatever its time says", ctx do
      other = credential!()
      theirs = network!(other)
      claimed!(ctx, theirs, member!(other, theirs))
      second = network!(ctx.cred)
      place_gateway!(ctx.cred, second)
      member(ctx, :put, second)
      reconciled!(ctx, [])

      for seconds <- [-60, -2, 2, 60] do
        assert in?(ctx, ctx.network) and in?(ctx, second)
        %{id: claim} = NodeClaims.live_for(ctx.laptop, NodeClaims.tenant_of(ctx.network))
        call!(ctx.cred, :delete, "/nodes/#{ctx.laptop}", 200)

        for network <- [ctx.network, second] do
          refute row(ctx, network).status == :active
          assert last_end(ctx, network)["claim_id"] == claim
        end

        # Of one tenant, so of both its networks.
        claimed!(ctx, ctx.network, ctx.person)
        claimed_at!(ctx, ctx.network, seconds)
        reconciled!(ctx, [])
      end

      assert in?(ctx, ctx.network) and in?(ctx, second)
    end

    test "is one tenant's: another's place for the device is not touched", ctx do
      other = credential!()
      theirs = network!(other)
      them = member!(other, theirs)
      place_gateway!(other, theirs)

      # The device is theirs too, by a claim and a place of their own.
      claimed!(ctx, theirs, them)
      assert :ok = perform_job(UserGrantWorker, %{user_id: them})
      assert %NodeGrant{status: :active} = row(ctx, theirs)

      place(ctx, :delete, ctx.network, 200)
      assert %NodeGrant{status: :inactive} = row(ctx, ctx.network)
      assert %NodeGrant{status: :active} = row(ctx, theirs)

      # And each finds only its own networks and names only its own claim.
      place(ctx, :delete, theirs, 404)
      stranger = %{ctx | cred: other, person: them}
      assert %{"error" => "claim_changed"} = place(stranger, :delete, theirs, 409)
      place(stranger, :put, ctx.network, 404)
      assert %{"status" => "removed"} = place(%{stranger | enrollment: nil}, :delete, theirs, 200)
    end
  end

  # What the last end of the device's place says.
  defp last_end(ctx, network) do
    %{id: id} = row(ctx, network)

    Repo.one!(
      from(e in NodeGrantEvent,
        where: e.node_grant_id == ^id and e.kind == "deactivated",
        order_by: [desc: e.seq],
        limit: 1,
        select: e.payload
      )
    )
  end

  # Claimed for the person by the network's tenant, with no enrolment.
  defp claimed!(ctx, network, person) do
    actor = Actor.system(:test, network_id: network)
    attrs = %{name: "work laptop", user_id: person}
    {:ok, _node} = Nodes.claim(actor, Repo.get!(Node, ctx.laptop), attrs)
  end

  # The tenant's claim made so many seconds from now, by its host's clock.
  defp claimed_at!(ctx, network, seconds) do
    %{id: id} = NodeClaims.live_for(ctx.laptop, NodeClaims.tenant_of(network))
    at = DateTime.add(DateTime.utc_now(), seconds)
    {1, _} = Repo.update_all(from(c in NodeClaim, where: c.id == ^id), set: [claimed_at: at])
  end

  defp gateway_place(network) do
    from(g in NodeGrant,
      join: c in NodeClaim,
      on: c.node_id == g.node_id and is_nil(c.tenant_id),
      where: g.organization_id == ^network
    )
  end

  # The phone is a member's of the provider, exported to the consumer.
  describe "a place that is a link's" do
    setup do
      ctx = linked!()
      phone = node!(ctx.partner, %{user_id: ctx.ops_id})
      tag!(ctx, phone)
      ctx = Map.merge(ctx, %{laptop: phone, person: ctx.ops_id, enrollment: nil})
      assert %NodeGrant{status: :active, link_id: link} = row(ctx, ctx.acme)
      assert link == ctx.link_id
      ctx
    end

    test "is not ended or made by these", ctx do
      assert %{"error" => "link_place"} = place(ctx, :delete, ctx.acme, 409)
      assert %{"error" => "not_a_member"} = place(ctx, :put, ctx.acme, 409)
      assert [{"granted", nil}] = story(ctx, ctx.acme)
    end

    test "is no place of the device's once it has ended", ctx do
      call!(ctx.cred, :delete, "/networks/#{ctx.partner}/links/#{ctx.link_id}", 200)
      assert %NodeGrant{status: :inactive, link_id: link} = row(ctx, ctx.acme)
      assert link == ctx.link_id
      told = story(ctx, ctx.acme)

      assert %{"error" => "not_found"} = place(ctx, :delete, ctx.acme, 404)
      assert %{"error" => "not_a_member"} = place(ctx, :put, ctx.acme, 409)
      assert story(ctx, ctx.acme) == told
    end

    test "is the device's own by a `PUT`, once its owner is a member", ctx do
      member(ctx, :put, ctx.acme)
      assert %{"status" => "active"} = place(ctx, :put, ctx.acme, 200)
      assert %NodeGrant{status: :active, link_id: nil} = row(ctx, ctx.acme)

      # Taken out, no link takes it: not now, and not when its owner leaves.
      place(ctx, :delete, ctx.acme, 200)
      reconciled!(ctx, [ctx.acme])
      member(ctx, :delete, ctx.acme)
      reconciled!(ctx, [ctx.acme])
      refute in?(ctx, ctx.acme)
    end

    test "ends with the device's own in the provider, and may be again after it", ctx do
      place(ctx, :delete, ctx.partner, 200)
      assert %NodeGrant{status: :inactive} = row(ctx, ctx.acme)
      reconciled!(ctx, [ctx.partner])
      assert %NodeGrant{status: :inactive} = row(ctx, ctx.acme)

      place(ctx, :put, ctx.partner, 200)
      OrgLinks.sweep(Actor.system(:link_sweep))
      assert %NodeGrant{status: :active, link_id: link} = row(ctx, ctx.acme)
      assert link == ctx.link_id
    end
  end
end
