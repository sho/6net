defmodule SixnetWeb.Api.TimelineOfAStayTest do
  @moduledoc """
  What a network's timeline tells of a device itself: what happened to it while
  it had a place there, the end of the place and what ended it among that, and
  its joining where the enrolment was the network's.
  """

  use SixnetWeb.ConnCase, async: true

  import Ecto.Query
  import Sixnet.OrgLinkFixtures, only: [linked!: 0, tag!: 2, export!: 1]
  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.Overlay.EnrollmentFlow
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaim
  alias Sixnet.Overlay.NodeEvent
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeGrantEvent
  alias Sixnet.Overlay.Nodes
  alias Sixnet.Overlay.UserGrants
  alias Sixnet.Repo

  # A World rendered with no login origin says so.
  @moduletag :capture_log

  # A person in two networks, and their laptop, enrolled in the first.
  setup tags do
    if tags[:by_a_link], do: linked!(), else: in_two_networks()
  end

  defp in_two_networks do
    platform!()
    cred = credential!()
    [home, work] = [network!(cred), network!(cred)]
    for network <- [home, work], do: place_gateway!(cred, network)
    person = member!(cred, home)
    ctx = %{cred: cred, home: home, work: work, person: person}
    member(ctx, :put, work)
    ctx = Map.merge(ctx, join!(ctx, home))
    placed!(ctx)
    ctx
  end

  defp join!(ctx, network) do
    path = "/networks/#{network}/members/#{ctx.person}/enrollments"
    %{"enrollment" => material} = call!(ctx.cred, :post, path, 201, %{label: "laptop"})
    %{laptop: register!(material).id, enrollment: material["enrollment_id"]}
  end

  defp member(ctx, verb, network) do
    call!(ctx.cred, verb, "/networks/#{network}/members/#{ctx.person}", 200)
    if Map.has_key?(ctx, :laptop), do: placed!(ctx)
  end

  # The places that the person's memberships give and end.
  defp placed!(ctx), do: assert({:ok, _done} = UserGrants.reconcile(ctx.person))

  defp place(ctx, verb, network) do
    path = "/networks/#{network}/nodes/#{ctx.laptop}/place"
    body = %{enrollment_id: ctx.enrollment}
    call!(ctx.cred, verb, path, 200, body, acting(ctx.person))
  end

  # Something that happens to the device and in no network: each a later time.
  defp dated!(ctx) do
    seconds = 3600 + System.unique_integer([:positive, :monotonic])
    at = DateTime.utc_now() |> DateTime.add(seconds) |> DateTime.to_iso8601()
    body = %{expires_at: at, shorten: true}
    call!(ctx.cred, :put, "/nodes/#{ctx.laptop}/claim-expiry", 200, body)
  end

  defp let_go!(ctx), do: call!(ctx.cred, :delete, "/nodes/#{ctx.laptop}", 200)

  defp timeline(ctx, network, query \\ ""),
    do: call!(ctx.cred, :get, "/networks/#{network}/timeline?limit=200" <> query, 200)["events"]

  # What the network is told of the device itself, the oldest first, and the same
  # asked of the network and of the device in it.
  defp told(ctx, network) do
    of = fn events ->
      for %{"ledger" => "node_events", "subject" => %{"id" => id}} = event <- Enum.reverse(events),
          id == ctx.laptop,
          do: event["type"]
    end

    said = of.(timeline(ctx, network))
    assert of.(timeline(ctx, network, "&node_id=#{ctx.laptop}")) == said
    said
  end

  # Every other ledger's rows of the timeline.
  defp rest(ctx, network),
    do: Enum.reject(timeline(ctx, network), &(&1["ledger"] == "node_events"))

  # The place's last event of the kind, changed. The ledgers take no change to a
  # row. This is a host whose clock was behind when it wrote a place's end, or a
  # row of a release that marked none, or two events of one instant. The role is
  # this transaction's, which is the test's own and is rolled back, and is put
  # back at once.
  defp rewritten!(ctx, kind, network, change) do
    %NodeGrant{id: place} = place_of(ctx, network)
    of_kind = from(e in NodeGrantEvent, where: e.kind == ^kind and e.node_grant_id == ^place)
    last = from(e in of_kind, order_by: [desc: e.seq], limit: 1, select: e.id)
    Repo.query!("SET LOCAL session_replication_role = replica")
    {1, _rows} = Repo.update_all(from(e in of_kind, where: e.id in subquery(last)), change)
    Repo.query!("SET LOCAL session_replication_role = origin")
  end

  describe "a device that left one network of two" do
    test "has nothing more told of it there, and everything where it is", ctx do
      dated!(ctx)
      assert told(ctx, ctx.home) == ["enrolled", "claimed", "claim_expiry_set"]
      assert told(ctx, ctx.work) == ["claim_expiry_set"]

      member(ctx, :delete, ctx.work)
      left = {told(ctx, ctx.work), rest(ctx, ctx.work)}
      assert {["claim_expiry_set"], others} = left
      assert Enum.any?(others, &(&1["type"] == "deactivated"))
      dated!(ctx)
      node_credential!(ctx.laptop)
      let_go!(ctx)

      # The network is told of its leaving, and not of its end since.
      assert {told(ctx, ctx.work), rest(ctx, ctx.work)} == left

      assert told(ctx, ctx.home) ==
               ~w(enrolled claimed claim_expiry_set claim_expiry_set credential_issued revoked)
    end

    test "or was taken out, or is kept out by its person, no more than that", ctx do
      absence = "/networks/#{ctx.work}/nodes/#{ctx.laptop}/absence"
      body = %{enrollment_id: ctx.enrollment}

      for {out, back} <- [
            {fn -> place(ctx, :delete, ctx.work) end, fn -> place(ctx, :put, ctx.work) end},
            {fn -> call!(ctx.cred, :put, absence, 200, body, acting(ctx.person)) end,
             fn -> call!(ctx.cred, :delete, absence, 200, body, acting(ctx.person)) end}
          ] do
        before = told(ctx, ctx.work)
        out.()
        dated!(ctx)
        assert told(ctx, ctx.work) == before

        # Back, it is told of from then, and not of the time between.
        back.()
        placed!(ctx)
        assert told(ctx, ctx.work) == before
        dated!(ctx)
        assert told(ctx, ctx.work) == before ++ ["claim_expiry_set"]
      end

      place(ctx, :delete, ctx.work)
      before = told(ctx, ctx.work)
      let_go!(ctx)
      assert told(ctx, ctx.work) == before
      assert List.last(told(ctx, ctx.home)) == "revoked"
    end
  end

  # The beginning and the end of a stay are both of it.
  describe "what happens to a device at the instant" do
    setup ctx do
      dated!(ctx)
      member(ctx, :delete, ctx.work)
      dated = from(e in NodeEvent, where: e.node_id == ^ctx.laptop, order_by: [desc: e.seq])
      %NodeEvent{kind: "claim_expiry_set", occurred_at: at} = Repo.one!(limit(dated, 1))
      assert told(ctx, ctx.work) == ["claim_expiry_set"]

      %{
        at: at,
        just_before: DateTime.add(at, -1, :microsecond),
        just_after: DateTime.add(at, 1, :microsecond)
      }
    end

    test "its place begins is told, and what happens just before is not", ctx do
      rewritten!(ctx, "granted", ctx.work, set: [occurred_at: ctx.at])
      assert told(ctx, ctx.work) == ["claim_expiry_set"]
      rewritten!(ctx, "granted", ctx.work, set: [occurred_at: ctx.just_after])
      assert told(ctx, ctx.work) == []
    end

    test "its place ends is told, and what happens just after is not", ctx do
      rewritten!(ctx, "deactivated", ctx.work, set: [occurred_at: ctx.at])
      assert told(ctx, ctx.work) == ["claim_expiry_set"]
      rewritten!(ctx, "deactivated", ctx.work, set: [occurred_at: ctx.just_before])
      assert told(ctx, ctx.work) == []
    end

    test "its place begins and ends at once is told", ctx do
      for kind <- ["granted", "deactivated"],
          do: rewritten!(ctx, kind, ctx.work, set: [occurred_at: ctx.at])

      assert told(ctx, ctx.work) == ["claim_expiry_set"]
    end

    test "its place ends is not told where the place had begun after that", ctx do
      rewritten!(ctx, "granted", ctx.work, set: [occurred_at: ctx.just_after])
      rewritten!(ctx, "deactivated", ctx.work, set: [occurred_at: ctx.at])
      assert told(ctx, ctx.work) == []
    end

    test "its place comes back is told, and what happens just before is not", ctx do
      member(ctx, :put, ctx.work)
      rewritten!(ctx, "deactivated", ctx.work, set: [occurred_at: ctx.just_before])
      rewritten!(ctx, "reactivated", ctx.work, set: [occurred_at: ctx.at])
      assert told(ctx, ctx.work) == ["claim_expiry_set"]
      rewritten!(ctx, "reactivated", ctx.work, set: [occurred_at: ctx.just_after])
      assert told(ctx, ctx.work) == []
    end
  end

  # Of the ends written after a stay began, the first by time is its end, also
  # where that is a later stay's, by a clock that was behind.
  test "a stay is over at the earliest end written since it began", ctx do
    dated!(ctx)
    for verb <- [:delete, :put, :delete], do: member(ctx, verb, ctx.work)
    assert told(ctx, ctx.work) == ["claim_expiry_set"]
    dated = from(e in NodeEvent, where: e.node_id == ^ctx.laptop, order_by: [desc: e.seq])
    %NodeEvent{kind: "claim_expiry_set", occurred_at: at} = Repo.one!(limit(dated, 1))

    rewritten!(ctx, "deactivated", ctx.work, set: [occurred_at: at])
    assert told(ctx, ctx.work) == ["claim_expiry_set"]
    just_before = DateTime.add(at, -1, :microsecond)
    rewritten!(ctx, "deactivated", ctx.work, set: [occurred_at: just_before])
    assert told(ctx, ctx.work) == []
  end

  test "a stay goes on when another device's ends", ctx do
    colleague = member!(ctx.cred, ctx.work)
    node!(ctx.work, %{user_id: colleague})
    call!(ctx.cred, :delete, "/networks/#{ctx.work}/members/#{colleague}", 200)
    assert {:ok, _done} = UserGrants.reconcile(colleague)
    dated!(ctx)
    assert told(ctx, ctx.work) == ["claim_expiry_set"]
  end

  describe "the end of a device" do
    test "is told in each network it was in, with what ended there", ctx do
      let_go!(ctx)

      for network <- [ctx.home, ctx.work] do
        assert List.last(told(ctx, network)) == "revoked"
        assert Enum.any?(rest(ctx, network), &(&1["type"] == "deactivated"))
      end
    end

    test "is told there whatever the clock of the place's end", ctx do
      let_go!(ctx)
      an_hour_ago = DateTime.add(DateTime.utc_now(), -3600)

      for network <- [ctx.home, ctx.work] do
        rewritten!(ctx, "deactivated", network, set: [occurred_at: an_hour_ago])
        assert List.last(told(ctx, network)) == "revoked"
      end
    end

    test "is told by its time where the place's end does not say what it ended with", ctx do
      let_go!(ctx)

      for network <- [ctx.home, ctx.work] do
        rewritten!(ctx, "deactivated", network,
          set: [payload: %{"reason" => "the node was revoked: x"}]
        )

        assert List.last(told(ctx, network)) == "revoked"
      end
    end

    # The device stays the other tenant's, so what ends is this one's claim.
    test "for one tenant of two is told in its networks alone", ctx do
      other = credential!()
      theirs = network!(other)
      place_gateway!(other, theirs)
      person = member!(other, theirs)
      actor = Actor.system(:test, network_id: theirs)
      attrs = %{name: "work laptop", user_id: person}
      {:ok, _node} = Nodes.claim(actor, Repo.get!(Node, ctx.laptop), attrs)
      assert {:ok, _done} = UserGrants.reconcile(person)
      them = %{ctx | cred: other}
      assert told(them, theirs) == []

      member(ctx, :delete, ctx.work)
      before = told(ctx, ctx.work)
      dated!(ctx)
      node_credential!(ctx.laptop)
      let_go!(ctx)
      assert Repo.get!(Node, ctx.laptop).status == :active

      assert told(ctx, ctx.home) ==
               ~w(enrolled claimed claim_expiry_set credential_issued revoked)

      # By whatever clock the place's end was written.
      an_hour_ago = DateTime.add(DateTime.utc_now(), -3600)
      rewritten!(ctx, "deactivated", ctx.home, set: [occurred_at: an_hour_ago])
      assert told(ctx, ctx.home) == ~w(enrolled claimed revoked)
      assert told(ctx, ctx.work) == before
      assert told(them, theirs) == ["credential_issued"]

      # What the other does with it since is told to neither network of this one.
      let_go!(them)
      assert told(them, theirs) == ["credential_issued", "revoked"]
      assert List.last(told(ctx, ctx.home)) == "revoked"
      assert Enum.count(told(ctx, ctx.home), &(&1 == "revoked")) == 1
      assert told(ctx, ctx.work) == before
    end

    @tag :by_a_link
    test "is told where the device was by a link, and its joining is not", ctx do
      phone = node!(ctx.partner, %{user_id: ctx.ops_id})
      tag!(ctx, phone)
      export!(ctx)
      ctx = Map.merge(ctx, %{laptop: phone, person: ctx.ops_id})
      assert %NodeGrant{status: :active, link_id: <<_::binary>>} = place_of(ctx, ctx.acme)
      dated!(ctx)
      assert told(ctx, ctx.acme) == ["claim_expiry_set"]
      let_go!(ctx)
      assert told(ctx, ctx.acme) == ["claim_expiry_set", "revoked"]
      an_hour_ago = DateTime.add(DateTime.utc_now(), -3600)
      rewritten!(ctx, "deactivated", ctx.acme, set: [occurred_at: an_hour_ago])
      assert told(ctx, ctx.acme) == ["revoked"]
    end
  end

  defp place_of(ctx, network),
    do: Repo.get_by(NodeGrant, node_id: ctx.laptop, organization_id: network)

  describe "a device that waits for approval" do
    test "is told of from its joining on once it is let in, but for its waiting", ctx do
      club = network!(ctx.cred)
      place_gateway!(ctx.cred, club)
      call!(ctx.cred, :put, "/networks/#{club}/device-approval", 200)
      member(ctx, :put, club)
      ctx = Map.merge(ctx, join!(ctx, club))
      placed!(ctx)
      dated!(ctx)

      # Nothing at all of the device itself, which has never been in.
      assert place_of(ctx, club) == nil
      refute Enum.any?(timeline(ctx, club), &(&1["subject"]["id"] == ctx.laptop))
      call!(ctx.cred, :get, "/networks/#{club}/timeline?node_id=#{ctx.laptop}", 404)

      place(ctx, :put, club)
      assert told(ctx, club) == ["enrolled", "claimed"]
      # Its other networks did not enrol it, and had it before the date was set.
      assert told(ctx, ctx.home) == ["claim_expiry_set"]
      dated!(ctx)
      assert told(ctx, club) == ["enrolled", "claimed", "claim_expiry_set"]
    end
  end

  # Compiling the statement takes longer than running it. The setting is the
  # transaction's, and a test is one, so it is still there to be read.
  test "the database compiles neither read of a network's timeline", ctx do
    for query <- ["", "&node_id=#{ctx.laptop}"] do
      Repo.query!("SET LOCAL jit = on")
      assert timeline(ctx, ctx.home, query) != []
      assert %Postgrex.Result{rows: [["off"]]} = Repo.query!("SHOW jit")
    end
  end

  test "the feed tells every network it was in what it told before", ctx do
    names = %{ctx.home => :home, ctx.work => :work}

    fed = fn act ->
      %{"cursor" => cursor} = call!(ctx.cred, :get, "/events?after=0&limit=500", 200)
      act.()
      %{"events" => events} = call!(ctx.cred, :get, "/events?after=#{cursor}&limit=500", 200)

      # One change to a device is told to its networks in no set order.
      told =
        for %{"record_id" => id} = event <- events,
            id == ctx.laptop,
            do: {names[event["network_id"]], event["resource"]}

      Enum.sort(told)
    end

    assert fed.(fn -> dated!(ctx) end) == [home: "nodes", work: "nodes"]
    assert fed.(fn -> member(ctx, :delete, ctx.work) end) == [work: "nodes"]
    assert fed.(fn -> dated!(ctx) end) == [home: "nodes"]
    assert fed.(fn -> let_go!(ctx) end) == [home: "nodes", home: "nodes"]
  end

  test "a new label or new tags are not the end of a stay", ctx do
    call!(
      ctx.cred,
      :put,
      "/networks/#{ctx.work}/policy",
      200,
      %{policy: ~s({"tagOwners": {"tag:desk": ["*"]}})}
    )

    dated!(ctx)
    tags = "/networks/#{ctx.work}/nodes/#{ctx.laptop}/tags"
    call!(ctx.cred, :put, tags, 200, %{tags: ["tag:desk"]}, acting(ctx.person))
    dated!(ctx)
    assert Enum.any?(rest(ctx, ctx.work), &(&1["type"] == "tags_set"))
    assert told(ctx, ctx.work) == ["claim_expiry_set", "claim_expiry_set"]
  end

  # A second enrolment of the same device, made by the other network of the two.
  test "each enrolment's joining is told in its own network alone", ctx do
    other = credential!()
    theirs = network!(other)
    place_gateway!(other, theirs)
    person = member!(other, theirs)
    attrs = %{name: "work laptop", user_id: person}
    actor = Actor.system(:test, network_id: theirs)
    {:ok, _node} = Nodes.claim(actor, Repo.get!(Node, ctx.laptop), attrs)
    let_go!(ctx)

    path = "/networks/#{ctx.work}/members/#{ctx.person}/enrollments"
    %{"enrollment" => material} = call!(ctx.cred, :post, path, 201, %{label: "laptop"})
    proof = %{enrollment_id: material["enrollment_id"], nonce: material["nonce"]}
    {:ok, _joined} = EnrollmentFlow.attach(Repo.get!(Node, ctx.laptop), proof)
    placed!(ctx)

    assert told(ctx, ctx.home) == ~w(enrolled claimed revoked)
    assert told(ctx, ctx.work) == ~w(revoked claimed)
  end

  test "of the instant of its joining, only the joining is told before its place", ctx do
    dated!(ctx)
    %NodeClaim{claimed_at: at} = Repo.get_by!(NodeClaim, node_id: ctx.laptop)
    dated = from(e in NodeEvent, where: e.node_id == ^ctx.laptop and e.kind == "claim_expiry_set")
    Repo.query!("SET LOCAL session_replication_role = replica")
    {1, _rows} = Repo.update_all(dated, set: [occurred_at: at])
    Repo.query!("SET LOCAL session_replication_role = origin")
    rewritten!(ctx, "granted", ctx.home, set: [occurred_at: DateTime.add(at, 1, :microsecond)])
    assert told(ctx, ctx.home) == ["enrolled", "claimed"]
  end

  # The networks' places end in the order of their ids. The one the device is in
  # by a link is the later here, so its place ends with the provider's.
  test "the end is told where the device was by a link from an older network", ctx do
    club = network!(ctx.cred)
    place_gateway!(ctx.cred, club)
    slug = Repo.get!(Network, club).slug
    links = "/networks/#{ctx.home}/links"
    %{"token" => token} = call!(ctx.cred, :post, links, 201, %{consumer_slug: slug})
    call!(ctx.cred, :post, "/networks/#{club}/links/accept", 200, %{token: token})
    policy = ~s({"exports": [{"to": "#{slug}", "dst": ["*"], "ip": ["*"]}]})
    call!(ctx.cred, :put, "/networks/#{ctx.home}/policy", 200, %{policy: policy})
    assert %NodeGrant{status: :active, link_id: <<_::binary>>} = place_of(ctx, club)
    let_go!(ctx)
    an_hour_ago = DateTime.add(DateTime.utc_now(), -3600)
    rewritten!(ctx, "deactivated", club, set: [occurred_at: an_hour_ago])
    assert told(ctx, club) == ["revoked"]
  end

  test "a page is full of what is told, however much came after it left", ctx do
    dated!(ctx)
    member(ctx, :delete, ctx.work)

    for filter <- ["", "&node_id=#{ctx.laptop}"] do
      whole = timeline(ctx, ctx.work, filter)
      size = 1 + Enum.find_index(whole, &(&1["type"] == "claim_expiry_set"))
      for _ <- 1..size, do: dated!(ctx)
      path = "/networks/#{ctx.work}/timeline?limit=#{size}" <> filter
      assert call!(ctx.cred, :get, path, 200)["events"] == Enum.take(whole, size)
    end
  end
end
