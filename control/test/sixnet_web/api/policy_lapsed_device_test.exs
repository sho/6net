defmodule SixnetWeb.Api.PolicyLapsedDeviceTest do
  @moduledoc """
  What is said of a policy reads a device whose claim has lapsed as the render
  does: as not there, until the claim is renewed.

  A lapse ends nothing (`Sixnet.Overlay.ClaimExpiry`), so the device's place,
  address, name and tags are the rows they were. Each answer here is held to
  the Worlds rendered in the same state: a test's by every way it can name the
  device, `compiled_rules` and the warnings. The device is the organisation's
  own in some and there by a link in others.
  """

  use SixnetWeb.ConnCase, async: true

  import Ecto.Query
  import Sixnet.OrgLinkFixtures
  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaim
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.OrgLinks
  alias Sixnet.Overlay.Policies
  alias Sixnet.Overlay.Policy.Tester
  alias Sixnet.Overlay.Render
  alias Sixnet.Overlay.Render.Store
  alias Sixnet.Repo

  @past "2020-01-01T00:00:00.000000Z"
  @exported 5432

  # Ada's laptop asks. Bob's box is the organisation's own, and the server
  # shares one of its two tags. The phone, a person's of the other
  # organisation, and the host are there by the link.
  setup do
    ctx = linked!()
    phone = node!(ctx.partner, %{user_id: ctx.ops_id})
    tag!(ctx, phone)
    settle()

    bob = UUIDv7.generate()
    handle = "bob@acme.test"
    call!(ctx.cred, :put, "/people/#{bob}", 200, %{label: "bob", handle: handle})
    call!(ctx.cred, :put, "/networks/#{ctx.acme}/members/#{bob}", 200)
    box = node!(ctx.acme, %{user_id: bob})
    server = machine_node!(ctx.cred, ctx.acme)
    tags!(ctx, box, ["tag:db", "tag:pair"])
    tags!(ctx, server, ["tag:pair"])

    [host] = ctx.hosts
    slug = ctx.partner_org.slug
    [box_at, phone_at] = for node <- [box, phone], do: guest!(node, ctx.acme)

    ctx =
      Map.merge(ctx, %{
        bob: bob,
        handle: handle,
        laptop: ctx.ada_laptop,
        box: box,
        server: server,
        phone: phone,
        host: host,
        box_at: box_at,
        phone_at: phone_at,
        # What names the box itself, and what names whoever it belongs to.
        box_by_place: ["[#{Render.address(box_at)}]", "bobs", box_at.dns_label],
        box_by_owner: ["tag:db", handle, "user:#{bob}"],
        phone_by_place: ["[#{Render.address(phone_at)}]", "phones", phone_at.dns_label],
        phone_by_link: "link:#{slug}/#{String.trim_trailing(phone_at.dns_label, "." <> slug)}"
      })

    policy = policy(ctx)
    save!(ctx, policy, 200)
    render!(ctx)
    Map.put(ctx, :policy, policy)
  end

  defp tags!(ctx, node, tags) do
    path = "/networks/#{ctx.acme}/nodes/#{node}/tags"
    call!(ctx.cred, :put, path, 200, %{tags: tags}, acting(ctx.ada_id))
  end

  # One port for each way a rule can name the box as a destination, and one
  # for each way it can as a source.
  @to_box 41_000..41_007
  @from_box 41_010..41_016

  defp policy(ctx) do
    [address, alias_name, label] = ctx.box_by_place
    bare = String.trim(address, "[") |> String.trim("]")

    to = ["*", address, alias_name, label, "tag:db", ctx.handle, "user:#{ctx.bob}", "tag:pair"]
    from = ["*", bare, alias_name, label, "tag:db", ctx.handle, "user:#{ctx.bob}"]

    %{
      "tagOwners" => %{"tag:db" => ["*"], "tag:pair" => ["*"]},
      "hosts" => %{"bobs" => bare, "phones" => Render.address(ctx.phone_at)},
      "acls" =>
        for({target, port} <- Enum.zip(to, @to_box), do: opens("#{target}:#{port}")) ++
          for({source, port} <- Enum.zip(from, @from_box), do: opens("*:#{port}", source)) ++
          [opens("link:#{ctx.partner_org.slug}/*:#{@exported}")]
    }
  end

  defp opens(target, source \\ "*"),
    do: %{"action" => "accept", "proto" => "tcp", "src" => [source], "dst" => [target]}

  @ports Enum.to_list(@to_box) ++ Enum.to_list(@from_box) ++ [@exported]

  ## The claim

  defp lapse!(ctx, node), do: claim!(ctx, node, %{expires_at: @past, shorten: true}, true)
  defp renew!(ctx, node), do: claim!(ctx, node, %{expires_at: nil}, false)

  defp claim!(ctx, node, body, lapsed) do
    path = "/nodes/#{node}/claim-expiry"
    assert %{"claim_lapsed" => ^lapsed} = call!(ctx.cred, :put, path, 200, body)
    render!(ctx)
  end

  ## What the render draws

  defp render!(ctx) do
    for node <- [ctx.laptop, ctx.box, ctx.server, ctx.phone, ctx.host],
        do: assert(:ok = render(node))
  end

  # The ports open from one device to any of the others, by the Worlds of the
  # ones that are asked.
  defp drawn(ctx, from, to) do
    src = Render.address(guest!(from, ctx.acme)) <> "/128"

    ranges =
      for node <- List.wrap(to),
          dst = Render.address(guest!(node, ctx.acme)) <> "/128",
          %{"src" => ^src, "dst" => ^dst} = filter <-
            Map.get(Store.latest_world(node).rendered, "filters", []),
          [first, last] <- filter["port_ranges"],
          do: first..last

    Enum.filter(@ports, fn port -> Enum.any?(ranges, &(port in &1)) end)
  end

  ## What a policy's tests say

  # The ports a test says are open. It is asked for all of them as an `accept`
  # and as a `deny`, and the two must say the same.
  defp said(ctx, source, target) do
    [closed, open] =
      for side <- ["accept", "deny"] do
        test = %{"src" => source, side => for(port <- @ports, do: "#{target}:#{port}")}
        refused(validate(ctx, Map.put(ctx.policy, "tests", [test])))
      end

    assert Enum.sort(closed ++ open) == Enum.sort(@ports)
    open
  end

  defp validate(ctx, policy, opts \\ []),
    do: Policies.validate(Repo.get!(Network, ctx.acme), Jason.encode!(policy), opts)

  defp refused({:ok, _checked}), do: []

  defp refused({:error, {:invalid_policy, failures}}) do
    for %{code: "test_failed", message: message} <- failures do
      [_, port] = Regex.run(~r/:(\d+) \(proto /, message)
      String.to_integer(port)
    end
  end

  defp laptop_address(ctx), do: Render.address(guest!(ctx.laptop, ctx.acme))

  defp save!(ctx, policy, status) do
    body = %{policy: Jason.encode!(policy)}
    call!(ctx.cred, :put, "/networks/#{ctx.acme}/policy", status, body)
  end

  describe "a device of the organisation's own" do
    test "is reached as its World says, by any of its names", ctx do
      from = laptop_address(ctx)

      as_drawn! = fn ->
        for target <- ctx.box_by_place,
            do:
              assert(
                {target, said(ctx, from, target)} == {target, drawn(ctx, ctx.laptop, ctx.box)}
              )

        drawn(ctx, ctx.laptop, ctx.box)
      end

      open = as_drawn!.()
      assert Enum.all?(@to_box, &(&1 in open))

      for target <- ctx.box_by_owner,
          do: assert({target, said(ctx, from, target)} == {target, open})

      lapse!(ctx, ctx.box)
      assert as_drawn!.() == []

      renew!(ctx, ctx.box)
      assert as_drawn!.() == open

      for target <- ctx.box_by_owner,
          do: assert({target, said(ctx, from, target)} == {target, open})
    end

    test "reaches what its peer's World says, by any of its names", ctx do
      target = "[#{laptop_address(ctx)}]"
      [_address | names] = ctx.box_by_place
      sources = [Render.address(ctx.box_at) | names]

      as_drawn! = fn ->
        for source <- sources,
            do:
              assert(
                {source, said(ctx, source, target)} == {source, drawn(ctx, ctx.box, ctx.laptop)}
              )

        drawn(ctx, ctx.box, ctx.laptop)
      end

      open = as_drawn!.()
      assert Enum.all?(@from_box, &(&1 in open))

      for source <- ctx.box_by_owner,
          do: assert({source, said(ctx, source, target)} == {source, open})

      lapse!(ctx, ctx.box)
      assert as_drawn!.() == []

      renew!(ctx, ctx.box)
      assert as_drawn!.() == open
    end

    # Two devices carry `tag:pair`, and one of them lapses.
    test "is no part of what a tag names, where another device carries the tag", ctx do
      from = laptop_address(ctx)
      both = said(ctx, from, "tag:pair")
      assert both == drawn(ctx, ctx.laptop, [ctx.box, ctx.server])

      lapse!(ctx, ctx.box)
      server = drawn(ctx, ctx.laptop, ctx.server)
      assert said(ctx, from, "tag:pair") == server
      assert server != [] and server != both

      renew!(ctx, ctx.box)
      assert said(ctx, from, "tag:pair") == both
    end

    # A stand-in is reached by what names the tag or the person, and by
    # nothing that names the lapsed device.
    test "leaves its tag and its person as they are with no device", ctx do
      laptop = laptop_address(ctx)

      answers = fn ->
        for name <- ctx.box_by_owner,
            do: {name, said(ctx, laptop, name), said(ctx, name, "[#{laptop}]")}
      end

      with_its_device = answers.()
      lapse!(ctx, ctx.box)
      lapsed = answers.()
      assert lapsed != with_its_device

      place = from(g in NodeGrant, where: g.id == ^ctx.box_at.id)
      {1, _} = Repo.update_all(place, set: [status: :inactive])
      assert lapsed == answers.()
    end

    # The box has the fifth address and the phone the fourth, so the two fill
    # a range of two.
    test "gives up no address of a range to another device", ctx do
      assert {ctx.phone_at.host_index, ctx.box_at.host_index} == {4, 5}
      range = "[#{Render.address(ctx.box_at)}/127]"
      from = laptop_address(ctx)

      assert said(ctx, from, range) == drawn(ctx, ctx.laptop, ctx.box)
      lapse!(ctx, ctx.box)
      assert said(ctx, from, range) == []
      assert drawn(ctx, ctx.laptop, ctx.box) == []
    end
  end

  describe "a device that is there by a link" do
    test "is reached as its World says, by any of its names", ctx do
      from = laptop_address(ctx)
      every = "link:#{ctx.partner_org.slug}/*"

      as_drawn! = fn ->
        for target <- [ctx.phone_by_link | ctx.phone_by_place],
            do:
              assert(
                {target, said(ctx, from, target)} == {target, drawn(ctx, ctx.laptop, ctx.phone)}
              )

        # The host's claim is a machine's, which never lapses.
        assert said(ctx, from, every) == drawn(ctx, ctx.laptop, [ctx.phone, ctx.host])
        assert said(ctx, from, every) == [@exported]
        assert drawn(ctx, ctx.phone, ctx.laptop) == []
        assert said(ctx, Render.address(ctx.phone_at), "[#{from}]") == []
        drawn(ctx, ctx.laptop, ctx.phone)
      end

      assert as_drawn!.() == [@exported]
      lapse!(ctx, ctx.phone)
      assert as_drawn!.() == []
      renew!(ctx, ctx.phone)
      assert as_drawn!.() == [@exported]
    end

    # The export still names the device, so its place is neither ended nor made
    # again: not by the provider's save, by a sync, nor by the sweep.
    test "keeps its place through a lapse", ctx do
      place = fn -> guest!(ctx.phone, ctx.acme) end
      before = place.()
      events = grant_events()
      lapse!(ctx, ctx.phone)

      export!(ctx)
      OrgLinks.sync_provider(Actor.system(:test), ctx.partner)
      assert %{made: 0, ended: 0} = OrgLinks.sweep(Actor.system(:link_sweep))

      assert %NodeGrant{status: :active} = place.()
      assert place.() == before
      assert grant_events() == events
      assert drawn(ctx, ctx.laptop, ctx.phone) == []

      renew!(ctx, ctx.phone)
      assert place.() == before
      assert drawn(ctx, ctx.laptop, ctx.phone) == [@exported]
    end
  end

  # The box by its name and the phone by the link, each on a port of its own,
  # and the server: an edge each.
  defp three_edges(ctx) do
    label = guest!(ctx.server, ctx.acme).dns_label
    ada = "ada@acme.test"

    ctx.policy
    |> Map.put("acls", [
      opens("#{ctx.box_at.dns_label}:41000", ada),
      opens("#{ctx.phone_by_link}:#{@exported}", ada),
      opens("#{label}:41000", ada)
    ])
  end

  test "the rules counted and the warnings are of the devices the render draws", ctx do
    policy = three_edges(ctx)
    save!(ctx, policy, 200)
    devices = [ctx.box, ctx.phone, ctx.server]

    answer = fn ->
      render!(ctx)
      {:ok, checked} = validate(ctx, policy)
      edges = for device <- devices, port <- drawn(ctx, ctx.laptop, device), do: {device, port}
      assert checked.compiled_rules == length(edges)
      {checked.compiled_rules, for(w <- checked.warnings, do: {w.code, w.path})}
    end

    unmatched = {"unmatched_selector", "$.acls[0].dst[0]"}

    assert answer.() == {3, []}
    lapse!(ctx, ctx.phone)
    assert answer.() == {2, []}
    lapse!(ctx, ctx.box)
    assert answer.() == {1, [unmatched]}
    renew!(ctx, ctx.phone)
    assert answer.() == {2, [unmatched]}
    renew!(ctx, ctx.box)
    assert answer.() == {3, []}
  end

  # An entry that names one of the platform's machines and nothing it opens
  # anything at or from opens nothing. Each tag here names such a machine and
  # the box.
  test "an entry whose one other device has lapsed is warned of as the platform's", ctx do
    gateway = Grants.gateway_service(ctx.acme).node_id
    machine = Grants.gateway_service(ctx.partner).node_id
    system = Actor.system(:test, network_id: ctx.acme)
    {:ok, _place} = Grants.grant(system, Repo.get!(Node, machine), ctx.acme_org)
    tags!(ctx, ctx.server, [])

    for {node, tag} <- [{gateway, "tag:db"}, {machine, "tag:pair"}],
        do: {:ok, _place} = Overlay.set_node_tags(system, ctx.acme_org, node, [tag])

    policy =
      Map.put(ctx.policy, "acls", [
        opens("tag:db:41000", "ada@acme.test"),
        opens("tag:pair:41001", "ada@acme.test"),
        opens("ada@acme.test:41010", "tag:pair")
      ])

    save!(ctx, policy, 200)

    answer = fn ->
      render!(ctx)
      {:ok, checked} = validate(ctx, policy)
      open = drawn(ctx, ctx.laptop, ctx.box) ++ drawn(ctx, ctx.box, ctx.laptop)
      assert checked.compiled_rules == length(open)
      {open, for(w <- checked.warnings, do: {w.code, w.path})}
    end

    with_the_box = {[41_000, 41_001, 41_010], []}
    assert answer.() == with_the_box
    lapse!(ctx, ctx.box)

    assert answer.() ==
             {[],
              [
                {"gateway_destination", "$.acls[0].dst[0]"},
                {"platform_machine_destination", "$.acls[1].dst[0]"},
                {"platform_machine_source", "$.acls[2].src[0]"}
              ]}

    renew!(ctx, ctx.box)
    assert answer.() == with_the_box
  end

  # The claim lapses once the policy's tests have started.
  test "a claim that lapses under a check changes none of its answer", ctx do
    policy =
      ctx
      |> three_edges()
      |> Map.put("tests", [
        %{
          "src" => "ada@acme.test",
          "accept" => ["#{ctx.box_at.dns_label}:41000", "#{ctx.phone_by_link}:#{@exported}"]
        }
      ])

    asked = :counters.new(1, [])

    # The first reading is when the policy starts to be read. The next is the
    # tests'.
    clock = fn ->
      :counters.add(asked, 1, 1)

      if :counters.get(asked, 1) == 2 do
        claims = from(c in NodeClaim, where: c.node_id in ^[ctx.box, ctx.phone])
        {2, _} = Repo.update_all(claims, set: [expires_at: ~U[2020-01-01 00:00:00.000000Z]])
      end

      Tester.clock()
    end

    assert {:ok, %{tests_passed: 1, compiled_rules: 3, warnings: []}} =
             validate(ctx, policy, clock: clock)

    assert :counters.get(asked, 1) > 1
    assert refused(validate(ctx, policy)) == [41_000, @exported]

    assert {:ok, %{compiled_rules: 1, warnings: [%{code: "unmatched_selector"}]}} =
             validate(ctx, Map.delete(policy, "tests"))
  end

  # A claim renewed just before its time is read with the expiry it had if the
  # places are read first and the clock after. The sandbox has no snapshot to
  # show that by, so it is the order of the statements that is held: the clock,
  # then the transaction whose first statement fixes the moment.
  test "a check reads the clock once, before the moment it reads the places of", ctx do
    statements = statements(fn -> assert {:ok, _checked} = validate(ctx, ctx.policy) end)
    at = fn text -> for {sql, n} <- Enum.with_index(statements), sql =~ text, do: n end

    assert [clock] = at.("clock_timestamp()")
    assert [moment] = at.("REPEATABLE READ")
    assert [places | _] = at.(~s(FROM "node_grants"))
    assert clock < moment and moment < places
  end

  # Every statement `fun` sends, in order.
  defp statements(fun) do
    test = self()
    name = {__MODULE__, make_ref()}

    :telemetry.attach(
      name,
      [:sixnet, :repo, :query],
      fn _event, _measure, meta, _config ->
        if self() == test, do: send(test, {name, meta.query})
      end,
      nil
    )

    fun.()
    :telemetry.detach(name)
    sent(name)
  end

  defp sent(name) do
    receive do
      {^name, sql} -> [sql | sent(name)]
    after
      0 -> []
    end
  end

  test "a save is refused while the claim is lapsed and taken once it is renewed", ctx do
    path = "/networks/#{ctx.acme}/policy"
    target = "#{ctx.box_at.dns_label}:41000"
    tests = &Map.put(ctx.policy, "tests", [%{"src" => "ada@acme.test", &1 => [target]}])

    save!(ctx, tests.("accept"), 200)
    in_force = call!(ctx.cred, :get, path, 200)

    lapse!(ctx, ctx.box)
    body = %{policy: Jason.encode!(tests.("accept"))}

    for {verb, path} <- [put: path, post: path <> "/validate"] do
      answer = call!(ctx.cred, verb, path, 422, body)
      assert answer["error"] == "invalid_policy"
      assert [%{"code" => "test_failed", "path" => "$.tests[0].accept"}] = answer["diagnostics"]
    end

    assert call!(ctx.cred, :get, path, 200) == in_force
    call!(ctx.cred, :post, path <> "/validate", 200, %{policy: Jason.encode!(tests.("deny"))})

    renew!(ctx, ctx.box)
    assert call!(ctx.cred, :get, path, 200) == in_force
    save!(ctx, tests.("deny"), 422)
    save!(ctx, tests.("accept"), 200)
  end
end
