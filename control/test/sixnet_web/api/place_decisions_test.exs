defmodule SixnetWeb.Api.PlaceDecisionsTest do
  @moduledoc """
  What a network's timeline tells of the decisions made about people's devices
  there: who let one in, who took one out, and who had the network ask for
  approval or stop. Of each that gave or ended a place, or changed the setting,
  once.
  """

  use SixnetWeb.ConnCase, async: true

  import Ecto.Query
  import Sixnet.OrgLinkFixtures, only: [linked!: 0, tag!: 2, export!: 1]
  import SixnetWeb.ApiHelpers

  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaim
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.PlaceDecision
  alias Sixnet.Overlay.UserGrants
  alias Sixnet.Repo

  # A World rendered with no login origin says so.
  @moduletag :capture_log

  # A person in two networks with their laptop, and an owner who decides.
  setup tags do
    if tags[:by_a_link], do: linked!(), else: in_two_networks()
  end

  defp in_two_networks do
    platform!()
    cred = credential!()
    [home, work] = [network!(cred), network!(cred)]
    for network <- [home, work], do: place_gateway!(cred, network)
    ctx = %{cred: cred, home: home, work: work, owner: member!(cred, home)}
    person = member!(cred, home)
    call!(cred, :put, "/networks/#{work}/members/#{person}", 200)
    path = "/networks/#{home}/members/#{person}/enrollments"
    %{"enrollment" => material} = call!(cred, :post, path, 201, %{label: "laptop"})
    laptop = register!(material).id

    ctx =
      Map.merge(ctx, %{person: person, laptop: laptop, enrollment: material["enrollment_id"]})

    placed!(ctx)
    ctx
  end

  # The places that the person's memberships give and end.
  defp placed!(ctx), do: assert({:ok, _done} = UserGrants.reconcile(ctx.person))

  defp as_owner(ctx), do: Map.put(acting(ctx.owner), "x-sixnet-actor-display", "Owner")

  defp place(ctx, verb, status \\ 200, body \\ %{}) do
    path = "/networks/#{ctx.work}/nodes/#{ctx.laptop}/place"
    body = Map.merge(%{enrollment_id: ctx.enrollment}, body)
    answer = call!(ctx.cred, verb, path, status, body, as_owner(ctx))
    answer["status"] || answer["error"]
  end

  defp absence(ctx, verb) do
    path = "/networks/#{ctx.work}/nodes/#{ctx.laptop}/absence"
    call!(ctx.cred, verb, path, 200, %{enrollment_id: ctx.enrollment}, acting(ctx.person))
  end

  defp asks(ctx, verb, headers) do
    path = "/networks/#{ctx.work}/device-approval"
    call!(ctx.cred, verb, path, 200, %{}, headers)
  end

  defp timeline(ctx, network, query \\ ""),
    do: call!(ctx.cred, :get, "/networks/#{network}/timeline?limit=200" <> query, 200)["events"]

  # What the network is told was decided, the oldest first.
  defp decided(ctx, network, query \\ "") do
    for %{"ledger" => "place_decisions"} = event <- Enum.reverse(timeline(ctx, network, query)),
        do: event["type"]
  end

  # What the network is told of the device's place, and was decided about it.
  defp story(ctx) do
    for %{"ledger" => ledger} = event <- Enum.reverse(timeline(ctx, ctx.work)),
        ledger in ["place_decisions", "node_grant_events"],
        event["subject"]["node_id"] == ctx.laptop,
        do: event["type"]
  end

  defp row(ctx), do: Repo.get_by(NodeGrant, node_id: ctx.laptop, organization_id: ctx.work)

  describe "a device that is taken out and let in" do
    test "has both told, by whoever decided and before what came of it", ctx do
      assert story(ctx) == ["granted"]
      assert place(ctx, :delete) == "removed"
      assert place(ctx, :put) == "active"
      story = ~w(granted taken_out deactivated let_in reactivated)
      assert story(ctx) == story

      # Again, and nothing is decided.
      assert place(ctx, :put) == "active"
      assert story(ctx) == story
      assert place(ctx, :delete) == "removed"
      assert place(ctx, :delete) == "removed"
      assert story(ctx) == story ++ ~w(taken_out deactivated)

      [event | _] = Enum.filter(timeline(ctx, ctx.work), &(&1["ledger"] == "place_decisions"))
      assert event["actor"] == %{"kind" => "user", "display" => "Owner"}

      assert event["subject"] ==
               %{
                 "kind" => "node",
                 "id" => ctx.laptop,
                 "node_id" => ctx.laptop,
                 "name" => "laptop.person"
               }

      # The other network decided nothing.
      assert decided(ctx, ctx.home) == []
    end

    test "is told where its page is asked for, and the pages end where they did", ctx do
      place(ctx, :delete)
      place(ctx, :put)
      assert decided(ctx, ctx.work, "&node_id=#{ctx.laptop}") == ["taken_out", "let_in"]

      [last | _] = Enum.filter(timeline(ctx, ctx.work), &(&1["ledger"] == "place_decisions"))
      assert decided(ctx, ctx.work, "&before=#{last["at"]}") == ["taken_out"]
    end

    test "has nothing told of a call that is refused", ctx do
      assert place(ctx, :put, 409, %{enrollment_id: UUIDv7.generate()}) == "claim_changed"
      assert place(ctx, :delete, 409, %{enrollment_id: nil}) == "claim_changed"
      call!(ctx.cred, :delete, "/networks/#{ctx.work}/members/#{ctx.person}", 200)
      placed!(ctx)
      assert place(ctx, :put, 409) == "not_a_member"
      assert place(ctx, :delete, 404) == "not_found"
      refute Repo.exists?(PlaceDecision)
    end

    @tag :by_a_link
    test "is let in where it was by a link, and not taken out while it is", ctx do
      phone = node!(ctx.partner, %{user_id: ctx.ops_id})
      tag!(ctx, phone)
      export!(ctx)
      claim = Repo.get_by!(NodeClaim, node_id: phone)

      ctx =
        Map.merge(ctx, %{
          work: ctx.acme,
          laptop: phone,
          person: ctx.ops_id,
          owner: ctx.ops_id,
          enrollment: claim.enrollment_id
        })

      assert %NodeGrant{status: :active, link_id: <<_::binary>>} = row(ctx)
      assert place(ctx, :delete, 409) == "link_place"
      call!(ctx.cred, :put, "/networks/#{ctx.work}/members/#{ctx.person}", 200)
      assert %NodeGrant{link_id: <<_::binary>>} = row(ctx)
      refute Repo.exists?(PlaceDecision)

      assert place(ctx, :put) == "active"
      assert %NodeGrant{status: :active, link_id: nil} = row(ctx)
      assert decided(ctx, ctx.work) == ["let_in"]
    end
  end

  describe "a device its person keeps out" do
    test "has the timeline and the feed that it would have had with nothing decided", ctx do
      # One that was in, one that was taken out meanwhile, and one that has never
      # had a place there.
      club = network!(ctx.cred)
      place_gateway!(ctx.cred, club)
      call!(ctx.cred, :put, "/networks/#{club}/members/#{ctx.person}", 200)

      for network <- [ctx.work, club] do
        ctx = %{ctx | work: network}
        absence(ctx, :put)
        before = told(ctx)

        # Each decision, and each again.
        for {verb, answer} <- [put: "absent", delete: "removed", put: "absent"], _twice <- 1..2 do
          assert place(ctx, verb) == answer
          assert told(ctx) == before
        end
      end

      assert row(%{ctx | work: club}) == nil
      refute Repo.exists?(PlaceDecision)
    end

    test "has who let it in told once its person lets it back", ctx do
      absence(ctx, :put)
      before = story(ctx)
      assert before == ~w(granted deactivated)
      place(ctx, :delete)
      place(ctx, :put)
      absence(ctx, :delete)
      placed!(ctx)
      assert story(ctx) == before ++ ~w(let_in reactivated)
      assert by_the_owner?(ctx)

      # The first place it is given in a network is told in the same way.
      club = network!(ctx.cred)
      place_gateway!(ctx.cred, club)
      ctx = %{ctx | work: club}
      call!(ctx.cred, :put, "/networks/#{club}/members/#{ctx.person}", 200)
      absence(ctx, :put)
      assert place(ctx, :put) == "absent"
      absence(ctx, :delete)
      placed!(ctx)
      assert story(ctx) == ~w(let_in granted)
      assert by_the_owner?(ctx)
    end

    test "is told of afterwards as one that was let in then", ctx do
      [kept, another] =
        for kept? <- [true, false] do
          club = network!(ctx.cred)
          place_gateway!(ctx.cred, club)
          ctx = %{ctx | work: club}
          asks(ctx, :put, %{})
          call!(ctx.cred, :put, "/networks/#{club}/members/#{ctx.person}", 200)
          placed!(ctx)
          if kept?, do: absence(ctx, :put)
          place(ctx, :put)
          if kept?, do: absence(ctx, :delete)
          placed!(ctx)

          for event <- timeline(ctx, club, "&node_id=#{ctx.laptop}"),
              do: {event["ledger"], event["type"], event["actor"]}
        end

      assert kept == another
      assert {"place_decisions", "let_in", %{"display" => "Owner", "kind" => "user"}} in kept
    end

    test "has it told once that it was let in, though it was again before it had its place",
         ctx do
      absence(ctx, :put)
      before = story(ctx)
      place(ctx, :delete)
      assert place(ctx, :put) == "absent"
      absence(ctx, :delete)
      assert story(ctx) == before
      assert place(ctx, :put) == "active"
      placed!(ctx)
      assert story(ctx) == before ++ ~w(let_in reactivated)
    end

    test "is out once its person lets it back, where it was taken out", ctx do
      absence(ctx, :put)
      before = story(ctx)
      place(ctx, :delete)
      absence(ctx, :delete)
      placed!(ctx)
      assert story(ctx) == before
      assert %NodeGrant{status: :inactive} = row(ctx)

      # It has no place to end. Let in, it is given one.
      assert place(ctx, :delete) == "removed"
      assert story(ctx) == before
      assert place(ctx, :put) == "active"
      assert story(ctx) == before ++ ~w(let_in reactivated)
    end
  end

  # What the network's owner can read of what happened, whole and of the device
  # alone, as one who may change something and as one who only reads.
  defp told(ctx) do
    timelines =
      for role <- ["manage", "read"], filter <- ["", "&node_id=#{ctx.laptop}"] do
        path = "/networks/#{ctx.work}/timeline?limit=200" <> filter
        call(ctx.cred, :get, path, %{}, Map.put(as_owner(ctx), "x-sixnet-actor-role", role))
      end

    assert [{200, _whole}, {status, _of_it}, {200, _}, {status, _}] =
             Enum.map(timelines, &answered/1)

    {Enum.map(timelines, &answered/1), call!(ctx.cred, :get, "/events?after=0&limit=500", 200)}
  end

  defp answered(conn), do: {conn.status, Jason.decode!(conn.resp_body)}

  # The last place it was given, in the name of whoever let it in.
  defp by_the_owner?(ctx) do
    events = timeline(ctx, ctx.work, "&node_id=#{ctx.laptop}")
    given = Enum.find(events, &(&1["ledger"] == "node_grant_events"))
    given["actor"] == %{"kind" => "user", "display" => "Owner"}
  end

  describe "a network that asks for approval" do
    test "has who turned that on and off told, once each", ctx do
      for _twice <- 1..2, do: asks(ctx, :put, as_owner(ctx))
      for _twice <- 1..2, do: asks(ctx, :delete, %{})
      assert decided(ctx, ctx.work) == ["approval_on", "approval_off"]
      assert decided(ctx, ctx.home) == []

      [off, on] = Enum.filter(timeline(ctx, ctx.work), &(&1["ledger"] == "place_decisions"))
      assert on["actor"] == %{"kind" => "user", "display" => "Owner"}
      assert %{"kind" => "tenant"} = off["actor"]

      for event <- [on, off] do
        assert %{"kind" => "organization", "node_id" => nil, "name" => "Network"} =
                 event["subject"]

        assert event["subject"]["id"] == ctx.work
      end

      # It is of no device.
      assert decided(ctx, ctx.work, "&node_id=#{ctx.laptop}") == []
    end

    test "has a device's being let in told, and not where the setting did it", ctx do
      asks(ctx, :put, as_owner(ctx))
      call!(ctx.cred, :delete, "/networks/#{ctx.work}/members/#{ctx.person}", 200)
      placed!(ctx)
      call!(ctx.cred, :put, "/networks/#{ctx.work}/members/#{ctx.person}", 200)
      placed!(ctx)
      assert %NodeGrant{status: :inactive} = row(ctx)

      asks(ctx, :delete, as_owner(ctx))
      placed!(ctx)
      assert %NodeGrant{status: :active} = row(ctx)
      assert decided(ctx, ctx.work) == ["approval_on", "approval_off"]
    end

    test "names a device that is given its first place there", ctx do
      club = network!(ctx.cred)
      place_gateway!(ctx.cred, club)
      ctx = %{ctx | work: club}
      asks(ctx, :put, %{})
      call!(ctx.cred, :put, "/networks/#{club}/members/#{ctx.person}", 200)
      placed!(ctx)
      assert row(ctx) == nil
      assert place(ctx, :put) == "active"

      assert [%{"type" => "let_in", "subject" => %{"name" => "laptop.person"}}, _asks] =
               Enum.filter(timeline(ctx, club), &(&1["ledger"] == "place_decisions"))
    end
  end

  test "is told by the timeline alone: the feed has nothing for it", ctx do
    fed = fn act ->
      %{"cursor" => cursor} = call!(ctx.cred, :get, "/events?after=0&limit=500", 200)
      act.()
      call!(ctx.cred, :get, "/events?after=#{cursor}&limit=500", 200)["events"]
    end

    # Of a place it has the end and the return, and of the setting nothing.
    fed_of_places = fed.(fn -> for verb <- [:delete, :put], do: place(ctx, verb) end)
    resources = Enum.uniq(for event <- fed_of_places, do: event["resource"])
    assert Enum.sort(resources) == ["nodes", "reach"]
    assert fed.(fn -> for verb <- [:put, :delete], do: asks(ctx, verb, %{}) end) == []
    assert length(decided(ctx, ctx.work)) == 4
  end

  test "is of a device or of the network, and is never changed", ctx do
    place(ctx, :delete)
    [decision] = Repo.all(PlaceDecision)

    for change <- [
          fn -> Repo.delete!(decision) end,
          fn -> Repo.update_all(PlaceDecision, set: [kind: "let_in"]) end
        ] do
      assert_raise Postgrex.Error, ~r/place_decisions is append-only/, fn ->
        Repo.transaction(change)
      end
    end

    of_none = %{node_id: nil, claim_id: nil}

    for wrong <- [of_none, %{claim_id: nil}, %{kind: "approval_on"}, %{kind: "another"}] do
      row = decision |> struct!(wrong) |> struct!(id: UUIDv7.generate())
      row = Ecto.put_meta(row, state: :built)
      assert_raise Ecto.ConstraintError, ~r/place_decisions_kind/, fn -> Repo.insert!(row) end
    end

    # It goes with the device and the network it is of.
    Repo.delete_all(from(n in Node, where: n.id == ^ctx.laptop))
    refute Repo.exists?(PlaceDecision)
  end

  test "are told by the page, the later first, also of one instant", ctx do
    for verb <- [:delete, :put, :delete], do: place(ctx, verb)
    whole = timeline(ctx, ctx.work)
    of_theirs = &(&1["ledger"] == "place_decisions")
    assert ["taken_out", "let_in", "taken_out"] = for(e <- whole, of_theirs.(e), do: e["type"])

    for filter <- ["", "&node_id=#{ctx.laptop}"] do
      all = timeline(ctx, ctx.work, filter)

      for size <- 1..length(whole) do
        path = "/networks/#{ctx.work}/timeline?limit=#{size}" <> filter
        assert call!(ctx.cred, :get, path, 200)["events"] == Enum.take(all, size)
      end
    end

    # The two are told in the order they were written in, whatever their clock.
    now = DateTime.utc_now()
    Repo.query!("SET LOCAL session_replication_role = replica")
    {3, _rows} = Repo.update_all(PlaceDecision, set: [occurred_at: now])
    Repo.query!("SET LOCAL session_replication_role = origin")
    written = Repo.all(from(d in PlaceDecision, order_by: [desc: d.id], select: d.id))
    assert written == for(e <- timeline(ctx, ctx.work), of_theirs.(e), do: e["event_id"])
  end
end
