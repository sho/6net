defmodule Sixnet.Overlay.PolicyTestsLinkDeviceTest do
  @moduledoc """
  A policy's test answers of a device that is there by a link what the device
  is given.

  A policy opens nothing at such a device but by a `link:` rule, within what
  the other side exports, and nothing from it (`Sixnet.Overlay.Policy.Compiler`).
  A test can name the device by a `link:` selector, by its address, by a
  `hosts` alias of the address and by its name in the organisation, and is
  answered the same by each: as the device's World is. The policies here open
  every port they open elsewhere at everything of the organisation's own, so a
  device made in the place of the link's would be reached.
  """

  use SixnetWeb.ConnCase, async: true

  import Sixnet.OrgLinkFixtures
  import SixnetWeb.ApiHelpers

  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.Policies
  alias Sixnet.Overlay.Render
  alias Sixnet.Overlay.Roster
  alias Sixnet.Repo

  # The port the other side exports, and one that a `link:` rule asks for and
  # the export does not have.
  @exported 5432
  @beyond 41_005

  # Three devices by a link, so that two of them fill a range of two.
  setup do
    ctx = linked!(hosts: 3)
    laptop = Render.address(guest!(ctx.ada_laptop, ctx.acme))
    guest = hd(ctx.guests)
    address = guest_address(guest)
    slug = ctx.partner_org.slug

    policy = %{
      "hosts" => %{"all" => whole(ctx.acme_org), "theirs" => address},
      "acls" => [
        opens("all:41000"),
        opens("*:41001"),
        opens("[#{address}]:41002"),
        opens("theirs:41003"),
        opens("#{guest.dns_label}:41004"),
        opens("link:#{slug}/*:#{@exported},#{@beyond}")
      ]
    }

    label = String.trim_trailing(guest.dns_label, "." <> slug)

    Map.merge(ctx, %{
      laptop: laptop,
      host: hd(ctx.hosts),
      guest: guest,
      address: address,
      policy: policy,
      link: "link:#{slug}/#{label}",
      # The device by each of its names but the link's.
      names: ["[#{address}]", "theirs", guest.dns_label]
    })
  end

  defp opens(target, source \\ "*"),
    do: %{"action" => "accept", "proto" => "tcp", "src" => [source], "dst" => [target]}

  defp whole(%Network{overlay_prefix: %Postgrex.INET{address: address, netmask: length}}),
    do: "#{:inet.ntoa(address)}/#{length}"

  @ports [41_000, 41_001, 41_002, 41_003, 41_004, @exported, @beyond]

  # What one test answers: that it passes, or each target that failed.
  defp answer(ctx, source, accept, deny, policy \\ nil) do
    test =
      Map.reject(
        %{"src" => source, "accept" => accept, "deny" => deny},
        fn {_side, targets} -> targets == [] end
      )

    document = Jason.encode!(Map.put(policy || ctx.policy, "tests", [test]))

    case Policies.validate(Repo.get!(Network, ctx.acme), document) do
      {:ok, %{tests_passed: 1}} ->
        :passes

      {:error, {:invalid_policy, failures}} ->
        for %{message: message} <- failures do
          [_, target] = Regex.run(~r/ -> (.+) \(proto /, message)
          target
        end
    end
  end

  # The ports the laptop is admitted on at the device, by the device's World.
  defp given(ctx) do
    ranges =
      for %{"src" => src} = filter <- admits(ctx.host, ctx.address),
          src == "#{ctx.laptop}/128",
          [first, last] <- filter["port_ranges"],
          do: first..last

    Enum.filter(@ports, fn port -> Enum.any?(ranges, &(port in &1)) end)
  end

  # Every name of the device, on every port, as an accept and as a deny, alone
  # and beside the others, is answered as `open` says.
  defp answered!(ctx, names, open) do
    by_name = for name <- names, do: {name, for(port <- @ports, do: {"#{name}:#{port}", port})}

    for {_name, targets} <- by_name, {target, port} <- targets do
      if port in open do
        assert {target, answer(ctx, ctx.laptop, [target], [])} == {target, :passes}
        assert {target, answer(ctx, ctx.laptop, [], [target])} == {target, [target]}
      else
        assert {target, answer(ctx, ctx.laptop, [target], [])} == {target, [target]}
        assert {target, answer(ctx, ctx.laptop, [], [target])} == {target, :passes}
      end
    end

    together = Enum.flat_map(by_name, &elem(&1, 1))

    for targets <- [together, Enum.reverse(together)] do
      {reached, not_reached} = Enum.split_with(targets, fn {_target, port} -> port in open end)
      raws = Enum.map(targets, &elem(&1, 0))

      assert answer(ctx, ctx.laptop, raws, []) == Enum.map(not_reached, &elem(&1, 0))

      assert answer(ctx, ctx.laptop, [], raws) ==
               if(reached == [], do: :passes, else: Enum.map(reached, &elem(&1, 0)))
    end
  end

  defp save!(ctx, policy, status),
    do:
      call!(ctx.cred, :put, "/networks/#{ctx.acme}/policy", status, %{
        policy: Jason.encode!(policy)
      })

  test "a link's device is answered by any of its names as its World is", ctx do
    save!(ctx, ctx.policy, 200)
    settle()

    assert given(ctx) == [@exported]
    answered!(ctx, [ctx.link | ctx.names], given(ctx))
  end

  test "a test that says a rule to everything opens a link's device is refused", ctx do
    target = "[#{ctx.address}]:41000"
    tests = [%{"src" => ctx.laptop, "accept" => [target]}]
    document = Map.put(ctx.policy, "tests", tests)

    for {verb, path} <- [put: "policy", post: "policy/validate"] do
      answer =
        call!(ctx.cred, verb, "/networks/#{ctx.acme}/#{path}", 422, %{
          policy: Jason.encode!(document)
        })

      assert answer["error"] == "invalid_policy"
      assert [%{"path" => "$.tests[0].accept", "message" => message}] = answer["diagnostics"]
      assert message =~ target
    end

    save!(ctx, put_in(document, ["tests"], [%{"src" => ctx.laptop, "deny" => [target]}]), 200)
  end

  # The device's place ends, or its link is left out of what is rendered. Its
  # address and its name are still its own, and no other device's.
  test "a device whose export or link has ended is reached by none of its names", ctx do
    save!(ctx, ctx.policy, 200)
    names = [ctx.link | ctx.names]

    provider = fn document ->
      call!(ctx.cred, :put, "/networks/#{ctx.partner}/policy", 200, %{policy: document})
    end

    provider.(export_nothing())
    settle()
    assert %NodeGrant{status: :inactive} = guest!(ctx.host, ctx.acme)
    answered!(ctx, names, [])

    export!(ctx)
    settle()
    assert guest_address(guest!(ctx.host, ctx.acme)) == ctx.address
    assert given(ctx) == [@exported]
    answered!(ctx, names, [@exported])

    {:ok, _closed} = Roster.close_network(Repo.get!(Network, ctx.partner))
    assert %NodeGrant{status: :active} = guest!(ctx.host, ctx.acme)
    answered!(ctx, names, [])

    {:ok, _open} = Roster.reopen_network(Repo.get!(Network, ctx.partner))
    call!(ctx.cred, :delete, "/networks/#{ctx.partner}/links/#{ctx.link_id}", 200)
    assert %NodeGrant{status: :inactive} = guest!(ctx.host, ctx.acme)
    answered!(ctx, names, [])
  end

  test "there is no way from a link's device, by any of its names", ctx do
    laptop = "[#{ctx.laptop}]"

    policy =
      Map.update!(ctx.policy, "acls", fn rules ->
        rules ++ for source <- sources(ctx), do: opens("*:41006", source)
      end)

    for source <- sources(ctx),
        target <- ["#{laptop}:41000", "#{laptop}:41001", "#{laptop}:41006", "otherbox:41001"] do
      assert {source, answer(ctx, source, [target], [], policy)} == {source, [target]}
      assert {source, answer(ctx, source, [], [target], policy)} == {source, :passes}
    end
  end

  # The device by its names, as a source is written.
  defp sources(ctx), do: [ctx.address | tl(ctx.names)]

  # A range names no link's device. One with room in it is answered as the
  # room is, wherever in it the links' devices stand, and one with none is
  # reached by nothing.
  test "a range is asked of the addresses in it that no link's device has", ctx do
    # The gateway and the laptop have the first two.
    assert Enum.map(ctx.guests, & &1.host_index) == [3, 4, 5]

    at = fn index -> Render.address(%{ctx.guest | host_index: index}) end
    full = "[#{at.(4)}/127]"

    # 4 to 7, written from a link's device and from an address nothing has.
    for range <- ["[#{at.(4)}/126]", "[#{at.(5)}/126]", "[#{at.(6)}/126]"] do
      assert {range, answer(ctx, ctx.laptop, ["#{range}:41000"], [])} == {range, :passes}
      assert answer(ctx, ctx.laptop, [], ["#{range}:41001"]) == ["#{range}:41001"]
      assert answer(ctx, ctx.laptop, [], ["#{range}:#{@exported}"]) == :passes
    end

    for port <- [41_000, 41_001, @exported] do
      assert answer(ctx, ctx.laptop, ["#{full}:#{port}"], []) == ["#{full}:#{port}"]
      assert answer(ctx, ctx.laptop, [], ["#{full}:#{port}"]) == :passes
    end
  end
end
