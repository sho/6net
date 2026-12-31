defmodule SixnetWeb.Api.PlaceStandingTest do
  @moduledoc """
  What a network decides about a device while its person keeps it out, by
  `PUT` and `DELETE /networks/:network_id/nodes/:node_id/place`, and what the
  device has once its person ends that.

  Each history is had by two people's devices. One is kept out for a part of it,
  and the other, its twin, never is. The two are to have the same answers and, in
  the end, the same place.
  """

  # Not async: a test here is long, and one that makes a network holds the lock on
  # prefixes until it ends, which every other test that makes one waits for.
  use SixnetWeb.ConnCase, async: false
  use Oban.Testing, repo: Sixnet.Repo

  import Ecto.Query
  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.Ledger
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.GrantWorker
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeGrantEvent
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.Nodes
  alias Sixnet.Overlay.OrgLinks
  alias Sixnet.Overlay.PlaceAbsence
  alias Sixnet.Overlay.PlaceStanding
  alias Sixnet.Overlay.UserGrants
  alias Sixnet.Overlay.UserGrantWorker
  alias Sixnet.Repo
  alias Sixnet.Subjects

  # A World rendered with no login origin says so.
  @moduletag :capture_log

  # Every order of at most two calls, a call sent again among them.
  @calls [
    [],
    [:put],
    [:delete],
    [:put, :put],
    [:delete, :delete],
    [:put, :delete],
    [:delete, :put]
  ]

  setup do
    platform!()
    cred = credential!()
    home = network!(cred)
    place_gateway!(cred, home)
    owner = member!(cred, home)
    ctx = %{cred: cred, home: home, owner: owner}
    ctx = Map.merge(ctx, %{kept: device!(ctx), twin: device!(ctx)})
    settle(ctx, [home])
    ctx
  end

  defp device!(%{cred: cred, home: home}) do
    person = member!(cred, home)
    path = "/networks/#{home}/members/#{person}/enrollments"
    %{"enrollment" => material} = call!(cred, :post, path, 201, %{label: "laptop"})
    %{person: person, node: register!(material).id, enrollment: material["enrollment_id"]}
  end

  # As an owner of the network asks, and what is answered: the status, or the word
  # of the refusal.
  defp decide(ctx, device, verb, network) do
    path = "/networks/#{network}/nodes/#{device.node}/place"
    body = %{enrollment_id: device.enrollment}

    ctx.cred
    |> call(verb, path, body, Map.put(acting(ctx.owner), "x-sixnet-actor-display", "Owner"))
    |> then(&{&1.status, Jason.decode!(&1.resp_body)})
    |> case do
      {200, %{"network_id" => ^network, "node_id" => id, "status" => status} = answer} ->
        assert {id, map_size(answer)} == {device.node, 3}
        status

      {status, %{"error" => error}} ->
        {status, error}
    end
  end

  # The same call about both. One that is refused changes nothing.
  defp both(ctx, verb, network) do
    before = held(ctx, network)
    answer = decide(ctx, ctx.kept, verb, network)
    if is_tuple(answer), do: assert(held(ctx, network) == before)

    twins = decide(ctx, ctx.twin, verb, network)

    assert answer ==
             if(twins == "active" and Repo.exists?(PlaceAbsence), do: "absent", else: twins)

    answer
  end

  defp held(%{kept: %{node: node}}, network) do
    {Repo.all(PlaceStanding), row(node, network),
     Repo.aggregate(
       from(e in NodeGrantEvent, where: e.organization_id == ^network),
       :count
     )}
  end

  defp absence(ctx, verb, network, device \\ nil) do
    device = device || ctx.kept
    path = "/networks/#{network}/nodes/#{device.node}/absence"
    call!(ctx.cred, verb, path, 200, %{enrollment_id: device.enrollment}, acting(device.person))
  end

  defp members(ctx, verb, network) do
    for %{person: person} <- [ctx.kept, ctx.twin],
        do: assert(member(ctx, verb, network, person).status in [200, 404])
  end

  # 404 is the end of a membership that is not there.
  defp member(ctx, verb, network, person),
    do: call(ctx.cred, verb, "/networks/#{network}/members/#{person}")

  defp asks(ctx, verb, network),
    do: call!(ctx.cred, verb, "/networks/#{network}/device-approval", 200)

  defp club!(ctx) do
    club = network!(ctx.cred)
    place_gateway!(ctx.cred, club)
    club
  end

  defp row(node, network), do: Repo.get_by(NodeGrant, node_id: node, organization_id: network)

  # Everything that gives a device a place, asked for at once.
  defp settle(ctx, networks) do
    for %{person: person, node: node} <- [ctx.kept, ctx.twin] do
      assert :ok = perform_job(UserGrantWorker, %{user_id: person})

      for network <- networks do
        args = %{
          node_id: node,
          organization_id: network,
          registered_event_id: UUIDv7.generate()
        }

        assert :ok = perform_job(GrantWorker, args)
      end
    end

    OrgLinks.sweep(Actor.system(:link_sweep))
  end

  # `:in`, `:removed`, `:waits`, or `:out` for none of these, as the network's own
  # lists have it.
  defp has(ctx, %{node: node} = device, network) do
    on =
      for {list, state} <- [{"nodes", :in}, {"removed", :removed}, {"waiting", :waits}],
          %{^list => devices} = call!(ctx.cred, :get, "/networks/#{network}/#{list}", 200),
          Enum.any?(devices, &(&1["node_id"] == node)),
          do: state

    assert length(on) <= 1
    assert :removed in on == taken_out?(device, network)
    List.first(on, :out)
  end

  # What decides whether anything gives it a place, of a member's device that has
  # none of its own.
  defp taken_out?(%{node: node, person: person}, network) do
    place = row(node, network)

    Subjects.live_membership(network, person) != nil and
      not match?(%NodeGrant{status: :active, link_id: nil}, place) and
      UserGrants.taken_out?(node, network, place)
  end

  defp same!(ctx, network) do
    has = has(ctx, ctx.kept, network)
    assert has == has(ctx, ctx.twin, network)
    has
  end

  # Brings both to a state, the one of them kept out, and has the network decide
  # each way. `ends` is what they have for no call, a `PUT` last and a `DELETE`
  # last, once the absence is over, or for the very calls where that is not enough.
  defp histories(ctx, state, answers, ends) do
    for calls <- @calls do
      club = club!(ctx)
      state.(club)
      refute row(ctx.kept.node, club) |> active?()

      for verb <- calls, do: assert(both(ctx, verb, club) in answers[verb])
      refute row(ctx.kept.node, club) |> active?()

      # What the network has taken out it is told, and not that one is kept out.
      assert has(ctx, ctx.kept, club) == :removed == (has(ctx, ctx.twin, club) == :removed)

      absence(ctx, :delete, club)
      settle(ctx, [club])

      assert same!(ctx, club) == (ends[calls] || ends[List.last(calls)]),
             "after #{inspect(calls)}"

      # A place that is there has no standing beside it.
      if active?(row(ctx.kept.node, club)),
        do: assert(PlaceStanding.get(ctx.kept.node, club) == nil)

      # And on from there: they leave and come back, and the network stops asking.
      members(ctx, :delete, club)
      members(ctx, :put, club)
      settle(ctx, [club])
      same!(ctx, club)
      asks(ctx, :delete, club)
      settle(ctx, [club])
      same!(ctx, club)
    end
  end

  defp active?(place), do: match?(%NodeGrant{status: :active}, place)

  describe "a device that is kept out, and its twin" do
    test "where they were in", ctx do
      state = fn club ->
        members(ctx, :put, club)
        settle(ctx, [club])
        absence(ctx, :put, club)
      end

      answers = [put: ["absent"], delete: ["removed"]]
      histories(ctx, state, answers, %{nil => :in, put: :in, delete: :removed})
    end

    test "where they were in and the network asks since", ctx do
      state = fn club ->
        members(ctx, :put, club)
        settle(ctx, [club])
        asks(ctx, :put, club)
        absence(ctx, :put, club)
      end

      answers = [put: ["absent"], delete: ["removed"]]
      histories(ctx, state, answers, %{nil => :in, put: :in, delete: :removed})
    end

    test "where they never had a place", ctx do
      state = fn club ->
        absence(ctx, :put, club)
        members(ctx, :put, club)
        settle(ctx, [club])
        assert row(ctx.kept.node, club) == nil
      end

      answers = [put: ["absent"], delete: ["removed"]]
      histories(ctx, state, answers, %{nil => :in, put: :in, delete: :removed})
    end

    test "where the network has taken them out before", ctx do
      state = fn club ->
        members(ctx, :put, club)
        settle(ctx, [club])
        assert "removed" = decide(ctx, ctx.kept, :delete, club)
        assert "removed" = decide(ctx, ctx.twin, :delete, club)
        absence(ctx, :put, club)
      end

      answers = [put: ["absent"], delete: ["removed"]]
      histories(ctx, state, answers, %{nil => :removed, put: :in, delete: :removed})
    end

    test "where the network asks and never let them in", ctx do
      state = fn club ->
        asks(ctx, :put, club)
        absence(ctx, :put, club)
        members(ctx, :put, club)
        settle(ctx, [club])
      end

      answers = [put: ["absent"], delete: ["removed", {404, "not_found"}]]
      ends = %{[:put, :delete] => :removed, nil => :waits, put: :in, delete: :waits}
      histories(ctx, state, answers, ends)
    end

    test "where the network asks and they left and came back", ctx do
      state = fn club ->
        members(ctx, :put, club)
        settle(ctx, [club])
        asks(ctx, :put, club)
        absence(ctx, :put, club)
        members(ctx, :delete, club)
        members(ctx, :put, club)
        settle(ctx, [club])
      end

      answers = [put: ["absent"], delete: ["removed", {404, "not_found"}]]
      ends = %{[:put, :delete] => :removed, nil => :waits, put: :in, delete: :waits}
      histories(ctx, state, answers, ends)
    end

    test "where they have never been members", ctx do
      state = &absence(ctx, :put, &1)
      answers = [put: [{409, "not_a_member"}], delete: [{404, "not_found"}]]
      histories(ctx, state, answers, %{nil => :out, put: :out, delete: :out})
    end

    test "where they were in and have left", ctx do
      state = fn club ->
        members(ctx, :put, club)
        settle(ctx, [club])
        absence(ctx, :put, club)
        members(ctx, :delete, club)
      end

      answers = [put: [{409, "not_a_member"}], delete: [{404, "not_found"}]]
      histories(ctx, state, answers, %{nil => :out, put: :out, delete: :out})
    end

    # That stands for as long as the claim does.
    test "where the network took them out and they have left", ctx do
      state = fn club ->
        members(ctx, :put, club)
        settle(ctx, [club])
        absence(ctx, :put, club)
        assert "removed" = both(ctx, :delete, club)
        members(ctx, :delete, club)
      end

      answers = [put: [{409, "not_a_member"}], delete: ["removed"]]
      histories(ctx, state, answers, %{nil => :out, put: :out, delete: :out})
    end
  end

  test "a removal of before the absence does not come back when the person does", ctx do
    club = club!(ctx)
    members(ctx, :put, club)
    settle(ctx, [club])
    for device <- [ctx.kept, ctx.twin], do: decide(ctx, device, :delete, club)
    absence(ctx, :put, club)
    assert "absent" = both(ctx, :put, club)
    members(ctx, :delete, club)
    assert PlaceStanding.of(ctx.kept.node, club) == :left

    members(ctx, :put, club)
    settle(ctx, [club])
    absence(ctx, :delete, club)
    settle(ctx, [club])
    assert same!(ctx, club) == :in
  end

  test "what the network asks meanwhile holds for both", ctx do
    club = club!(ctx)
    asks(ctx, :put, club)
    absence(ctx, :put, club)
    members(ctx, :put, club)
    settle(ctx, [club])

    # It stops, and asks again before anything ran: they wait as before.
    Repo.delete_all(Oban.Job)
    for verb <- [:delete, :put], do: asks(ctx, verb, club)
    assert Enum.sort(queued()) == Enum.sort([ctx.kept.person, ctx.twin.person])
    settle(ctx, [club])
    assert PlaceStanding.of(ctx.kept.node, club) == nil

    # Where a run came between, both are in, and stay so.
    asks(ctx, :delete, club)
    settle(ctx, [club])
    asks(ctx, :put, club)
    absence(ctx, :delete, club)
    settle(ctx, [club])
    assert same!(ctx, club) == :in
  end

  test "no address is spent on a decision about a device with no place", ctx do
    club = club!(ctx)
    absence(ctx, :put, club)
    members(ctx, :put, club)
    settle(ctx, [club])
    for verb <- [:put, :delete, :put, :delete], do: decide(ctx, ctx.kept, verb, club)
    assert row(ctx.kept.node, club) == nil
    absence(ctx, :delete, club)
    settle(ctx, [club])
    assert row(ctx.kept.node, club) == nil
    assert has(ctx, ctx.kept, club) == :removed
  end

  test "between the absence and the place it is the network's to decide", ctx do
    in_and_kept_out = fn ->
      club = club!(ctx)
      members(ctx, :put, club)
      settle(ctx, [club])
      asks(ctx, :put, club)
      absence(ctx, :put, club)
      club
    end

    # Let back, with no run yet: it does not wait, and can be taken out.
    club = in_and_kept_out.()
    absence(ctx, :delete, club)
    assert has(ctx, ctx.kept, club) == :out
    assert "removed" = both(ctx, :delete, club)
    settle(ctx, [club])
    assert same!(ctx, club) == :removed

    club = in_and_kept_out.()
    absence(ctx, :delete, club)
    assert "active" = both(ctx, :put, club)
    assert same!(ctx, club) == :in

    # A closed network makes no place for as long as it is closed.
    for {verb, ends} <- [{nil, :in}, {:delete, :removed}] do
      club = in_and_kept_out.()
      call!(ctx.cred, :put, "/networks/#{club}/closure", 200)
      absence(ctx, :delete, club)
      settle(ctx, [])
      assert PlaceStanding.of(ctx.kept.node, club) == :in
      if verb, do: assert("removed" = both(ctx, verb, club))
      assert {409, "network_closed"} = both(ctx, :put, club)
      call!(ctx.cred, :delete, "/networks/#{club}/closure", 200)
      settle(ctx, [club])
      assert same!(ctx, club) == ends
    end
  end

  test "a network with its gateway away makes no place, and can take the device out", ctx do
    for {verb, ends} <- [{nil, :in}, {:delete, :removed}] do
      club = club!(ctx)
      members(ctx, :put, club)
      settle(ctx, [club])
      absence(ctx, :put, club)
      absence(ctx, :delete, club)

      %{id: gateway} =
        Repo.one!(
          from(g in NodeGrant,
            join: s in NodeService,
            on: s.node_id == g.node_id and s.organization_id == g.organization_id,
            where: g.organization_id == ^club and s.kind == :gateway,
            select: g
          )
        )

      gateway = from(g in NodeGrant, where: g.id == ^gateway)
      {1, _} = Repo.update_all(gateway, set: [status: :inactive])
      if verb, do: assert("removed" = both(ctx, verb, club))
      assert {409, "no_gateway"} = both(ctx, :put, club)

      {1, _} = Repo.update_all(gateway, set: [status: :active])
      settle(ctx, [club])
      assert same!(ctx, club) == ends
    end
  end

  test "the job a registration queued writes down the place it would have made", ctx do
    club = club!(ctx)
    absence(ctx, :put, club)
    members(ctx, :put, club)
    event = UUIDv7.generate()
    args = %{node_id: ctx.kept.node, organization_id: club, registered_event_id: event}
    assert :ok = perform_job(GrantWorker, args)
    assert PlaceStanding.of(ctx.kept.node, club) == :in
    assert row(ctx.kept.node, club) == nil

    # Not over what the network has decided since.
    assert "removed" = decide(ctx, ctx.kept, :delete, club)
    assert :ok = perform_job(GrantWorker, args)
    assert PlaceStanding.of(ctx.kept.node, club) == :removed
  end

  test "a place decided meanwhile is made in the name of whoever decided", ctx do
    told = fn club, type ->
      %{"events" => events} =
        call!(ctx.cred, :get, "/networks/#{club}/timeline?node_id=#{ctx.kept.node}", 200)

      for %{"type" => ^type} = event <- events, do: event["actor"]
    end

    owner = %{"kind" => "user", "display" => "Owner"}

    # Never in before, and taken out before.
    club = club!(ctx)
    asks(ctx, :put, club)
    absence(ctx, :put, club)
    members(ctx, :put, club)
    assert "absent" = decide(ctx, ctx.kept, :put, club)
    # A run beside it leaves who decided.
    settle(ctx, [club])
    assert row(ctx.kept.node, club) == nil
    absence(ctx, :delete, club)
    settle(ctx, [club])
    assert [^owner] = Enum.uniq(told.(club, "granted"))

    decide(ctx, ctx.kept, :delete, club)
    absence(ctx, :put, club)
    decide(ctx, ctx.kept, :put, club)
    %PlaceStanding{decided_at: at} = PlaceStanding.get(ctx.kept.node, club)
    absence(ctx, :delete, club)
    settle(ctx, [club])
    assert told.(club, "reactivated") == [owner]

    %NodeGrant{id: id} = row(ctx.kept.node, club)
    last = from(e in NodeGrantEvent, where: e.node_grant_id == ^id, order_by: [desc: e.seq])
    event = last |> limit(1) |> Repo.one!()
    assert {event.kind, event.actor_subject_id} == {"reactivated", ctx.owner}
    assert event.payload == %{"decided_at" => DateTime.to_iso8601(at)}

    # Where nobody decided, it is nobody's: the membership's, as ever.
    absence(ctx, :put, club)
    assert %PlaceStanding{standing: :in, decided_by: nil} = PlaceStanding.get(ctx.kept.node, club)
    absence(ctx, :delete, club)
    settle(ctx, [club])
    assert [%{"kind" => "system"}, ^owner] = told.(club, "reactivated")
  end

  test "the run that the end of an absence queues is enough to give the place back", ctx do
    club = club!(ctx)
    members(ctx, :put, club)
    settle(ctx, [club])
    assert "removed" = decide(ctx, ctx.kept, :delete, club)
    absence(ctx, :put, club)
    assert "absent" = decide(ctx, ctx.kept, :put, club)
    Repo.delete_all(Oban.Job)
    absence(ctx, :delete, club)

    # The place itself still says that it was taken out, and no other job asks.
    assert queued() == [ctx.kept.person]
    assert :ok = perform_job(UserGrantWorker, %{user_id: ctx.kept.person})
    assert active?(row(ctx.kept.node, club))
  end

  test "a run while the gateway is away leaves a member's standing as it is", ctx do
    club = club!(ctx)
    members(ctx, :put, club)
    settle(ctx, [club])
    asks(ctx, :put, club)
    absence(ctx, :put, club)

    gateway =
      from(g in NodeGrant,
        join: s in NodeService,
        on: s.node_id == g.node_id and s.organization_id == g.organization_id,
        where: g.organization_id == ^club and s.kind == :gateway,
        select: g.id
      )

    gateway = from(g in NodeGrant, where: g.id == ^Repo.one!(gateway))
    {1, _} = Repo.update_all(gateway, set: [status: :inactive])
    assert :ok = perform_job(UserGrantWorker, %{user_id: ctx.kept.person})
    assert PlaceStanding.of(ctx.kept.node, club) == :in

    {1, _} = Repo.update_all(gateway, set: [status: :active])
    absence(ctx, :delete, club)
    settle(ctx, [club])
    assert same!(ctx, club) == :in
  end

  test "a new name for the place does not end what the network has for the device", ctx do
    club = club!(ctx)
    members(ctx, :put, club)
    settle(ctx, [club])
    absence(ctx, :put, club)
    assert "removed" = decide(ctx, ctx.kept, :delete, club)

    {:ok, _events, _place} =
      Ledger.append_now_projected(
        Repo,
        NodeGrantEvent.ledger_spec(),
        row(ctx.kept.node, club).id,
        Actor.system(:test),
        [%{kind: "relabeled", payload: %{"dns_label" => "renamed", "link_id" => nil}}],
        organization_id: club
      )

    assert PlaceStanding.of(ctx.kept.node, club) == :removed
    absence(ctx, :delete, club)
    settle(ctx, [club])
    assert has(ctx, ctx.kept, club) == :removed
  end

  describe "a standing that a place has come and gone beside" do
    # As by an instance that knows of no standings: the place changes and the row
    # stays.
    defp beside(fun) do
      rows = Repo.all(PlaceStanding)
      fun.()
      Repo.delete_all(PlaceStanding)
      fields = PlaceStanding.__schema__(:fields)
      Repo.insert_all(PlaceStanding, for(r <- rows, do: Map.take(r, fields)))
    end

    setup ctx do
      club = club!(ctx)
      members(ctx, :put, club)
      settle(ctx, [club])
      absence(ctx, :put, club)
      Map.put(ctx, :club, club)
    end

    test "is written anew where it says the same", %{club: club} = ctx do
      # The place came and went, and the standing of before is there still.
      beside(fn ->
        absence(ctx, :delete, club)
        settle(ctx, [club])
        absence(ctx, :put, club)
      end)

      assert PlaceStanding.of(ctx.kept.node, club) == nil
      settle(ctx, [club])
      assert PlaceStanding.of(ctx.kept.node, club) == :in
    end

    test "does not keep a device off the list of those that wait", %{club: club} = ctx do
      absence(ctx, :delete, club)

      beside(fn ->
        settle(ctx, [club])
        for verb <- [:delete, :put], do: members(ctx, verb, club)
      end)

      asks(ctx, :put, club)
      settle(ctx, [club])
      assert [%{standing: :in}] = Repo.all(PlaceStanding)
      assert same!(ctx, club) == :waits
    end

    test "does not keep a device off the list of those taken out", %{club: club} = ctx do
      absence(ctx, :delete, club)

      beside(fn ->
        settle(ctx, [club])
        assert "removed" = decide(ctx, ctx.kept, :delete, club)
      end)

      decide(ctx, ctx.twin, :delete, club)
      asks(ctx, :put, club)
      assert [%{standing: :in}] = Repo.all(PlaceStanding)
      assert same!(ctx, club) == :removed
    end

    test "does not undo a removal", %{club: club} = ctx do
      absence(ctx, :delete, club)

      beside(fn ->
        settle(ctx, [club])
        assert "removed" = decide(ctx, ctx.kept, :delete, club)
      end)

      assert Repo.aggregate(PlaceStanding, :count) == 1
      assert PlaceStanding.get(ctx.kept.node, club) == nil
      decide(ctx, ctx.twin, :delete, club)
      settle(ctx, [club])
      assert same!(ctx, club) == :removed
      members(ctx, :delete, club)
      members(ctx, :put, club)
      settle(ctx, [club])
      assert same!(ctx, club) == :removed
      assert "active" = both(ctx, :put, club)
    end

    test "does not keep out somebody who comes back", %{club: club} = ctx do
      assert "removed" = decide(ctx, ctx.kept, :delete, club)
      absence(ctx, :delete, club)

      beside(fn ->
        assert "active" = decide(ctx, ctx.kept, :put, club)
        members(ctx, :delete, club)
      end)

      members(ctx, :put, club)
      settle(ctx, [club])
      assert same!(ctx, club) == :in
    end

    test "is written anew by the same call again", %{club: club} = ctx do
      assert "removed" = decide(ctx, ctx.kept, :delete, club)
      absences = Repo.all(PlaceAbsence)
      Repo.delete_all(PlaceAbsence)
      beside(fn -> assert "active" = decide(ctx, ctx.kept, :put, club) end)
      fields = PlaceAbsence.__schema__(:fields)

      Repo.insert_all(
        PlaceAbsence,
        for(a <- absences, do: Map.take(a, fields))
      )

      absence(ctx, :put, club)
      assert PlaceStanding.of(ctx.kept.node, club) == :in

      # With no place to end it leaves the standing as it is.
      assert "removed" = decide(ctx, ctx.kept, :delete, club)
      absence(ctx, :put, club)
      assert PlaceStanding.of(ctx.kept.node, club) == :removed
    end
  end

  test "goes with the tenant's claim, and is the one tenant's", ctx do
    club = club!(ctx)
    absence(ctx, :put, club)
    members(ctx, :put, club)
    settle(ctx, [club])
    assert "removed" = decide(ctx, ctx.kept, :delete, club)

    # The device is another tenant's too, and in a network of theirs.
    other = credential!()
    theirs = network!(other)
    place_gateway!(other, theirs)
    person = member!(other, theirs)
    claim!(ctx.kept.node, theirs, person)
    assert :ok = perform_job(UserGrantWorker, %{user_id: person})
    assert active?(row(ctx.kept.node, theirs))

    call!(ctx.cred, :delete, "/networks/#{ctx.home}/nodes/#{ctx.kept.node}", 200)
    claim!(ctx.kept.node, club, ctx.kept.person)
    assert PlaceStanding.of(ctx.kept.node, club) == nil
    assert :ok = perform_job(UserGrantWorker, %{user_id: ctx.kept.person})
    assert active?(row(ctx.kept.node, club))
    assert active?(row(ctx.kept.node, theirs))
  end

  test "asked for by a run, a device that was taken out is not let in", ctx do
    club = club!(ctx)
    absence(ctx, :put, club)
    members(ctx, :put, club)
    settle(ctx, [club])
    assert "removed" = decide(ctx, ctx.kept, :delete, club)
    absence(ctx, :delete, club)
    assert UserGrants.taken_out?(ctx.kept.node, club, nil)
    node = Repo.get!(Node, ctx.kept.node)
    actor = Actor.system(:test, network_id: club)
    ensure = &Grants.ensure(actor, node, Repo.get!(Network, club), &1)
    assert ensure.([]) == {:error, :obsolete}
    assert {:ok, %NodeGrant{status: :active}} = ensure.(approved: true)
    assert Repo.all(PlaceStanding) == []
  end

  defp claim!(node, network, person) do
    actor = Actor.system(:test, network_id: network)
    attrs = %{name: "laptop", user_id: person}
    node = Repo.get!(Node, node)
    {:ok, _node} = Nodes.claim(actor, node, attrs)
  end

  defp queued do
    for %{args: %{"user_id" => person}} <- all_enqueued(worker: UserGrantWorker),
        uniq: true,
        do: person
  end
end
