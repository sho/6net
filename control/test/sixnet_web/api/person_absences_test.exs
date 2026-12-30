defmodule SixnetWeb.Api.PersonAbsencesTest do
  @moduledoc """
  `GET /people/:person_id/absences`: what a person keeps out of the tenant's
  networks, told to that person and to nobody else.
  """

  use SixnetWeb.ConnCase, async: true

  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.Overlay.ClaimExpirySweeper
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.Nodes
  alias Sixnet.Overlay.PlaceAbsence
  alias Sixnet.Overlay.PlaceStanding
  alias Sixnet.Repo
  alias Sixnet.Subjects.Subject

  # A World rendered with no login origin says so.
  @moduletag :capture_log

  @nobody ~s({"error":"not_found"})

  setup do
    platform!()
    cred = credential!()
    [home, work] = Enum.sort(for _ <- 1..2, do: network!(cred))
    for network <- [home, work], do: place_gateway!(cred, network)
    person = member!(cred, home)
    call!(cred, :put, "/networks/#{work}/members/#{person}", 200)
    ctx = %{cred: cred, home: home, work: work, person: person}
    Map.put(ctx, :laptop, join!(ctx, person))
  end

  # A device of the person's that joined with an enrolment.
  defp join!(ctx, person) do
    path = "/networks/#{ctx.home}/members/#{person}/enrollments"
    %{"enrollment" => material} = call!(ctx.cred, :post, path, 201, %{label: "laptop"})
    %{node: register!(material).id, enrollment: material["enrollment_id"]}
  end

  defp absence(ctx, verb, network, device, person \\ nil) do
    path = "/networks/#{network}/nodes/#{device.node}/absence"
    by = acting(person || ctx.person)
    call!(ctx.cred, verb, path, 200, %{enrollment_id: device.enrollment}, by)
  end

  defp entry(network, device),
    do: %{"network_id" => network, "node_id" => device.node, "enrollment_id" => device.enrollment}

  defp asked(cred, person, headers) do
    conn = call(cred, :get, "/people/#{person}/absences", %{}, headers)
    {conn.status, conn.resp_body}
  end

  defp list(ctx, headers \\ %{}) do
    headers = Map.merge(acting(ctx.person), headers)
    call!(ctx.cred, :get, "/people/#{ctx.person}/absences", 200, %{}, headers)
  end

  describe "the person" do
    test "is told each device and network, and nothing else of them", ctx do
      %{home: home, work: work, laptop: laptop} = ctx
      assert list(ctx) == %{"absences" => []}

      # A device that no enrolment brought.
      phone = %{node: node!(home, %{user_id: ctx.person}), enrollment: nil}

      for {network, device} <- [{work, phone}, {home, phone}, {work, laptop}],
          do: absence(ctx, :put, network, device)

      [first, second] = Enum.sort_by([laptop, phone], & &1.node)
      expected = [entry(home, phone), entry(work, first), entry(work, second)]
      assert list(ctx) == %{"absences" => expected}

      absence(ctx, :delete, work, laptop)
      assert list(ctx) == %{"absences" => [entry(home, phone), entry(work, phone)]}
    end

    test "is told the same whatever the network has decided", ctx do
      %{work: work, laptop: laptop} = ctx
      absence(ctx, :put, work, laptop)
      before = list(ctx)
      path = "/networks/#{work}/nodes/#{laptop.node}/place"

      for {verb, standing} <- [put: :in, delete: :removed] do
        call!(ctx.cred, verb, path, 200, %{enrollment_id: laptop.enrollment}, acting(ctx.person))
        assert PlaceStanding.of(laptop.node, work) == standing
        assert list(ctx) == before
      end
    end

    test "is told of a closed network, and of one they are not in", ctx do
      %{cred: cred, work: work, laptop: laptop} = ctx
      club = network!(cred)
      for network <- [work, club], do: absence(ctx, :put, network, laptop)
      expected = %{"absences" => Enum.map(Enum.sort([work, club]), &entry(&1, laptop))}
      call!(cred, :delete, "/networks/#{work}/members/#{ctx.person}", 200)
      assert list(ctx) == expected
      for network <- [work, club], do: call!(cred, :put, "/networks/#{network}/closure", 200)
      assert list(ctx) == expected
    end

    test "is told of a claim that has lapsed, and of none that has ended", ctx do
      %{cred: cred, home: home, work: work, laptop: laptop} = ctx
      absence(ctx, :put, work, laptop)
      past = DateTime.utc_now() |> DateTime.add(-60) |> DateTime.to_iso8601()
      body = %{expires_at: past, shorten: true}
      call!(cred, :put, "/nodes/#{laptop.node}/claim-expiry", 200, body)
      {:ok, _swept} = ClaimExpirySweeper.sweep()

      assert %{"claim_lapsed" => true} = call!(cred, :get, "/nodes/#{laptop.node}", 200)
      assert list(ctx) == %{"absences" => [entry(work, laptop)]}

      call!(cred, :delete, "/networks/#{home}/nodes/#{laptop.node}", 200)
      assert list(ctx) == %{"absences" => []}
    end

    test "is not told of another person's, nor of what another tenant has of the device", ctx do
      %{cred: cred, home: home, work: work, laptop: laptop} = ctx
      absence(ctx, :put, work, laptop)

      # Another person's own, in the same networks.
      other = member!(cred, home)
      call!(cred, :put, "/networks/#{work}/members/#{other}", 200)
      theirs = join!(ctx, other)
      absence(ctx, :put, home, theirs, other)
      assert list(ctx) == %{"absences" => [entry(work, laptop)]}
      assert list(%{ctx | person: other}) == %{"absences" => [entry(home, theirs)]}

      # The same device, with a second tenant that has a person for it.
      stranger = credential!()
      abroad = network!(stranger)
      place_gateway!(stranger, abroad)
      twin = member!(stranger, abroad)
      actor = Actor.system(:test, network_id: abroad)
      attrs = %{name: "laptop", user_id: twin}
      {:ok, _node} = Nodes.claim(actor, Repo.get!(Node, laptop.node), attrs)
      there = %{ctx | cred: stranger, person: twin}
      held = %{laptop | enrollment: nil}
      absence(there, :put, abroad, held)
      assert list(there) == %{"absences" => [entry(abroad, held)]}
      assert list(ctx) == %{"absences" => [entry(work, laptop)]}
    end

    test "is told as an actor that reads, and by an id in any case", ctx do
      absence(ctx, :put, ctx.work, ctx.laptop)
      told = list(ctx)
      assert list(ctx, %{"x-sixnet-actor-role" => "read"}) == told
      assert list(ctx, %{"x-sixnet-actor-role" => "manage"}) == told
      upper = String.upcase(ctx.person)
      assert list(ctx, %{"x-sixnet-actor-id" => upper}) == told
      assert list(%{ctx | person: upper}) == told

      # With no kind given, an actor is a person.
      named = %{"x-sixnet-actor-id" => ctx.person}
      assert {200, _list} = asked(ctx.cred, ctx.person, named)
    end
  end

  describe "nobody else is told, nor whether there is such a person:" do
    setup ctx do
      absence(ctx, :put, ctx.work, ctx.laptop)
      other = member!(ctx.cred, ctx.home)
      %{other: other, unknown: UUIDv7.generate()}
    end

    test "another person of the tenant's, whatever they may do", ctx do
      for role <- [%{}, %{"x-sixnet-actor-role" => "manage"}, %{"x-sixnet-actor-role" => "read"}],
          whose <- [ctx.person, ctx.unknown, "not-an-id"] do
        headers = Map.merge(acting(ctx.other), role)
        assert asked(ctx.cred, whose, headers) == {404, @nobody}
      end
    end

    test "the tenant itself, and an actor that is no person", ctx do
      for whose <- [ctx.person, ctx.unknown] do
        assert asked(ctx.cred, whose, %{}) == {404, @nobody}

        for kind <- ["system", "tenant", "agent", "User"] do
          headers = %{acting(whose) | "x-sixnet-actor-kind" => kind}
          assert asked(ctx.cred, whose, headers) == {404, @nobody}
        end
      end
    end

    test "an id that is nobody's, acting for itself", ctx do
      for whose <- [ctx.unknown, ctx.home, ctx.laptop.node, "not-an-id"],
          do: assert(asked(ctx.cred, whose, acting(whose)) == {404, @nobody})
    end

    test "another tenant, and its people", ctx do
      stranger = credential!()
      own = member!(stranger, network!(stranger))

      for whose <- [ctx.person, ctx.unknown],
          who <- [own, ctx.person, ctx.unknown],
          do: assert(asked(stranger, whose, acting(who)) == {404, @nobody})

      # Nor does the first tenant's credential read of the other's person.
      assert asked(ctx.cred, own, acting(own)) == {404, @nobody}
    end

    test "a person who has been removed", ctx do
      call!(ctx.cred, :delete, "/people/#{ctx.person}", 200)
      assert asked(ctx.cred, ctx.person, acting(ctx.person)) == {404, @nobody}
    end
  end

  test "what is read is of the tenant that is named, and of no other", ctx do
    %{person: person, work: work, laptop: laptop} = ctx
    absence(ctx, :put, work, laptop)
    %Subject{tenant_id: tenant} = Repo.get!(Subject, person)
    absent = %{network_id: work, node_id: laptop.node, enrollment_id: laptop.enrollment}
    assert PlaceAbsence.of_person(tenant, person) == [absent]
    assert PlaceAbsence.of_person(UUIDv7.generate(), person) == []
  end

  test "a role that is no role is refused, whoever is asked about", ctx do
    absence(ctx, :put, ctx.work, ctx.laptop)

    for role <- ["owner", "Read", ""], whose <- [ctx.person, UUIDv7.generate()] do
      headers = Map.put(acting(ctx.person), "x-sixnet-actor-role", role)
      assert asked(ctx.cred, whose, headers) == {422, ~s({"error":"invalid_actor_role"})}
    end
  end
end
