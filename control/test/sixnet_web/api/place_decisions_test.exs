defmodule SixnetWeb.Api.PlaceDecisionsTest do
  @moduledoc """
  What a network's timeline tells of the decisions made about people's devices
  there: who let one in, who took one out, and who had the network ask for
  approval or stop. Of each that changed something, once.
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
    test "has what the network decides told as of any other", ctx do
      absence(ctx, :put)
      before = story(ctx)
      assert before == ~w(granted deactivated)

      # It is in, and nobody decided so. Nor does this call.
      assert place(ctx, :put) == "absent"
      assert story(ctx) == before

      assert place(ctx, :delete) == "removed"
      assert place(ctx, :delete) == "removed"
      assert place(ctx, :put) == "absent"
      assert place(ctx, :put) == "absent"
      assert story(ctx) == before ++ ~w(taken_out let_in)

      # The place that comes of it later is an event of the place's alone.
      absence(ctx, :delete)
      placed!(ctx)
      assert story(ctx) == before ++ ~w(taken_out let_in reactivated)
    end

    # What the timeline has for the two is one, but for the place.
    test "has nothing told of its being kept out", ctx do
      absence(ctx, :put)
      place(ctx, :delete)
      place(ctx, :put)

      for %{"ledger" => "place_decisions"} = event <- timeline(ctx, ctx.work) do
        assert Map.keys(event) |> Enum.sort() ==
                 ~w(actor at causation_id correlation_id event_id ledger subject type)

        assert event["actor"] == %{"kind" => "user", "display" => "Owner"}
      end
    end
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

    test "names a device that has never had a place there", ctx do
      club = network!(ctx.cred)
      place_gateway!(ctx.cred, club)
      ctx = %{ctx | work: club}
      call!(ctx.cred, :put, "/networks/#{club}/members/#{ctx.person}", 200)
      absence(ctx, :put)
      assert place(ctx, :put) == "absent"
      assert row(ctx) == nil

      assert [%{"type" => "let_in", "subject" => %{"name" => "laptop.person"}}] =
               Enum.filter(timeline(ctx, club), &(&1["ledger"] == "place_decisions"))
    end
  end

  test "is told by the timeline alone: the feed has nothing for it", ctx do
    fed = fn act ->
      %{"cursor" => cursor} = call!(ctx.cred, :get, "/events?after=0&limit=500", 200)
      act.()
      call!(ctx.cred, :get, "/events?after=#{cursor}&limit=500", 200)["events"]
    end

    absence(ctx, :put)
    assert fed.(fn -> for verb <- [:delete, :put], do: place(ctx, verb) end) == []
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
end
