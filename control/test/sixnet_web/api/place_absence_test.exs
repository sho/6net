defmodule SixnetWeb.Api.PlaceAbsenceTest do
  @moduledoc """
  `PUT` and `DELETE /networks/:network_id/nodes/:node_id/absence`: a device its
  person keeps out of a network has no place there, whoever would give it one,
  until its person ends that.
  """

  use SixnetWeb.ConnCase, async: true
  use Oban.Testing, repo: Sixnet.Repo

  import Ecto.Query
  import Sixnet.OrgLinkFixtures
  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.Overlay
  alias Sixnet.Overlay.ClaimExpirySweeper
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.GrantWorker
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeGrantEvent
  alias Sixnet.Overlay.Nodes
  alias Sixnet.Overlay.OrgLinks
  alias Sixnet.Overlay.PlaceAbsence
  alias Sixnet.Overlay.UserGrantWorker
  alias Sixnet.Repo

  # A World rendered with no login origin says so.
  @moduletag :capture_log

  # Of the device, unless another is named.
  defp absence(ctx, verb, network, status \\ 200, opts \\ []) do
    node = Keyword.get(opts, :node, ctx.laptop)
    body = Keyword.get(opts, :body, %{enrollment_id: ctx.enrollment})
    path = "/networks/#{network}/nodes/#{node}/absence"
    headers = Keyword.get(opts, :headers, acting(ctx.person))
    call!(Keyword.get(opts, :cred, ctx.cred), verb, path, status, body, headers)
  end

  defp keep_out!(ctx, network) do
    assert absence(ctx, :put, network) ==
             %{"network_id" => network, "node_id" => ctx.laptop, "absent" => true}
  end

  defp let_back!(ctx, network) do
    assert absence(ctx, :delete, network) ==
             %{"network_id" => network, "node_id" => ctx.laptop, "absent" => false}
  end

  defp place(ctx, verb, network, status) do
    path = "/networks/#{network}/nodes/#{ctx.laptop}/place"
    call!(ctx.cred, verb, path, status, %{enrollment_id: ctx.enrollment}, acting(ctx.person))
  end

  defp member(ctx, verb, network),
    do: call!(ctx.cred, verb, "/networks/#{network}/members/#{ctx.person}", 200)

  defp approval(ctx, verb, network),
    do: call!(ctx.cred, verb, "/networks/#{network}/device-approval", 200)

  defp waiting(ctx, network) do
    %{"waiting" => devices} = call!(ctx.cred, :get, "/networks/#{network}/waiting", 200)
    for device <- devices, do: device["node_id"]
  end

  defp removed(ctx, network) do
    %{"removed" => devices} = call!(ctx.cred, :get, "/networks/#{network}/removed", 200)
    for device <- devices, do: device["node_id"]
  end

  defp join!(cred, network, person) do
    path = "/networks/#{network}/members/#{person}/enrollments"
    %{"enrollment" => material} = call!(cred, :post, path, 201, %{label: "laptop"})
    %{laptop: register!(material).id, enrollment: material["enrollment_id"]}
  end

  defp row(ctx, network),
    do: Repo.get_by(NodeGrant, node_id: ctx.laptop, organization_id: network)

  # The kinds of the events of the device's place, each with who it was by.
  defp story(ctx, network) do
    %NodeGrant{id: id} = row(ctx, network)
    events = from(e in NodeGrantEvent, where: e.node_grant_id == ^id, order_by: e.seq)
    for event <- Repo.all(events), do: {event.kind, event.actor_kind}
  end

  # As a tenant sees it: listed there, or not there at all.
  defp in?(ctx, network) do
    %{"nodes" => nodes} = call!(ctx.cred, :get, "/networks/#{network}/nodes", 200)
    listed = Enum.any?(nodes, &(&1["node_id"] == ctx.laptop))
    status = if listed, do: 200, else: 404
    call!(ctx.cred, :get, "/networks/#{network}/nodes/#{ctx.laptop}", status)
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

  describe "a laptop of a person's in two networks" do
    setup do
      platform!()
      cred = credential!()
      [home, work] = [network!(cred), network!(cred)]
      for network <- [home, work], do: place_gateway!(cred, network)
      person = member!(cred, home)

      ctx =
        Map.merge(
          %{cred: cred, home: home, work: work, person: person},
          join!(cred, home, person)
        )

      member(ctx, :put, work)
      reconciled!(ctx, [home, work])
      assert in?(ctx, home) and in?(ctx, work)
      ctx
    end

    test "leaves the one its person keeps it out of, and nothing else", ctx do
      service = service!(ctx.cred, ctx.work, ctx.laptop, 8080)
      at_home = {row(ctx, ctx.home), story(ctx, ctx.home)}
      keep_out!(ctx, ctx.work)

      refute in?(ctx, ctx.work)
      assert in?(ctx, ctx.home)
      assert {row(ctx, ctx.home), story(ctx, ctx.home)} == at_home
      assert List.last(story(ctx, ctx.work)) == {"deactivated", "user"}
      %{"services" => services} = call!(ctx.cred, :get, "/networks/#{ctx.work}/services", 200)
      refute Enum.any?(services, &(&1["id"] == service and &1["status"] == "approved"))
      home = ctx.home
      assert %{"network_ids" => [^home]} = call!(ctx.cred, :get, "/nodes/#{ctx.laptop}", 200)

      # Asked for again it is as it is.
      before = story(ctx, ctx.work)
      keep_out!(ctx, ctx.work)
      assert story(ctx, ctx.work) == before
    end

    test "is let back in at its address by nothing but its person", ctx do
      %{cred: cred, work: work, person: person} = ctx
      before = row(ctx, work)
      keep_out!(ctx, work)
      told = story(ctx, work)

      reconciled!(ctx, [work])
      for verb <- [:delete, :put], do: member(ctx, verb, work)
      reconciled!(ctx, [work])
      for verb <- [:put, :delete], do: call!(cred, verb, "/networks/#{work}/closure", 200)
      reconciled!(ctx, [work])
      assert %{"status" => "absent"} = place(ctx, :put, work, 200)

      actor = Actor.system(:test, network_id: work)
      [node, network] = [Repo.get!(Node, ctx.laptop), Repo.get!(Network, work)]
      assert Grants.ensure(actor, node, network, approved: true) == {:ok, :absent}
      refute in?(ctx, work)
      assert story(ctx, work) == told

      emptied_queue()
      let_back!(ctx, work)
      assert run_queued() == [person]
      assert in?(ctx, work)
      now = row(ctx, work)

      assert {now.id, now.host_index, now.dns_label} ==
               {before.id, before.host_index, before.dns_label}

      # One that is not absent is as it is, and nothing is queued for it.
      emptied_queue()
      let_back!(ctx, work)
      assert run_queued() == []
      assert in?(ctx, work)
    end

    test "is kept out before its person joins, and is never in", ctx do
      %{cred: cred, person: person} = ctx
      club = network!(cred)
      place_gateway!(cred, club)
      keep_out!(ctx, club)
      member(ctx, :put, club)
      reconciled!(ctx, [club])
      refute in?(ctx, club)
      assert row(ctx, club) == nil

      # Nor by a decision that no route makes.
      actor = Actor.new(:user, id: person, network_id: club, role: :manage)
      [node, network] = [Repo.get!(Node, ctx.laptop), Repo.get!(Network, club)]
      assert Overlay.grant_address(actor, node, network) == {:error, :absent}

      let_back!(ctx, club)
      run_queued()
      assert in?(ctx, club)
      assert [{"granted", _by}] = story(ctx, club)
    end

    test "is kept out of that network alone, and no other device with it", ctx do
      %{cred: cred, home: home, work: work, laptop: laptop, person: person} = ctx
      phone = Map.merge(ctx, join!(cred, home, person))
      reconciled!(phone, [work])
      [club, den] = [network!(cred), network!(cred)]
      for network <- [club, den], do: place_gateway!(cred, network)
      approval(ctx, :put, club)
      keep_out!(ctx, work)
      keep_out!(phone, club)
      for network <- [club, den], do: member(ctx, :put, network)
      for device <- [ctx, phone], do: reconciled!(device, [work, club, den])

      assert waiting(ctx, club) == [laptop]
      assert in?(ctx, den) and in?(phone, den) and in?(phone, work)

      # Let back into one, it is out of the other still, and so is the phone.
      keep_out!(ctx, den)
      keep_out!(phone, work)
      let_back!(ctx, work)
      for device <- [ctx, phone], do: reconciled!(device, [work, den])
      assert in?(ctx, work)
      refute in?(ctx, den)
      refute in?(phone, work)
      assert waiting(ctx, club) == [laptop]
    end

    test "is refused a place for the network's own reasons first", ctx do
      %{cred: cred, work: work} = ctx
      keep_out!(ctx, work)
      member(ctx, :delete, work)
      assert %{"error" => "not_a_member"} = place(ctx, :put, work, 409)
      call!(cred, :put, "/networks/#{work}/closure", 200)
      assert %{"error" => "network_closed"} = place(ctx, :put, work, 409)

      bare = network!(cred)
      member(ctx, :put, bare)
      assert %{"error" => "no_gateway"} = place(ctx, :put, bare, 409)
      keep_out!(ctx, bare)
      assert %{"error" => "no_gateway"} = place(ctx, :put, bare, 409)
    end

    test "leaves by the same call again, where it was given a place all the same", ctx do
      %{work: work} = ctx
      keep_out!(ctx, work)
      # As by an instance that does not know of absences.
      absences = Repo.all(PlaceAbsence)
      Repo.delete_all(PlaceAbsence)
      place(ctx, :put, work, 200)

      Repo.insert_all(
        PlaceAbsence,
        for(a <- absences, do: Map.take(a, PlaceAbsence.__schema__(:fields)))
      )

      assert in?(ctx, work)

      keep_out!(ctx, work)
      refute in?(ctx, work)
    end

    test "stays out after a decision of the network's, whatever its person does", ctx do
      %{work: work} = ctx
      place(ctx, :delete, work, 200)
      told = story(ctx, work)
      keep_out!(ctx, work)
      assert %{"status" => "removed"} = place(ctx, :delete, work, 200)
      let_back!(ctx, work)
      reconciled!(ctx, [work])
      refute in?(ctx, work)
      assert story(ctx, work) == told

      place(ctx, :put, work, 200)
      assert in?(ctx, work)
    end

    test "does not wait for approval while it is kept out, nor after if it was in", ctx do
      %{work: work, laptop: laptop} = ctx
      approval(ctx, :put, work)
      assert in?(ctx, work)
      keep_out!(ctx, work)
      assert waiting(ctx, work) == []

      let_back!(ctx, work)
      assert waiting(ctx, work) == []
      run_queued()
      assert in?(ctx, work)

      # Kept out while it waits, it is off the list, and on it again after.
      for verb <- [:delete, :put], do: member(ctx, verb, work)
      assert waiting(ctx, work) == [laptop]
      keep_out!(ctx, work)
      assert waiting(ctx, work) == []
      let_back!(ctx, work)
      assert waiting(ctx, work) == [laptop]
      place(ctx, :put, work, 200)
      assert in?(ctx, work)
    end

    test "is on the list of those taken out all the while it is one", ctx do
      %{work: work, laptop: laptop} = ctx
      approval(ctx, :put, work)
      place(ctx, :delete, work, 200)
      list = call!(ctx.cred, :get, "/networks/#{work}/removed", 200)
      assert %{"removed" => [%{"node_id" => ^laptop}]} = list

      # The same answer to the letter, so none says that its person keeps it out.
      for change <- [&keep_out!/2, &let_back!/2] do
        change.(ctx, work)
        assert call!(ctx.cred, :get, "/networks/#{work}/removed", 200) == list
        assert waiting(ctx, work) == []
      end

      # Kept out, and let in by the network: it is on neither list.
      keep_out!(ctx, work)
      assert %{"status" => "absent"} = place(ctx, :put, work, 200)
      assert removed(ctx, work) == []
      assert waiting(ctx, work) == []
    end

    test "is not let in when the network stops asking", ctx do
      %{work: work, person: person} = ctx
      approval(ctx, :put, work)
      keep_out!(ctx, work)
      emptied_queue()
      approval(ctx, :delete, work)
      assert run_queued() == []
      reconciled!(ctx, [work])
      refute in?(ctx, work)

      emptied_queue()
      let_back!(ctx, work)
      assert run_queued() == [person]
      assert in?(ctx, work)
    end

    test "is kept out of a closed network, and is out when it reopens", ctx do
      %{cred: cred, work: work} = ctx
      call!(cred, :put, "/networks/#{work}/closure", 200)
      keep_out!(ctx, work)
      call!(cred, :delete, "/networks/#{work}/closure", 200)
      reconciled!(ctx, [work])
      refute in?(ctx, work)

      # And let back while it is closed, it is in once it is open.
      call!(cred, :put, "/networks/#{work}/closure", 200)
      let_back!(ctx, work)
      run_queued()
      call!(cred, :delete, "/networks/#{work}/closure", 200)
      reconciled!(ctx, [work])
      assert in?(ctx, work)
    end

    test "is kept out through a lapse of its claim, and not once it is joined anew", ctx do
      %{cred: cred, home: home, work: work} = ctx
      keep_out!(ctx, work)
      expiry = "/nodes/#{ctx.laptop}/claim-expiry"
      at = DateTime.utc_now() |> DateTime.add(-60) |> DateTime.to_iso8601()
      call!(cred, :put, expiry, 200, %{expires_at: at, shorten: true})
      {:ok, _swept} = ClaimExpirySweeper.sweep()
      call!(cred, :put, expiry, 200, %{expires_at: nil})
      reconciled!(ctx, [work])
      refute in?(ctx, work)

      # Another tenant has it, so it is the same device that is claimed again.
      other = credential!()
      theirs = network!(other)
      claimed!(ctx.laptop, theirs, member!(other, theirs))
      call!(cred, :delete, "/nodes/#{ctx.laptop}", 200)
      claimed!(ctx.laptop, home, ctx.person)
      assert %{"error" => "claim_changed"} = absence(ctx, :delete, work, 409)
      reconciled!(ctx, [work])
      assert in?(ctx, work)
      refute PlaceAbsence.absent?(ctx.laptop, work)
    end

    test "is another tenant's as it was", ctx do
      other = credential!()
      theirs = network!(other)
      place_gateway!(other, theirs)
      person = member!(other, theirs)
      claimed!(ctx.laptop, theirs, person)
      them = %{ctx | cred: other, person: person, enrollment: nil}
      reconciled!(them, [theirs])
      assert in?(them, theirs)

      for network <- [ctx.home, ctx.work], do: keep_out!(ctx, network)
      reconciled!(them, [theirs])
      assert in?(them, theirs)
      assert %{"network_ids" => []} = call!(ctx.cred, :get, "/nodes/#{ctx.laptop}", 200)

      # Neither can say anything of the other's.
      assert %{"error" => "not_found"} = absence(ctx, :put, theirs, 404)
      assert %{"error" => "not_found"} = absence(them, :delete, ctx.work, 404)
      refute in?(ctx, ctx.work)
    end

    test "is not kept out by a call that does not name it", ctx do
      %{cred: cred, home: home, work: work} = ctx
      server = machine_node!(cred, work)

      gateway =
        Repo.one!(
          from(s in Overlay.NodeService,
            where: s.organization_id == ^work and s.kind == :gateway,
            select: s.node_id
          )
        )

      for verb <- [:put, :delete] do
        for body <- [%{}, %{enrollment_id: "laptop"}],
            do: assert(%{"error" => "invalid"} = absence(ctx, verb, work, 422, body: body))

        for id <- [nil, UUIDv7.generate()] do
          body = %{enrollment_id: id}
          assert %{"error" => "claim_changed"} = absence(ctx, verb, work, 409, body: body)
        end

        for opts <- [
              [node: server, body: %{enrollment_id: nil}],
              [node: gateway],
              [node: UUIDv7.generate()],
              [cred: credential!()]
            ],
            do: assert(%{"error" => "not_found"} = absence(ctx, verb, work, 404, opts))
      end

      assert in?(ctx, home) and in?(ctx, work)
      assert Repo.aggregate(PlaceAbsence, :count) == 0
    end
  end

  describe "whose it is to say" do
    setup do
      platform!()
      cred = credential!()
      work = network!(cred)
      place_gateway!(cred, work)
      person = member!(cred, work)
      ctx = Map.merge(%{cred: cred, work: work, person: person}, join!(cred, work, person))
      reconciled!(ctx, [work])
      assert in?(ctx, work)
      # Another member's, who manages, and has a device there too.
      other = member!(cred, work)
      Map.merge(ctx, %{other: other, theirs: join!(cred, work, other)})
    end

    test "is its person's alone, and to anybody else it is not there", ctx do
      %{work: work, person: person, other: other} = ctx
      manages = %{"x-sixnet-actor-role" => "manage"}

      others = [
        %{},
        manages,
        acting(other),
        Map.merge(acting(other), manages),
        %{acting(person) | "x-sixnet-actor-kind" => "admin"},
        %{acting(person) | "x-sixnet-actor-kind" => "llm_on_behalf_of_user"},
        acting(UUIDv7.generate()),
        acting("its person")
      ]

      # Whichever claim they name.
      bodies = for id <- [ctx.enrollment, nil, UUIDv7.generate()], do: %{enrollment_id: id}

      refused = fn verb ->
        before = {story(ctx, work), Repo.all(PlaceAbsence), all_enqueued()}

        for headers <- others, body <- bodies do
          answer = absence(ctx, verb, work, 404, headers: headers, body: body)
          assert answer == %{"error" => "not_found"}
        end

        assert {story(ctx, work), Repo.all(PlaceAbsence), all_enqueued()} == before
      end

      for verb <- [:put, :delete], do: refused.(verb)
      assert in?(ctx, work)
      keep_out!(ctx, work)
      for verb <- [:put, :delete], do: refused.(verb)
      refute in?(ctx, work)

      # However the id is written, and with no kind, which is a user's.
      named = %{"x-sixnet-actor-id" => String.upcase(person)}
      assert %{"absent" => false} = absence(ctx, :delete, work, 200, headers: named)
      assert %{"absent" => true} = absence(ctx, :put, work, 200, headers: named)
    end

    test "is no reader's, not even its person's", ctx do
      headers = Map.put(acting(ctx.person), "x-sixnet-actor-role", "read")

      for verb <- [:put, :delete],
          do:
            assert(
              %{"error" => "read_only"} = absence(ctx, verb, ctx.work, 403, headers: headers)
            )

      assert in?(ctx, ctx.work)
    end

    test "is answered again under its key to its person, and to nobody else", ctx do
      %{cred: cred, work: work} = ctx
      path = "/networks/#{work}/nodes/#{ctx.laptop}/absence"
      body = %{enrollment_id: ctx.enrollment}

      ask = fn verb, headers ->
        conn = call(cred, verb, path, body, Map.put(headers, "idempotency-key", "one-#{verb}"))
        {conn.status, conn.resp_body, get_resp_header(conn, "idempotency-replayed")}
      end

      for verb <- [:put, :delete] do
        assert {200, said, []} = ask.(verb, acting(ctx.person))
        told = story(ctx, work)
        assert ask.(verb, acting(ctx.person)) == {200, said, ["true"]}
        assert story(ctx, work) == told

        for headers <- [%{}, acting(ctx.other)],
            do: assert({422, ~s({"error":"idempotency_key_reused"}), []} = ask.(verb, headers))
      end
    end
  end

  # The phone is a member's of the provider, exported to the consumer.
  describe "a device that is there by a link" do
    setup do
      ctx = linked!()
      phone = node!(ctx.partner, %{user_id: ctx.ops_id})
      tag!(ctx, phone)
      ctx = Map.merge(ctx, %{laptop: phone, person: ctx.ops_id, enrollment: nil})
      assert %NodeGrant{status: :active, link_id: link} = row(ctx, ctx.acme)
      assert link == ctx.link_id
      ctx
    end

    test "leaves, and no link brings it back until its person does", ctx do
      %{acme: acme, link_id: link} = ctx
      keep_out!(ctx, acme)
      assert %NodeGrant{status: :inactive} = row(ctx, acme)
      assert in?(ctx, ctx.partner)
      told = story(ctx, acme)

      # The sweep asks the writer for nothing, and the writer gives nothing.
      sweep()
      export!(ctx)
      name = {"phone", ctx.partner_org.slug}
      actor = Actor.system(:test, network_id: acme)
      assert {:ok, :left} = Grants.ensure_link_guest(actor, ctx.laptop, ctx.acme_org, link, name)
      assert story(ctx, acme) == told

      let_back!(ctx, acme)
      sweep()
      assert %NodeGrant{status: :active, link_id: ^link} = row(ctx, acme)
    end

    test "is back by the link once the provider's network reopens", ctx do
      %{acme: acme, partner: partner, link_id: link} = ctx
      keep_out!(ctx, acme)
      call!(ctx.cred, :put, "/networks/#{partner}/closure", 200)
      let_back!(ctx, acme)
      for _ <- 1..2, do: sweep()
      assert %NodeGrant{status: :inactive} = row(ctx, acme)

      call!(ctx.cred, :delete, "/networks/#{partner}/closure", 200)
      sweep()
      assert %NodeGrant{status: :active, link_id: ^link} = row(ctx, acme)
    end

    test "is no link's to bring back once the network has taken it out", ctx do
      %{acme: acme} = ctx
      keep_out!(ctx, acme)

      # The link's place that ended is still the only one it has had.
      member(ctx, :put, acme)
      reconciled!(ctx, [acme])
      assert %{"status" => "removed"} = place(ctx, :delete, acme, 200)
      let_back!(ctx, acme)
      assert %NodeGrant{status: :inactive, link_id: <<_::binary>>} = row(ctx, acme)

      still_out! = fn ->
        emptied_queue()
        sweep()
        export!(ctx)
        assert run_queued() == []
        reconciled!(ctx, [acme])
        assert %NodeGrant{status: :inactive} = row(ctx, acme)
      end

      assert OrgLinks.link_places_of_members() == []
      still_out!.()
      member(ctx, :delete, acme)
      still_out!.()

      member(ctx, :put, acme)
      place(ctx, :put, acme, 200)
      assert %NodeGrant{status: :active, link_id: nil} = row(ctx, acme)
    end

    test "is no link's to bring in where it never had a place and was taken out", ctx do
      %{partner: partner, person: person} = ctx
      # Another device of the person's, exported once it has been decided about.
      phone = node!(partner, %{user_id: person})
      ctx = %{ctx | laptop: phone}
      keep_out!(ctx, ctx.acme)
      member(ctx, :put, ctx.acme)
      reconciled!(ctx, [ctx.acme])
      assert %{"status" => "removed"} = place(ctx, :delete, ctx.acme, 200)
      member(ctx, :delete, ctx.acme)
      let_back!(ctx, ctx.acme)
      tag!(ctx, phone)
      sweep()
      export!(ctx)
      assert row(ctx, ctx.acme) == nil
      actor = Actor.system(:test, network_id: ctx.acme)
      name = {"phone", ctx.partner_org.slug}

      assert {:ok, :already_member} =
               Grants.ensure_link_guest(actor, phone, ctx.acme_org, ctx.link_id, name)

      assert row(ctx, ctx.acme) == nil
    end

    test "is the link's again where it was let in meanwhile and its person has left", ctx do
      %{acme: acme, link_id: link} = ctx
      member(ctx, :put, acme)
      reconciled!(ctx, [acme])
      assert %{"status" => "removed"} = place(ctx, :delete, acme, 200)
      keep_out!(ctx, acme)
      assert %{"status" => "absent"} = place(ctx, :put, acme, 200)
      member(ctx, :delete, acme)
      let_back!(ctx, acme)

      # The place itself still says that it was taken out. What was decided since
      # is what counts, for the report and for the sweep.
      assert [%{node_id: id}] = OrgLinks.hand_overs().to_links
      assert id == ctx.laptop
      sweep()
      assert %NodeGrant{status: :active, link_id: ^link} = row(ctx, acme)
    end

    test "is not reported as a link's to have once it was taken out meanwhile", ctx do
      %{acme: acme} = ctx
      member(ctx, :put, acme)
      reconciled!(ctx, [acme])
      keep_out!(ctx, acme)
      assert %{"status" => "removed"} = place(ctx, :delete, acme, 200)
      member(ctx, :delete, acme)
      let_back!(ctx, acme)
      assert OrgLinks.hand_overs().to_links == []
      sweep()
      assert %NodeGrant{status: :inactive, link_id: nil} = row(ctx, acme)
    end

    test "is nobody's to place while its person is a member, nor when they leave", ctx do
      %{acme: acme, link_id: link, person: person} = ctx
      keep_out!(ctx, acme)
      member(ctx, :put, acme)
      reconciled!(ctx, [acme])
      assert %NodeGrant{status: :inactive} = row(ctx, acme)
      assert OrgLinks.link_places_of_members() == []
      emptied_queue()
      sweep()
      assert run_queued() == []

      # Its own from here on, by its person's membership.
      let_back!(ctx, acme)
      assert run_queued() == [person]
      assert %NodeGrant{status: :active, link_id: nil} = row(ctx, acme)

      keep_out!(ctx, acme)
      member(ctx, :delete, acme)
      reconciled!(ctx, [acme])
      assert %NodeGrant{status: :inactive, link_id: nil} = row(ctx, acme)
      assert %{to_links: []} = OrgLinks.hand_overs()

      let_back!(ctx, acme)
      assert %{to_links: [%{node_id: node}]} = OrgLinks.hand_overs()
      assert node == ctx.laptop
      sweep()
      assert %NodeGrant{status: :active, link_id: ^link} = row(ctx, acme)
    end

    test "waits after, where the consumer asks and its person is a member", ctx do
      %{acme: acme, link_id: link, laptop: phone} = ctx
      approval(ctx, :put, acme)
      member(ctx, :put, acme)
      reconciled!(ctx, [acme])
      assert %NodeGrant{status: :active, link_id: ^link} = row(ctx, acme)

      keep_out!(ctx, acme)
      assert waiting(ctx, acme) == []
      let_back!(ctx, acme)
      reconciled!(ctx, [acme])
      assert %NodeGrant{status: :inactive} = row(ctx, acme)
      assert waiting(ctx, acme) == [phone]

      # The network's calls about it meanwhile, as about any that waits.
      keep_out!(ctx, acme)
      assert %{"error" => "not_found"} = place(ctx, :delete, acme, 404)
      assert %{"status" => "absent"} = place(ctx, :put, acme, 200)
      assert %{"status" => "removed"} = place(ctx, :delete, acme, 200)
      assert removed(ctx, acme) == [phone]
      let_back!(ctx, acme)
      reconciled!(ctx, [acme])
      assert waiting(ctx, acme) == []
      assert removed(ctx, acme) == [phone]

      keep_out!(ctx, acme)
      assert %{"status" => "absent"} = place(ctx, :put, acme, 200)
      let_back!(ctx, acme)
      reconciled!(ctx, [acme])
      assert waiting(ctx, acme) == []
      assert removed(ctx, acme) == []
      assert %NodeGrant{status: :active, link_id: nil} = row(ctx, acme)
    end

    test "leaves the consumer when its person keeps it out of the provider", ctx do
      keep_out!(ctx, ctx.partner)
      assert %NodeGrant{status: :inactive} = row(ctx, ctx.partner)
      assert %NodeGrant{status: :inactive} = row(ctx, ctx.acme)
    end
  end

  # Of the phone, in the provider and in the consumer it is exported to. Its
  # person has a place to be in besides, so that leaving the provider is not
  # leaving the tenant.
  describe "what the timeline tells" do
    setup do
      ctx = linked!()
      home = network!(ctx.cred)
      place_gateway!(ctx.cred, home)
      phone = node!(ctx.partner, %{user_id: ctx.ops_id})
      tag!(ctx, phone)
      server = machine_node!(ctx.cred, ctx.partner)

      ctx =
        Map.merge(ctx, %{
          laptop: phone,
          person: ctx.ops_id,
          enrollment: nil,
          server: server,
          theirs: service!(ctx.cred, ctx.partner, server, 9090)
        })

      member(ctx, :put, home)
      back!(ctx)
      ctx
    end

    # In both, with a service there, a path to it and a path from the device.
    defp back!(ctx) do
      %{cred: cred, partner: partner, laptop: phone, server: server} = ctx
      reconciled!(ctx, [partner])
      export!(ctx)
      assert in?(ctx, partner) and in?(ctx, ctx.acme)
      service = service!(cred, partner, phone, 8080)

      for {from, to} <- [{server, service}, {phone, ctx.theirs}] do
        path = %{node_id: from, service_id: to, expires_at: in_an_hour()}
        assert call(cred, :post, "/networks/#{partner}/reach", path).status in [200, 201]
      end
    end

    defp timeline(ctx, network),
      do: call!(ctx.cred, :get, "/networks/#{network}/timeline?limit=200", 200)["events"]

    # What `act` adds to both timelines: every key of each row but which event it
    # is and when, and for a path, which may be made anew, but which path.
    defp added(ctx, act) do
      networks = [ctx.partner, ctx.acme]
      before = for network <- networks, event <- timeline(ctx, network), do: event["event_id"]
      act.()

      for network <- networks do
        rows = Enum.reject(timeline(ctx, network), &(&1["event_id"] in before))
        ids = Enum.map(rows, & &1["event_id"])

        rows
        |> Enum.map(fn row ->
          subject = if row["ledger"] == "reach_grant_events", do: %{"id" => nil}, else: %{}

          row
          |> Map.drop(["event_id", "at"])
          |> Map.update!("subject", &Map.merge(&1, subject))
          |> Map.update!("causation_id", &(&1 && {:one_of_these, &1 in ids}))
        end)
        |> Enum.sort()
      end
    end

    defp named(person, name), do: Map.put(acting(person), "x-sixnet-actor-display", name)

    test "of a device kept out is what the end of its person's membership is", ctx do
      %{partner: partner, person: person} = ctx

      left =
        added(ctx, fn ->
          member(ctx, :delete, partner)
          run_queued()
        end)

      returned =
        added(ctx, fn ->
          emptied_queue()
          member(ctx, :put, partner)
          run_queued()
          sweep()
        end)

      back!(ctx)
      by = [headers: named(person, "Priya")]

      kept_out =
        added(ctx, fn -> assert %{"absent" => true} = absence(ctx, :put, partner, 200, by) end)

      # The place, its service, both paths, and the place by the link.
      assert [there, by_the_link] = kept_out
      count = &(&1 |> Enum.map(fn row -> {row["ledger"], row["type"]} end) |> Enum.frequencies())

      assert %{
               {"node_grant_events", "deactivated"} => 1,
               {"node_service_events", "removed"} => 1,
               {"reach_grant_events", "revoked"} => paths
             } = count.(there)

      assert paths >= 2
      assert count.(by_the_link) == %{{"node_grant_events", "deactivated"} => 1}
      assert kept_out == left

      for row <- List.flatten(kept_out) do
        assert Map.keys(row["actor"]) == ["display", "kind"]
        assert row["actor"] == %{"kind" => "system", "display" => "overlay_membership"}
        refute inspect(row) =~ person
        refute inspect(row) =~ "Priya"
        refute inspect(row) =~ "kept"
      end

      # The ledgers have whose act it was, in either network.
      for network <- [partner, ctx.acme],
          do: assert(List.last(story(ctx, network)) == {"deactivated", "user"})

      let_back =
        added(ctx, fn ->
          emptied_queue()
          assert %{"absent" => false} = absence(ctx, :delete, partner, 200, by)
          run_queued()
          sweep()
        end)

      assert [[_ | _], [_ | _]] = let_back
      assert let_back == returned
    end

    test "of a link's place its person ends alone names nobody", ctx do
      assert [[], [row]] = added(ctx, fn -> keep_out!(ctx, ctx.acme) end)
      assert %{"ledger" => "node_grant_events", "type" => "deactivated"} = row
      assert row["actor"] == %{"kind" => "system", "display" => "overlay_membership"}
    end

    test "of what a person does otherwise to their device is by them", ctx do
      %{cred: cred, partner: partner, laptop: phone} = ctx
      as_priya = named(ctx.person, "Priya")
      by_them = %{"kind" => "user", "display" => "Priya"}
      service = service!(cred, partner, phone, 8081)

      unshared =
        added(ctx, fn ->
          call!(cred, :delete, "/networks/#{partner}/services/#{service}", 200, %{}, as_priya)
        end)

      assert [[_ | _] = rows, []] = unshared
      assert Enum.all?(rows, &(&1["actor"] == by_them))

      path = "/networks/#{partner}/nodes/#{phone}/place"

      taken_out =
        added(ctx, fn -> call!(cred, :delete, path, 200, %{enrollment_id: nil}, as_priya) end)

      assert [[_ | _] = there, [_ | _] = by_the_link] = taken_out
      assert Enum.all?(there ++ by_the_link, &(&1["actor"] == by_them))

      let_in =
        added(ctx, fn ->
          call!(cred, :put, path, 200, %{enrollment_id: nil}, as_priya)
          sweep()
        end)

      # What a job of another name does is told by that name.
      assert [[_ | _] = there, [by_the_sweep]] = let_in
      assert Enum.all?(there, &(&1["actor"] == by_them))
      assert by_the_sweep["actor"] == %{"kind" => "system", "display" => "link_sweep"}

      removed =
        added(ctx, fn -> call!(cred, :delete, "/nodes/#{phone}", 200, %{}, as_priya) end)

      assert [[_ | _] = there, [_ | _] = by_the_link] = removed
      assert Enum.all?(there ++ by_the_link, &(&1["actor"] == by_them))
    end
  end

  # Claimed for the person by the network's tenant, with no enrolment.
  defp claimed!(node, network, person) do
    actor = Actor.system(:test, network_id: network)
    attrs = %{name: "work laptop", user_id: person}
    {:ok, _node} = Nodes.claim(actor, Repo.get!(Node, node), attrs)
  end
end
