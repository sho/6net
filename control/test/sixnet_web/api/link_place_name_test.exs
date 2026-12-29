defmodule SixnetWeb.Api.LinkPlaceNameTest do
  @moduledoc """
  docs/policy.md, "Links between organisations": a device that two providers
  export to one consumer is there by the first link for as long as that link
  stands and exports it, and then by the other. A place that is a link's has
  the name `<name>.<provider-slug>` of that link's provider.

  Then the command that writes a place's name again from its events, and the
  two lines the links' sync and sweep write to the log.
  """

  use SixnetWeb.ConnCase, async: true

  import Ecto.Query
  import ExUnit.CaptureIO
  import ExUnit.CaptureLog
  import Sixnet.OrgLinkFixtures
  import Sixnet.OverlayFixtures
  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.Ledger
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.NetworkPolicy
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeGrantEvent
  alias Sixnet.Overlay.OrgLinks
  alias Sixnet.Overlay.Policies
  alias Sixnet.Overlay.Render.Store
  alias Sixnet.Overlay.UserGrants
  alias Sixnet.Release
  alias Sixnet.Repo
  alias Sixnet.Slug

  setup do
    ctx = linked!()
    [host] = ctx.hosts
    [guest] = ctx.guests

    Map.merge(ctx, %{
      host: host,
      guest: guest,
      name: grant(host, ctx.partner).dns_label
    })
  end

  defp actor, do: Actor.system(:test)
  defp sweep, do: OrgLinks.sweep(Actor.system(:link_sweep))
  defp place(ctx), do: Repo.get!(NodeGrant, ctx.guest.id)

  # The payloads of the place's events after the first `count`.
  defp events_after(ctx, count) do
    from(e in NodeGrantEvent,
      where: e.node_grant_id == ^ctx.guest.id,
      order_by: e.seq,
      offset: ^count,
      select: {e.kind, e.payload}
    )
    |> Repo.all()
  end

  # A second provider the same device belongs to, which exports all of its
  # devices to the same consumer.
  defp second!(ctx, slug \\ nil) do
    provider = if slug, do: named_network!(ctx, slug), else: network!(ctx.cred)
    org = Repo.get!(Network, provider)
    gateway_fixture(Actor.new(:user, id: ctx.ada_id, network_id: provider, role: :manage))
    {:ok, _grant} = Grants.grant(actor(), Repo.get!(Node, ctx.host), org)
    save_exports!(ctx, provider)
    %{provider: provider, link: link!(ctx, provider), slug: org.slug}
  end

  # An accepted link from the provider to the consumer.
  defp link!(ctx, provider) do
    %{"link" => %{"id" => link}, "token" => token} =
      call!(ctx.cred, :post, "/networks/#{provider}/links", 201, %{
        consumer_slug: ctx.acme_org.slug
      })

    call!(ctx.cred, :post, "/networks/#{ctx.acme}/links/accept", 200, %{token: token})
    link
  end

  defp named_network!(ctx, slug) do
    id = UUIDv7.generate()
    call!(ctx.cred, :put, "/networks/#{id}", 201, %{name: "Network", slug: slug})
    id
  end

  # An event on the place, written as it is given.
  defp reactivated!(ctx, payload) do
    {:ok, _events, _place} =
      Ledger.append_now_projected(
        Repo,
        NodeGrantEvent.ledger_spec(),
        ctx.guest.id,
        actor(),
        [%{kind: "reactivated", payload: payload}],
        organization_id: ctx.acme
      )
  end

  defp save_exports!(ctx, provider) do
    call!(ctx.cred, :put, "/networks/#{provider}/policy", 200, %{
      policy:
        ~s({ "exports": [ { "to": "#{ctx.acme_org.slug}", "dst": ["*"], "ip": ["tcp:5432"] } ] })
    })
  end

  defp revoke_first!(ctx),
    do: call!(ctx.cred, :delete, "/networks/#{ctx.partner}/links/#{ctx.link_id}", 200)

  # The consumer's policy opens what this provider's link brings under `name`.
  defp open_to!(ctx, slug, name) do
    call!(ctx.cred, :put, "/networks/#{ctx.acme}/policy", 200, %{
      policy: """
      { "grants": [ { "src": ["ada@acme.test"], "dst": ["link:#{slug}/#{name}"], "ip": ["tcp:5432"] } ] }
      """
    })
  end

  defp allowed?(ctx) do
    query = URI.encode_query(%{from: ctx.ada_laptop, to: ctx.host, port: 5432})
    call!(ctx.cred, :get, "/networks/#{ctx.acme}/check?#{query}", 200)["allowed"]
  end

  defp shown_name(ctx),
    do: call!(ctx.cred, :get, "/networks/#{ctx.acme}/nodes/#{ctx.host}", 200)["dns_label"]

  # The device's names in the consumer, as its World gives them to it.
  defp names_told(ctx, node) do
    for %{"org" => org, "label" => label} <- Store.latest_world(node).rendered["names"],
        org == ctx.acme_org.slug,
        do: label
  end

  describe "a device two providers export to one consumer" do
    test "is the first link's while that link is active, whoever saves and however often", ctx do
      second = second!(ctx)
      before = grant_events()

      for _ <- 1..2 do
        save_exports!(ctx, second.provider)
        export!(ctx)
        assert %{made: 0, ended: 0, refused: 0, failed: 0} = sweep()
      end

      assert grant_events() == before
      assert %NodeGrant{status: :active, link_id: link} = place(ctx)
      assert link == ctx.link_id
      assert shown_name(ctx) == "#{ctx.name}.#{ctx.partner_org.slug}"
    end

    test "is the first link's while that link's provider is closed, and when it reopens", ctx do
      second = second!(ctx)
      call!(ctx.cred, :put, "/networks/#{ctx.partner}/closure", 200)
      before = grant_events()

      save_exports!(ctx, second.provider)
      assert %{links: 1, made: 0, ended: 0, refused: 0} = sweep()
      call!(ctx.cred, :delete, "/networks/#{ctx.partner}/closure", 200)
      assert %{links: 2, made: 0, ended: 0, refused: 0} = sweep()

      assert grant_events() == before
      assert %NodeGrant{status: :active, link_id: link} = place(ctx)
      assert link == ctx.link_id
    end

    test "is the other's once the first is revoked: same address, that provider's name", ctx do
      second = second!(ctx)
      open_to!(ctx, second.slug, ctx.name)
      settle()
      refute allowed?(ctx)
      assert names_told(ctx, ctx.host) == ["#{ctx.name}.#{ctx.partner_org.slug}"]
      name = "#{ctx.name}.#{second.slug}"

      revoke_first!(ctx)
      count = length(events_after(ctx, 0))
      assert %{made: 1, ended: 0, refused: 0} = sweep()

      # One event, which has the link and the name.
      assert events_after(ctx, count) ==
               [{"reactivated", %{"link_id" => second.link, "dns_label" => name}}]

      assert %NodeGrant{status: :active, link_id: link, dns_label: ^name} = place(ctx)
      assert link == second.link
      assert place(ctx).host_index == ctx.guest.host_index
      assert shown_name(ctx) == name

      settle()
      assert allowed?(ctx)
      address = guest_address(guest!(ctx.host, ctx.acme))
      assert [%{"port_ranges" => [[5432, 5432]]}] = admits(ctx.host, address)
      assert names_told(ctx, ctx.host) == [name]

      # And there it stays.
      before = grant_events()
      assert %{made: 0, ended: 0} = sweep()
      assert grant_events() == before
    end

    test "is the other's once the first no longer exports it", ctx do
      second = second!(ctx)

      call!(ctx.cred, :put, "/networks/#{ctx.partner}/policy", 200, %{policy: export_nothing()})
      assert %NodeGrant{status: :inactive} = place(ctx)

      # By a sync as by the sweep.
      save_exports!(ctx, second.provider)

      assert %NodeGrant{status: :active, link_id: link, dns_label: name} = place(ctx)
      assert {link, name} == {second.link, "#{ctx.name}.#{second.slug}"}

      # The first exports it again, and it is the second's now.
      before = grant_events()
      export!(ctx)
      assert %{made: 0, ended: 0} = sweep()
      assert grant_events() == before
    end
  end

  test "another link of the same provider's keeps the name", ctx do
    revoke_first!(ctx)
    count = length(events_after(ctx, 0))

    link = link!(ctx, ctx.partner)

    assert events_after(ctx, count) == [{"reactivated", %{"link_id" => link}}]
    assert %NodeGrant{status: :active, link_id: ^link, dns_label: name} = place(ctx)
    assert name == ctx.guest.dns_label
  end

  describe "a link's place that is not named for its provider" do
    # The place passes to the second link by an event that carries no name.
    defp passed_with_no_name!(ctx, second) do
      revoke_first!(ctx)

      reactivated!(ctx, %{"link_id" => second.link})

      assert %NodeGrant{status: :active, link_id: link, dns_label: name} = place(ctx)
      assert {link, name} == {second.link, "#{ctx.name}.#{ctx.partner_org.slug}"}
      settle()
      emptied_queue()
    end

    test "is given its name by one pass, both ends rendered, and the next has nothing to do",
         ctx do
      second = second!(ctx)
      before = passed_with_no_name!(ctx, second)

      assert %{made: 1, ended: 0, refused: 0} = sweep()

      assert place(ctx).dns_label == "#{ctx.name}.#{second.slug}"
      assert place(ctx).host_index == ctx.guest.host_index
      nodes = queued_since(before)
      assert ctx.host in nodes
      assert ctx.ada_laptop in nodes

      events = grant_events()
      before = emptied_queue()
      assert %{made: 0, ended: 0, refused: 0} = sweep()
      assert grant_events() == events
      assert queued() == before
    end

    test "is given it by the provider's own sync too", ctx do
      second = second!(ctx)
      passed_with_no_name!(ctx, second)

      save_exports!(ctx, second.provider)
      assert place(ctx).dns_label == "#{ctx.name}.#{second.slug}"
    end
  end

  describe "a link's place has its provider's slug exactly as the provider has it" do
    # A network's slug may have hyphens in a row, and up to 63 characters.
    for {kind, base, length} <- [
          {"a plain slug", "plain", nil},
          {"two hyphens in a row", "two--hyphens", nil},
          {"60 characters", "long", 60},
          {"61 characters", "long", 61},
          {"63 characters", "long", 63}
        ] do
      test "so a rule for all of the provider's or for one name matches it: #{kind}", ctx do
        slug = slug(unquote(base), unquote(length))
        %{host: host, name: name} = linked_from!(ctx, slug)
        ctx = %{ctx | host: host}
        label = "#{name}.#{slug}"
        assert shown_name(ctx) == label

        for target <- ["*", name] do
          open_to!(ctx, slug, target)
          assert allowed?(ctx), "link:#{slug}/#{target} does not match #{label}"
        end

        settle()

        # Its own World and the one of the device that reaches it.
        ada = Store.latest_world(ctx.ada_laptop).rendered
        there = guest_address(guest!(host, ctx.acme))
        assert [%{"port_ranges" => [[5432, 5432]]}] = admits(host, there)
        assert names_told(ctx, host) == [label]

        assert Enum.filter(ada["dns"], &(&1["addr"] == there)) ==
                 [%{"name" => "#{label}.#{ada["base_domain"]}", "addr" => there}]

        # Every part of the name is a DNS label.
        assert Enum.all?(String.split(label, "."), &(byte_size(&1) in 1..63))
      end
    end

    for {kind, base, length} <- [
          {"two hyphens in a row", "two--hyphens", nil},
          {"63 characters", "long", 63}
        ] do
      test "one with the slug written another way is renamed by one pass: #{kind}", ctx do
        slug = slug(unquote(base), unquote(length))
        %{host: host, name: name, link: link} = linked_from!(ctx, slug)
        ctx = %{ctx | host: host, guest: guest!(host, ctx.acme)}
        slugged = "#{name}.#{Slug.slugify(slug)}"
        label = "#{name}.#{slug}"
        refute slugged == label

        reactivated!(ctx, %{"link_id" => link, "dns_label" => slugged})
        assert place(ctx).dns_label == slugged
        settle()
        assert names_told(ctx, host) == [slugged]
        count = length(events_after(ctx, 0))

        assert %{made: 1, ended: 0, refused: 0} = sweep()

        assert events_after(ctx, count) ==
                 [{"reactivated", %{"link_id" => link, "dns_label" => label}}]

        assert place(ctx).host_index == ctx.guest.host_index
        settle()
        assert names_told(ctx, host) == [label]

        events = grant_events()
        before = emptied_queue()
        assert %{made: 0, ended: 0, refused: 0} = sweep()
        assert grant_events() == events
        assert queued() == before

        # A row left with the other name is one the command lists and rewrites.
        named_in_the_row!(place(ctx), slugged)
        assert names(rewrite: true) =~ "#{slugged} (node #{host}): #{label} by its events"
        assert place(ctx).dns_label == label
      end
    end

    test "one that comes from another provider's link, or was its device's own", ctx do
      slug = slug("two--hyphens", nil)
      second = second!(ctx, slug)
      revoke_first!(ctx)
      assert %{made: 1} = sweep()
      assert place(ctx).dns_label == "#{ctx.name}.#{slug}"

      # A person's phone, there in its own right until the person leaves.
      for network <- [second.provider, ctx.acme],
          do: call!(ctx.cred, :put, "/networks/#{network}/members/#{ctx.ops_id}", 200)

      phone = node!(second.provider, %{user_id: ctx.ops_id})
      {:ok, _counts} = UserGrants.reconcile(ctx.ops_id)
      assert %NodeGrant{link_id: nil, status: :active} = grant(phone, ctx.acme)

      call!(ctx.cred, :delete, "/networks/#{ctx.acme}/members/#{ctx.ops_id}", 200)
      # Before any pass of the sweep, which writes a name again that is not so.
      {:ok, _counts} = UserGrants.reconcile(ctx.ops_id)

      assert %NodeGrant{status: :active, link_id: link, dns_label: name} = grant(phone, ctx.acme)
      assert {link, name} == {second.link, "#{grant(phone, second.provider).dns_label}.#{slug}"}
    end

    # A slug stored before slugs had to be a DNS label's text. No `link:` rule
    # can name one, and `*` in an export's `dst` still brings its devices.
    for {kind, base, written} <- [
          {"capitals and an underscore", "My_Corp", "mycorp"},
          {"a dot", "My.two--hyphens", "my.two-hyphens"},
          {"more than 63 characters", String.duplicate("x", 70), String.duplicate("x", 60)}
        ] do
      test "one that is not of a slug's format is slugged, and its place is made: #{kind}", ctx do
        provider = network!(ctx.cred)
        unique = System.unique_integer([:positive])
        slug = "#{unquote(base)}-#{unique}"
        written = String.slice("#{unquote(written)}-#{unique}", 0, 60)
        refute slug =~ Network.slug_format()
        update = from(n in Network, where: n.id == ^provider)
        assert {1, _} = Repo.update_all(update, set: [slug: slug])

        %{host: host, name: name, link: link} = brought_from!(ctx, provider)

        assert %NodeGrant{status: :active, link_id: ^link, dns_label: label} =
                 grant(host, ctx.acme)

        assert label == "#{name}.#{written}"
        settle()
        assert names_told(ctx, host) == [label]

        events = grant_events()
        assert %{made: 0, ended: 0, refused: 0} = sweep()
        assert grant_events() == events
      end
    end

    # Unique, since a slug is one network's among all that tests make.
    defp slug(base, nil), do: "#{base}-#{System.unique_integer([:positive])}"

    defp slug(base, length),
      do: base |> slug(nil) |> Kernel.<>("-") |> String.pad_trailing(length, "x")

    # Another provider, with a machine of its own that its link brings.
    defp linked_from!(ctx, slug), do: brought_from!(ctx, named_network!(ctx, slug))

    defp brought_from!(ctx, provider) do
      gateway_fixture(Actor.new(:user, id: ctx.ada_id, network_id: provider, role: :manage))
      host = node!(provider, %{machine_id: machine!(ctx.cred, provider)})
      save_exports!(ctx, provider)
      link = link!(ctx, provider)
      %{host: host, link: link, name: grant(host, provider).dns_label}
    end
  end

  describe "a device whose name ends in its provider's slug" do
    # `harbor.ada` and `harbor` of the provider `ada`.
    setup ctx do
      slug = "ada-#{System.unique_integer([:positive])}"
      provider = named_network!(ctx, slug)
      gateway_fixture(Actor.new(:user, id: ctx.ada_id, network_id: provider, role: :manage))

      [longer, shorter] =
        for name <- ["harbor.#{slug}", "harbor"] do
          scope = Actor.system(:test, network_id: provider)
          owner = %{machine_id: machine!(ctx.cred, provider)}
          {node, %NodeGrant{dns_label: ^name}} = granted_node_fixture(scope, owner, name: name)
          node.id
        end

      save_exports!(ctx, provider)
      link!(ctx, provider)
      assert grant(longer, ctx.acme).dns_label == "harbor.#{slug}.#{slug}"
      assert grant(shorter, ctx.acme).dns_label == "harbor.#{slug}"

      %{slug: slug, longer: longer, shorter: shorter}
    end

    defp reached(ctx),
      do: for(which <- [:longer, :shorter], allowed?(%{ctx | host: ctx[which]}), do: which)

    test "is the one a rule for its whole name opens, and no other", ctx do
      open_to!(ctx, ctx.slug, "harbor.#{ctx.slug}")
      assert reached(ctx) == [:longer]

      open_to!(ctx, ctx.slug, "harbor")
      assert reached(ctx) == [:shorter]

      open_to!(ctx, ctx.slug, "*")
      assert reached(ctx) == [:longer, :shorter]
    end

    test "is the one a policy's test for its whole name asks about", ctx do
      [longer, shorter] =
        for name <- ["harbor.#{ctx.slug}", "harbor"], do: "link:#{ctx.slug}/#{name}"

      for {opened, other} <- [{longer, shorter}, {shorter, longer}] do
        document = %{
          grants: [%{src: ["ada@acme.test"], dst: [opened], ip: ["tcp:5432"]}],
          tests: [%{src: "ada@acme.test", accept: [opened <> ":5432"], deny: [other <> ":5432"]}]
        }

        assert {:ok, %{tests_passed: 1}} =
                 Policies.validate(Repo.get!(Network, ctx.acme), Jason.encode!(document))
      end
    end
  end

  test "a sync queues a render of the consumer's nodes, the exported and those no longer so",
       ctx do
    # Two more of the provider's: one stays exported, and one is not from the
    # start. The first host's export is withdrawn by a writer stopped before it
    # syncs, by its tag.
    exported = host!(ctx)
    unexported = node!(ctx.partner, %{machine_id: machine!(ctx.cred, ctx.partner)})

    Repo.update_all(from(g in NodeGrant, where: g.id == ^grant(ctx.host, ctx.partner).id),
      set: [tags: []]
    )

    consumers =
      Repo.all(
        from(g in NodeGrant,
          where: g.organization_id == ^ctx.acme and g.status == :active,
          select: g.node_id
        )
      )

    assert ctx.ada_laptop in consumers
    before = emptied_queue()

    assert :ok = OrgLinks.sync_link(actor(), ctx.link)

    assert %NodeGrant{status: :inactive} = place(ctx)
    nodes = queued_since(before)
    assert Enum.sort(nodes) == Enum.sort(Enum.uniq([exported, ctx.host | consumers]))
    refute unexported in nodes

    # And again where no guest changes: the ports an export allows may have.
    before = emptied_queue()
    assert :ok = OrgLinks.sync_link(actor(), ctx.link)
    assert Enum.sort(queued_since(before)) == Enum.sort(consumers -- [ctx.host])
  end

  describe "the log has the ids and the kind of error, and none of what was refused" do
    test "for a guest's write that is refused", ctx do
      spoil!(ctx.guest)

      log = capture_log([level: :error], fn -> revoke_first!(ctx) end)

      assert log =~
               "a link guest's write was refused (revoke): link=#{ctx.link_id} " <>
                 "node=#{ctx.host} reason=Ecto.Changeset dns_label"

      refute log =~ "Not A Label"
      refute log =~ "changes:"
    end

    test "for a link that cannot be reconciled", ctx do
      Repo.update_all(from(p in NetworkPolicy, where: p.organization_id == ^ctx.partner),
        set: [parsed_policy: %{"exports" => [%{"to" => ctx.acme_org.slug, "dst" => "a-secret"}]}]
      )

      log = capture_log([level: :error], fn -> assert %{failed: 1} = sweep() end)

      assert [line] = log |> String.split("\n") |> Enum.filter(&(&1 =~ "link sweep:"))
      assert line =~ ~r/link=#{ctx.link_id} could not be reconciled: [A-Z][A-Za-z.]+(\e\[0m)?$/
      refute log =~ "a-secret"
      refute log =~ ctx.acme_org.slug
      refute log =~ ".ex:"
    end
  end

  describe "the names that are not what the places' events say" do
    defp names(opts \\ []), do: capture_io(fn -> Release.misnamed_places(opts) end)

    # The row as a writer that does not read the name in a later event leaves it.
    defp named_in_the_row!(%NodeGrant{id: id}, name) do
      assert {1, _} =
               Repo.update_all(from(g in NodeGrant, where: g.id == ^id), set: [dns_label: name])
    end

    # A person's phone, which the link brought and which is its owner's own
    # there since they joined.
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

    test "are none, and nothing is written, where every row has its events' name", ctx do
      owned_phone!(ctx)
      revoke_first!(ctx)

      none = "0 places have another name than their events give them, in 0 networks\n"
      assert names() == none
      assert names(rewrite: true) == none <> "rewrote 0, refused 0\n"
    end

    test "are listed, and written again from the events when told to", ctx do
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

      assert names(rewrite: true) == listed <> "rewrote 1, refused 0\n"

      assert %{grant(phone, ctx.acme) | updated_at: nil} == %{own | updated_at: nil}
      assert grant_events() == events
      # The consumer has a policy, which may name it: every node there is owed.
      nodes = queued_since(before)
      assert phone in nodes
      assert ctx.ada_laptop in nodes

      settle()
      assert names_told(ctx, phone) == [own.dns_label]
      assert names() =~ "0 places"
    end

    test "are read from the last event that has a name", ctx do
      reactivated!(ctx, %{"link_id" => ctx.link_id})
      given = place(ctx).dns_label
      assert names() =~ "0 places"

      named_in_the_row!(place(ctx), "another")
      assert names(rewrite: true) =~ "  another (node #{ctx.host}): #{given} by its events\n"
      assert place(ctx).dns_label == given
    end

    test "are an ended place's as well", ctx do
      revoke_first!(ctx)
      %NodeGrant{status: :inactive} = ended = place(ctx)
      named_in_the_row!(ended, "another")

      assert names(rewrite: true) =~ "rewrote 1, refused 0"
      assert %NodeGrant{status: :inactive, dns_label: name} = place(ctx)
      assert name == ended.dns_label
    end

    test "are refused where another place has the name, and written by the next run", ctx do
      %{phone: phone, own: own} = owned_phone!(ctx)
      laptop = grant(ctx.ada_laptop, ctx.acme)
      # The phone's is the first of the two that are taken.
      named_in_the_row!(own, "a-first-name")
      named_in_the_row!(laptop, own.dns_label)

      first = names(rewrite: true)
      assert first =~ "\nREFUSED: node #{phone} in network #{ctx.acme}: Ecto.Changeset "
      assert first =~ "\nrewrote 1, refused 1\n"
      assert grant(phone, ctx.acme).dns_label == "a-first-name"
      assert grant(ctx.ada_laptop, ctx.acme).dns_label == laptop.dns_label

      assert names(rewrite: true) =~ "\nrewrote 1, refused 0\n"
      assert grant(phone, ctx.acme).dns_label == own.dns_label
    end
  end
end
