defmodule SixnetWeb.Api.MisnamedPlacesTest do
  @moduledoc """
  A place whose row has another name than its events give it, as
  `Sixnet.Overlay.Grants` ("The label is minted once") has it: it is given the
  name its events have, or, where another device's place shows that one, a new
  name by a `relabeled`. By `Sixnet.Release.misnamed_places/1`, and by the next
  write to the place.
  """

  use SixnetWeb.ConnCase, async: true

  import Ecto.Query
  import ExUnit.CaptureIO
  import Sixnet.OrgLinkFixtures
  import Sixnet.OverlayFixtures
  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.Ledger
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.NodeClaim
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeGrantEvent
  alias Sixnet.Overlay.OrgLinks
  alias Sixnet.Overlay.Render.Store
  alias Sixnet.Overlay.UserGrants
  alias Sixnet.Release
  alias Sixnet.Repo

  @none "0 places have another name than their events give them, in 0 networks\n"

  setup do
    ctx = linked!()
    [host] = ctx.hosts
    Map.put(ctx, :host, host)
  end

  defp actor, do: Actor.system(:test)
  defp names(opts \\ []), do: capture_io(fn -> Release.misnamed_places(opts) end)

  # The row as a writer that does not read the name in a later event leaves it.
  defp named_in_the_row!(%NodeGrant{id: id}, name) do
    assert {1, _} =
             Repo.update_all(from(g in NodeGrant, where: g.id == ^id), set: [dns_label: name])
  end

  # A person's phone, which the link brought and which is its owner's own there
  # since they joined.
  defp owned_phone!(ctx) do
    phone = node!(ctx.partner, %{user_id: ctx.ops_id})
    tag!(ctx, phone)
    by_link = grant(phone, ctx.acme).dns_label
    call!(ctx.cred, :put, "/networks/#{ctx.acme}/members/#{ctx.ops_id}", 200)
    {:ok, _counts} = UserGrants.reconcile(ctx.ops_id)
    settle()

    assert %NodeGrant{link_id: nil, status: :active} = own = grant(phone, ctx.acme)
    assert by_link == "#{own.dns_label}.#{ctx.partner_org.slug}"
    %{phone: phone, own: own, by_link: by_link}
  end

  # A machine's device in the consumer, with this name.
  defp named!(ctx, name) do
    owner = %{machine_id: machine!(ctx.cred, ctx.acme)}
    scope = Actor.system(:test, network_id: ctx.acme)
    {node, %NodeGrant{dns_label: ^name}} = granted_node_fixture(scope, owner, name: name)
    node.id
  end

  # The place's row shows `shown`, and another device has the name its events
  # give it. Answers that device.
  defp name_taken!(ctx, %NodeGrant{} = place, shown \\ "another") do
    named_in_the_row!(place, shown)
    named!(ctx, place.dns_label)
  end

  # An event on a place, written as it is given.
  defp event!(%NodeGrant{} = place, kind, payload) do
    {:ok, _events, _place} =
      Ledger.append_now_projected(
        Repo,
        NodeGrantEvent.ledger_spec(),
        place.id,
        actor(),
        [%{kind: kind, payload: payload}],
        organization_id: place.organization_id
      )
  end

  defp events(%NodeGrant{id: id}) do
    Repo.all(
      from(e in NodeGrantEvent,
        where: e.node_grant_id == ^id,
        order_by: e.seq,
        select: {e.kind, e.payload}
      )
    )
  end

  # What `fun` appends to the place's stream.
  defp appended(place, fun) do
    count = length(events(place))
    fun.()
    place |> events() |> Enum.drop(count)
  end

  defp relabeled(name, link_id \\ nil),
    do: {"relabeled", %{"dns_label" => name, "link_id" => link_id}}

  # The device's names in the consumer, as its World gives them to it.
  defp names_told(ctx, node) do
    for %{"org" => org, "label" => label} <- Store.latest_world(node).rendered["names"],
        org == ctx.acme_org.slug,
        do: label
  end

  defp allowed?(ctx, node) do
    query = URI.encode_query(%{from: ctx.ada_laptop, to: node, port: 5432})
    call!(ctx.cred, :get, "/networks/#{ctx.acme}/check?#{query}", 200)["allowed"]
  end

  describe "the command, for a place that has its events' name to itself," do
    test "lists nothing and writes nothing where every row has its events' name", ctx do
      owned_phone!(ctx)
      call!(ctx.cred, :delete, "/networks/#{ctx.partner}/links/#{ctx.link_id}", 200)

      assert names() == @none
      assert names(rewrite: true) == @none <> "rewrote 0, renamed 0, refused 0\n"
    end

    test "lists it, and writes it again from the events when told to", ctx do
      %{phone: phone, own: own, by_link: by_link} = owned_phone!(ctx)
      named_in_the_row!(own, by_link)
      before = emptied_queue()
      events = grant_events()

      listed = """
      network #{ctx.acme} (#{ctx.acme_org.slug}), tenant #{ctx.acme_org.tenant_id}
        #{by_link} (node #{phone}): #{own.dns_label} by its events
      1 places have another name than their events give them, in 1 networks
      """

      assert names() == listed
      assert grant(phone, ctx.acme).dns_label == by_link
      assert queued() == before

      assert names(rewrite: true) == listed <> "rewrote 1, renamed 0, refused 0\n"

      assert %{grant(phone, ctx.acme) | updated_at: nil} == %{own | updated_at: nil}
      assert grant_events() == events
      # The consumer has a policy, which may name it: every node there is owed.
      nodes = queued_since(before)
      assert phone in nodes
      assert ctx.ada_laptop in nodes

      settle()
      assert names_told(ctx, phone) == [own.dns_label]
      assert names() == @none
    end

    test "reads the name from the last event that has one", ctx do
      place = grant(ctx.host, ctx.acme)
      event!(place, "relabeled", %{"dns_label" => "renamed", "link_id" => ctx.link_id})
      event!(place, "reactivated", %{"link_id" => ctx.link_id})
      assert names() == @none

      named_in_the_row!(place, "another")
      assert names(rewrite: true) =~ "  another (node #{ctx.host}): renamed by its events\n"
      assert grant(ctx.host, ctx.acme).dns_label == "renamed"
    end

    test "writes an ended place's as well, and it stays ended", ctx do
      call!(ctx.cred, :delete, "/networks/#{ctx.partner}/links/#{ctx.link_id}", 200)
      assert %NodeGrant{status: :inactive} = ended = grant(ctx.host, ctx.acme)
      named_in_the_row!(ended, "another")

      assert names(rewrite: true) =~ "rewrote 1, renamed 0, refused 0"
      assert %NodeGrant{status: :inactive, dns_label: name} = grant(ctx.host, ctx.acme)
      assert name == ended.dns_label
    end

    test "gives places with each other's names each its own, with no event", ctx do
      %{own: phone} = owned_phone!(ctx)
      laptop = grant(ctx.ada_laptop, ctx.acme)
      guest = grant(ctx.host, ctx.acme)

      for ring <- [[phone, laptop], [phone, laptop, guest]] do
        for place <- ring, do: named_in_the_row!(place, "aside-#{place.host_index}")

        for {place, next} <- Enum.zip(ring, tl(ring) ++ [phone]),
            do: named_in_the_row!(place, next.dns_label)

        events = grant_events()

        assert names(rewrite: true) =~ "\nrewrote #{length(ring)}, renamed 0, refused 0\n"
        for place <- ring, do: assert(Repo.reload!(place).dns_label == place.dns_label)
        assert grant_events() == events
        assert names() == @none
      end
    end
  end

  describe "the command, for a place whose name another device has," do
    test "gives it a new one, and tells it", ctx do
      %{phone: phone, own: own, by_link: by_link} = owned_phone!(ctx)
      other = name_taken!(ctx, own, by_link)
      new = own.dns_label <> "-2"
      before = emptied_queue()

      listed = """
      network #{ctx.acme} (#{ctx.acme_org.slug}), tenant #{ctx.acme_org.tenant_id}
        #{by_link} (node #{phone}): #{own.dns_label} by its events, which node #{other} has
      1 places have another name than their events give them, in 1 networks
      """

      assert names() == listed

      assert appended(own, fn ->
               assert names(rewrite: true) ==
                        listed <>
                          "RENAMED: node #{phone} in network #{ctx.acme}: #{by_link} is now #{new}\n" <>
                          "rewrote 0, renamed 1, refused 0\n"
             end) == [relabeled(new)]

      # The same place in all but its name.
      assert %{grant(phone, ctx.acme) | updated_at: nil} ==
               %{own | updated_at: nil, dns_label: new}

      assert grant(other, ctx.acme).dns_label == own.dns_label
      assert names() == @none
      assert names(rewrite: true) == @none <> "rewrote 0, renamed 0, refused 0\n"

      assert phone in queued_since(before)
      settle()
      assert names_told(ctx, phone) == [new]
      assert names_told(ctx, other) == [own.dns_label]

      assert %{"dns_label" => ^new} =
               call!(ctx.cred, :get, "/networks/#{ctx.acme}/nodes/#{phone}", 200)

      timeline = "/networks/#{ctx.acme}/timeline?limit=200&node_id=#{phone}"
      %{"events" => told} = call!(ctx.cred, :get, timeline, 200)
      assert [_once] = Enum.filter(told, &(&1["type"] == "relabeled"))

      # And its row is what its events say.
      placed = grant(phone, ctx.acme)
      named_in_the_row!(placed, "another")

      assert {:ok, %NodeGrant{} = rebuilt} =
               Ledger.rebuild(NodeGrantEvent.ledger_spec(), own.id, organization_id: ctx.acme)

      assert %{rebuilt | updated_at: nil} == %{placed | updated_at: nil}
    end

    test "leaves an ended place ended, and an administrator's end as it was", ctx do
      ended = ended_by_hand!(ctx)
      assert UserGrants.ended_by_an_administrator?(ended)
      name_taken!(ctx, ended)

      assert appended(ended, fn -> names(rewrite: true) end) ==
               [relabeled(ended.dns_label <> "-2")]

      assert %NodeGrant{status: :inactive} = renamed = Repo.reload!(ended)
      assert UserGrants.ended_by_an_administrator?(renamed)
    end

    test "leaves an end from before the device was claimed again as it was", ctx do
      ended = ended_by_hand!(ctx)
      assert UserGrants.ended_by_an_administrator?(ended)

      claims = from(c in NodeClaim, where: c.node_id == ^ctx.ada_laptop)
      Repo.update_all(claims, set: [claimed_at: DateTime.utc_now()])
      refute UserGrants.ended_by_an_administrator?(ended)

      name_taken!(ctx, ended)
      assert names(rewrite: true) =~ "renamed 1"
      refute UserGrants.ended_by_an_administrator?(Repo.reload!(ended))
    end

    defp ended_by_hand!(ctx) do
      {:ok, ended} = Grants.deactivate(actor(), grant(ctx.ada_laptop, ctx.acme), "by hand")
      ended
    end

    test "gives a link's place one of its link's provider, and keeps the device's own for it",
         ctx do
      %{phone: phone, own: own, by_link: by_link} = owned_phone!(ctx)
      call!(ctx.cred, :delete, "/networks/#{ctx.acme}/members/#{ctx.ops_id}", 200)
      assert %NodeGrant{dns_label: ^by_link, link_id: link} = place = grant(phone, ctx.acme)
      assert link == ctx.link_id
      other = name_taken!(ctx, place)

      new = "#{own.dns_label}-2.#{ctx.partner_org.slug}"
      assert appended(place, fn -> names(rewrite: true) end) == [relabeled(new, link)]
      assert grant(phone, ctx.acme).dns_label == new
      assert grant(other, ctx.acme).dns_label == by_link

      events = grant_events()
      assert %{made: 0, ended: 0, refused: 0} = OrgLinks.sweep(Actor.system(:link_sweep))
      assert grant_events() == events

      call!(ctx.cred, :put, "/networks/#{ctx.acme}/policy", 200, %{
        policy: """
        { "grants": [ { "src": ["ada@acme.test"],
                        "dst": ["link:#{ctx.partner_org.slug}/#{own.dns_label}-2"],
                        "ip": ["tcp:5432"] } ] }
        """
      })

      assert allowed?(ctx, phone)

      # Its own name is not another's while the place is the link's, and is its
      # own again with the place.
      scope = Actor.system(:test, network_id: ctx.acme)
      owner = %{machine_id: machine!(ctx.cred, ctx.acme)}

      {_node, %NodeGrant{dns_label: next}} =
        granted_node_fixture(scope, owner, name: own.dns_label)

      assert next == own.dns_label <> "-2"

      call!(ctx.cred, :put, "/networks/#{ctx.acme}/members/#{ctx.ops_id}", 200)
      {:ok, _counts} = UserGrants.reconcile(ctx.ops_id)
      assert %NodeGrant{link_id: nil, dns_label: name} = grant(phone, ctx.acme)
      assert name == own.dns_label
    end

    test "leaves a name two places' events give with the one that was given it first", ctx do
      first = grant(ctx.ada_laptop, ctx.acme)
      second = grant(named!(ctx, "second"), ctx.acme)
      # Neither row shows it, and the later one's is the first of the two listed.
      named_in_the_row!(first, "b-name")
      event!(second, "reactivated", %{"dns_label" => first.dns_label})
      named_in_the_row!(second, "a-name")

      assert names(rewrite: true) =~ "\nrewrote 1, renamed 1, refused 0\n"
      assert Repo.reload!(first).dns_label == first.dns_label
      assert Repo.reload!(second).dns_label == first.dns_label <> "-2"
      assert names() == @none
    end

    test "leaves it with the one that was given it first, though its place is the later one",
         ctx do
      earlier = grant(ctx.ada_laptop, ctx.acme)
      later = grant(named!(ctx, "later"), ctx.acme)
      named_in_the_row!(later, "a-name")
      event!(earlier, "reactivated", %{"dns_label" => later.dns_label})
      named_in_the_row!(earlier, "b-name")
      # Its row is the last written too, so nothing but the order given puts it first.
      named_in_the_row!(later, "c-name")

      assert names(rewrite: true) =~ "\nrewrote 1, renamed 1, refused 0\n"
      assert Repo.reload!(later).dns_label == later.dns_label
      assert Repo.reload!(earlier).dns_label == later.dns_label <> "-2"
    end

    test "leaves it with the one whose row shows it, though it was given it later", ctx do
      first = grant(ctx.ada_laptop, ctx.acme)
      name_taken!(ctx, first)

      assert names(rewrite: true) =~ "\nrewrote 0, renamed 1, refused 0\n"
      assert Repo.reload!(first).dns_label == first.dns_label <> "-2"
    end
  end

  describe "a name that a `relabeled` took from a device's own place" do
    test "is the other device's own, through a link and back, whoever comes back first", ctx do
      %{own: renamed, by_link: by_link} = owned_phone!(ctx)
      name = renamed.dns_label
      named_in_the_row!(renamed, by_link)
      keeper = persons!(ctx, name)
      assert keeper.place.dns_label == name
      assert names(rewrite: true) =~ "renamed 1"

      for back <- [[keeper.person, ctx.ops_id], [ctx.ops_id, keeper.person]] do
        for person <- [ctx.ops_id, keeper.person], do: leave!(ctx, person)

        for place <- [renamed, keeper.place],
            do: assert(%NodeGrant{status: :active, link_id: "" <> _} = Repo.reload!(place))

        for person <- back, do: join!(ctx, person)
        assert %NodeGrant{link_id: nil, dns_label: ^name} = Repo.reload!(keeper.place)
        assert %NodeGrant{link_id: nil, dns_label: second} = Repo.reload!(renamed)
        assert second == name <> "-2"
      end

      assert names() == @none
    end

    test "is not its own after a second one, and only the last name it was given is", ctx do
      %{own: renamed, by_link: by_link} = owned_phone!(ctx)
      name = renamed.dns_label
      named_in_the_row!(renamed, by_link)
      first = persons!(ctx, name)
      assert names(rewrite: true) =~ "renamed 1"
      named_in_the_row!(renamed, by_link)
      second = persons!(ctx, name <> "-2")
      assert names(rewrite: true) =~ "renamed 1"
      last = name <> "-2-2"
      assert Repo.reload!(renamed).dns_label == last

      people = [ctx.ops_id, first.person, second.person]
      for person <- people, do: leave!(ctx, person)
      # The last one is kept for it while its place is the link's.
      scope = Actor.system(:test, network_id: ctx.acme)
      owner = %{machine_id: machine!(ctx.cred, ctx.acme)}
      {_node, %NodeGrant{dns_label: other}} = granted_node_fixture(scope, owner, name: last)
      assert other == last <> "-2"

      for person <- Enum.reverse(people), do: join!(ctx, person)
      assert Repo.reload!(first.place).dns_label == name
      assert Repo.reload!(second.place).dns_label == name <> "-2"
      assert Repo.reload!(renamed).dns_label == last
    end

    test "is still its own where the `relabeled` was of the link's place", ctx do
      %{own: own} = owned_phone!(ctx)
      leave!(ctx, ctx.ops_id)
      by_link = Repo.reload!(own)
      name_taken!(ctx, by_link)

      assert [{"relabeled", %{"link_id" => "" <> _}}] =
               appended(own, fn -> names(rewrite: true) end)

      other = persons!(ctx, own.dns_label)
      assert other.place.dns_label == own.dns_label <> "-2"
      join!(ctx, ctx.ops_id)
      assert %NodeGrant{link_id: nil, dns_label: name} = Repo.reload!(own)
      assert name == own.dns_label
    end

    # A person's device, exported by the partner, and there in its own right.
    defp persons!(ctx, name) do
      person = member!(ctx.cred, ctx.partner)
      scope = Actor.system(:test, network_id: ctx.partner)
      {node, _grant} = granted_node_fixture(scope, %{user_id: person}, name: name)
      join!(ctx, person)
      tag!(ctx, node.id)
      assert %NodeGrant{link_id: nil, status: :active} = place = grant(node.id, ctx.acme)
      %{person: person, place: place}
    end

    defp join!(ctx, person) do
      call!(ctx.cred, :put, "/networks/#{ctx.acme}/members/#{person}", 200)
      {:ok, _counts} = UserGrants.reconcile(person)
    end

    defp leave!(ctx, person) do
      call!(ctx.cred, :delete, "/networks/#{ctx.acme}/members/#{person}", 200)
      {:ok, _counts} = UserGrants.reconcile(person)
    end
  end

  describe "the command, where a write is refused," do
    for {refused, right} <- [{:acme, :partner}, {:partner, :acme}] do
      test "leaves that network (#{refused}) as it was, and puts the next right", ctx do
        [spoiled, beside] = places_in(ctx, unquote(refused))
        [other, _] = places_in(ctx, unquote(right))
        spoil!(spoiled)
        for place <- [beside, other], do: named_in_the_row!(place, "another")
        events = grant_events()

        said = names(rewrite: true)
        network = Map.fetch!(ctx, unquote(refused))
        slug = Map.fetch!(ctx, unquote(:"#{refused}_org")).slug

        assert said =~ "\nREFUSED: network #{network} (#{slug}): Ecto.Changeset dns_label\n"
        assert said =~ "\nrewrote 1, renamed 0, refused 2\n"
        assert Repo.reload!(spoiled).dns_label == spoiled.dns_label
        assert Repo.reload!(beside).dns_label == "another"
        assert Repo.reload!(other).dns_label == other.dns_label
        assert grant_events() == events
      end
    end

    defp places_in(ctx, network) do
      id = Map.fetch!(ctx, network)
      nodes = if network == :acme, do: [ctx.host, ctx.ada_laptop], else: [ctx.host, host!(ctx)]
      for node <- nodes, do: grant(node, id)
    end
  end

  describe "a write to a place whose name another device has gives it a new one first:" do
    test "its tags set", ctx do
      place = grant(ctx.ada_laptop, ctx.acme)
      name_taken!(ctx, place)
      new = place.dns_label <> "-2"

      set = fn -> assert {:ok, _} = Grants.set_tags(actor(), place.node_id, ctx.acme, []) end
      assert [relabeled, {"tags_set", _tags}] = appended(place, set)
      assert relabeled == relabeled(new)
      assert Repo.reload!(place).dns_label == new

      # Once.
      assert [{"tags_set", _tags}] = appended(place, set)
      assert Repo.reload!(place).dns_label == new
      assert names() == @none
    end

    test "with a name that no other place's events give", ctx do
      place = grant(ctx.ada_laptop, ctx.acme)
      third = grant(named!(ctx, place.dns_label <> "-2"), ctx.acme)
      named_in_the_row!(third, "third")
      name_taken!(ctx, place)

      assert {:ok, %NodeGrant{dns_label: name}} =
               Grants.set_tags(actor(), place.node_id, ctx.acme, [])

      assert name == place.dns_label <> "-3"
    end

    test "its person's membership ended, and begun again", ctx do
      place = grant(ctx.ada_laptop, ctx.acme)
      name_taken!(ctx, place)
      member = "/networks/#{ctx.acme}/members/#{ctx.ada_id}"
      # A member elsewhere as well, so the laptop stays theirs in between.
      call!(ctx.cred, :put, "/networks/#{ctx.partner}/members/#{ctx.ada_id}", 200)

      assert [relabeled, {"deactivated", _reason}] =
               appended(place, fn -> call!(ctx.cred, :delete, member, 200) end)

      assert relabeled == relabeled(place.dns_label <> "-2")

      # Another device has the ended place's name by the time it returns.
      ended = Repo.reload!(place)
      assert %NodeGrant{status: :inactive} = ended
      name_taken!(ctx, ended)

      assert [relabeled, {"reactivated", _}] =
               appended(place, fn ->
                 call!(ctx.cred, :put, member, 200)
                 {:ok, _counts} = UserGrants.reconcile(ctx.ada_id)
               end)

      assert relabeled == relabeled(ended.dns_label <> "-2")
      assert %NodeGrant{status: :active} = Repo.reload!(place)
    end

    test "its device let go of", ctx do
      place = grant(ctx.ada_laptop, ctx.acme)
      name_taken!(ctx, place)

      assert [relabeled, {"deactivated", _reason}] =
               appended(place, fn ->
                 call!(ctx.cred, :delete, "/nodes/#{ctx.ada_laptop}", 200)
               end)

      assert relabeled == relabeled(place.dns_label <> "-2")
    end

    test "its link revoked", ctx do
      place = grant(ctx.host, ctx.acme)
      name_taken!(ctx, place)
      [head | rest] = String.split(place.dns_label, ".")
      new = Enum.join(["#{head}-2" | rest], ".")

      assert [relabeled, {"deactivated", _reason}] =
               appended(place, fn ->
                 call!(ctx.cred, :delete, "/networks/#{ctx.partner}/links/#{ctx.link_id}", 200)
               end)

      assert relabeled == relabeled(new, ctx.link_id)
      assert %NodeGrant{status: :inactive, dns_label: ^new} = Repo.reload!(place)
    end
  end

  describe "a write adds no `relabeled`" do
    test "to a place whose row has its events' name, nor to one that has that name to itself",
         ctx do
      place = grant(ctx.ada_laptop, ctx.acme)
      set = fn -> assert {:ok, _} = Grants.set_tags(actor(), place.node_id, ctx.acme, []) end

      assert [{"tags_set", _tags}] = appended(place, set)
      named_in_the_row!(place, "another")
      assert [{"tags_set", _tags}] = appended(place, set)
      assert Repo.reload!(place).dns_label == place.dns_label
    end
  end
end

defmodule SixnetWeb.Api.MisnamedPlacesRefusedTest do
  @moduledoc """
  A write the database refuses is raised, not answered. The command leaves that
  network as it was and goes on to the next.

  Not `async`: the test adds a trigger to a table, which holds a lock on that
  table until the test's transaction ends.
  """

  use SixnetWeb.ConnCase, async: false

  import Ecto.Query
  import ExUnit.CaptureIO
  import Sixnet.OrgLinkFixtures

  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Release
  alias Sixnet.Repo

  test "a network whose place the database refuses is told as refused, and the next is put right" do
    ctx = linked!()
    [host] = ctx.hosts
    refused = grant(ctx.ada_laptop, ctx.acme)
    other = grant(host, ctx.partner)

    for %NodeGrant{id: id} <- [refused, other] do
      Repo.update_all(from(g in NodeGrant, where: g.id == ^id), set: [dns_label: "another"])
    end

    refuse_to_write!(refused)
    said = capture_io(fn -> Release.misnamed_places(rewrite: true) end)

    assert said =~
             "\nREFUSED: network #{ctx.acme} (#{ctx.acme_org.slug}): Postgrex.Error raise_exception\n"

    assert said =~ "\nrewrote 1, renamed 0, refused 1\n"
    assert Repo.reload!(refused).dns_label == "another"
    assert Repo.reload!(other).dns_label == other.dns_label
  end

  # As a guard added later might.
  defp refuse_to_write!(%NodeGrant{id: id}) do
    Repo.query!("""
    CREATE FUNCTION refuse_one_place() RETURNS trigger AS $$
    BEGIN
      RAISE EXCEPTION 'this place is refused';
    END
    $$ LANGUAGE plpgsql
    """)

    Repo.query!("""
    CREATE TRIGGER refuse_one_place BEFORE UPDATE ON node_grants
    FOR EACH ROW WHEN (NEW.id = '#{id}') EXECUTE FUNCTION refuse_one_place()
    """)
  end
end
