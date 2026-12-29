defmodule Sixnet.Overlay.PolicyTestsPlacesTest do
  @moduledoc """
  A policy's tests read the organization's places once a run.

  Every selector of a test is looked up among the organization's places:
  whose each is, its tags, the link that brought it, its address.
  `Sixnet.Overlay.Policy.Tester` reads them so once, and every test starts
  from that reading. Before, every selector of every test read them all
  again, which at three thousand devices was half of what a test cost.

  A test that names something nothing has is given a device made for it, and
  the device is added to that test's reading. So what can go wrong is a made
  device that a later selector of the same test does not find, or finds
  without whose it is, a place lost when one is added, a device a link brings
  read as one of the organization's own, and a device made for one test left
  in the next. Each is asked here with an answer that hangs on it, and asked
  both ways round.
  """

  use SixnetWeb.ConnCase, async: false

  import Ecto.Query
  import SixnetWeb.ApiHelpers

  alias Sixnet.GeneratedInstallation
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.Policies
  alias Sixnet.Overlay.Policy.Compiler
  alias Sixnet.Overlay.Policy.Tester
  alias Sixnet.Overlay.Prefix
  alias Sixnet.Overlay.Render
  alias Sixnet.Repo
  alias Sixnet.TracedCalls

  @moduletag timeout: 300_000

  test "a test finds the places as they are read, and the devices made for it among them" do
    asked = asked(GeneratedInstallation.build(17))
    %{network: network, cells: cells} = asked

    assert {:ok, %{tests_passed: passed}} = Policies.validate(network, asked.right)
    assert passed == length(cells)

    assert {:error, {:invalid_policy, failures}} = Policies.validate(network, asked.wrong)

    expected =
      for {cell, at} <- Enum.with_index(cells) do
        if cell.accepted?,
          do: {"$.tests[#{at}].deny", :accepted},
          else: {"$.tests[#{at}].accept", :denied}
      end

    assert Enum.map(failures, &{&1.path, said(&1.message)}) == expected

    # Not an empty question: a made device found again is a deny, and every
    # place there is is asked for after a device is made.
    assert Enum.count(cells, &(not &1.accepted?)) == 11
    assert asked.found == length(asked.places)
    assert asked.found > 20
  end

  # The saving is a count, not a time: an address is worked out for each
  # place once, and for each device a test makes, however many tests there
  # are and however many selectors each has.
  test "a run reads each place once, and each device it makes" do
    asked = asked(GeneratedInstallation.build(18))
    %{network: network, credential: credential, cells: cells} = asked

    places =
      Repo.aggregate(
        from(grant in NodeGrant,
          where: grant.organization_id == ^network.id and grant.status == :active
        ),
        :count
      )

    {read, given} =
      reads(fn ->
        answer =
          call!(credential, :put, "/networks/#{network.id}/policy", 200, %{policy: asked.right})

        assert answer["tests_passed"] == length(cells)
      end)

    # What each test's compile was given beyond the places is what was made
    # for that test.
    assert length(given) == length(cells)
    made = given |> Enum.map(&(&1 - places)) |> Enum.sum()
    assert made > length(cells) / 2
    assert read == places + made
  end

  # ── The question ──────────────────────────────────────────────────────────

  # `acme`'s policy with six rules more, each on a port no other rule
  # names, and tests: `cells`, each with whether it is accepted. `right` is
  # the policy with every test written as its answer is, and `wrong` with
  # every one written the other way.
  defp asked(installation) do
    organization = installation.organizations.acme
    credential = Map.fetch!(installation.credentials, organization)
    network = Repo.get!(Network, organization)
    input = GeneratedInstallation.policy_input()
    claims = Map.fetch!(input.claims, organization)
    links = Map.fetch!(input.links_by_org, organization)

    places =
      Enum.filter(input.grants, &(&1.organization_id == organization and &1.status == :active))

    local = Enum.filter(places, &(is_nil(&1.link_id) and &1.node_id != installation.gateway_node))
    [one, target | _] = Enum.reject(local, &(claims[&1.node_id][:user_id] || &1.tags != []))

    # A person with several devices, of which one is named by a rule.
    {person, [own | _]} =
      local
      |> Enum.filter(&claims[&1.node_id][:user_id])
      |> Enum.group_by(&claims[&1.node_id])
      |> Enum.find(fn {person, own} -> length(own) > 2 and person.handle end)

    # A member with no device.
    absent = %{id: UUIDv7.generate(), handle: "absent@example.com"}

    call!(credential, :put, "/people/#{absent.id}", 200, %{label: "absent", handle: absent.handle})

    call!(credential, :put, "/networks/#{organization}/members/#{absent.id}", 200)

    # Two addresses no device has.
    top = places |> Enum.map(& &1.host_index) |> Enum.max()
    [nowhere, nowhere_too] = for n <- [1000, 1001], do: free(network, top + n)

    # The devices links bring, the partner's two and the vendor's one, each
    # as a test names it and with a port its provider exports.
    [partner, vendor] = providers(places, links)

    guests =
      for place <- places, info = links[place.link_id] do
        slug = info.provider_slug
        port = if slug == partner, do: 5435, else: 6001
        "link:#{slug}/#{String.trim_trailing(place.dns_label, "." <> slug)}:#{port}"
      end

    assert length(guests) == 3
    [gateway] = Enum.filter(places, &(&1.node_id == installation.gateway_node))

    rules = [
      %{"action" => "accept", "proto" => "tcp", "src" => ["*"], "dst" => ["*:30100"]},
      %{
        "action" => "accept",
        "proto" => "tcp",
        "src" => [Render.address(own)],
        "dst" => ["#{target.dns_label}:30101"]
      },
      # To every device by its address: a device made in a place's name is
      # not at it.
      %{
        "action" => "accept",
        "proto" => "tcp",
        "src" => ["*"],
        "dst" => Enum.map(local, &"[#{Render.address(&1)}]:30102")
      },
      %{"action" => "accept", "proto" => "tcp", "src" => ["*"], "dst" => ["tag:ghost:30103"]}
    ]

    grants = [
      %{"src" => ["*"], "dst" => ["link:#{partner}/*"], "ip" => ["tcp:5435"]},
      %{"src" => ["*"], "dst" => ["link:#{vendor}/*"], "ip" => ["tcp:6001"]}
    ]

    ghost = "nobody@example.com"
    nobody = "user:#{Ecto.UUID.generate()}"
    whole = whole(network)

    # {kind, source, target, the answer}
    made = [
      {"a name nothing has, to itself", "ghostbox", "ghostbox:30100", :denied},
      {"a name nothing has, to another", "ghostbox", "otherbox:30100", :accepted},
      {"an address nobody has, to itself", nowhere, "[#{nowhere}]:30100", :denied},
      {"an address nobody has, to another", nowhere, "[#{nowhere_too}]:30100", :accepted},
      {"a host that is an address nobody has, to itself", "nowhere", "nowhere:30100", :denied},
      {"a handle nobody has, to the id made for it", ghost, "user:#{made_id(ghost)}:30100",
       :denied},
      {"a handle nobody has, to another", ghost, "otherbox:30100", :accepted},
      {"a member with no device, by handle and then by id", absent.handle,
       "user:#{absent.id}:30100", :denied},
      {"a member with no device, to another", absent.handle, "otherbox:30100", :accepted},
      # A person or a tag named again as it was is another device of theirs.
      {"a tag nothing carries, to the tag", "tag:ghost", "tag:ghost:30100", :accepted},
      {"a handle nobody has, to the handle", ghost, "#{ghost}:30100", :accepted},
      {"a person nobody is, to the person", nobody, "#{nobody}:30100", :accepted}
    ]

    read = [
      {"a person by handle, through one of their devices", person.handle,
       "#{target.dns_label}:30101", :accepted},
      {"a person, through one of their devices", "user:#{person.user_id}",
       "#{target.dns_label}:30101", :accepted},
      {"a host that is an address", "own", "#{target.dns_label}:30101", :accepted},
      {"every device a link brings", Render.address(one), "link:#{partner}/*:5435", :accepted}
    ]

    # After a device is made for a test, every place is still found: a device
    # by its name, where one made in its name would not be at its address; a
    # link's by its label; and the gateway, where nothing is open, and where
    # everything would be at a device made in its name.
    found =
      Enum.map(
        local,
        &{"a made device, to a device", "ghostbox", "#{&1.dns_label}:30102", :accepted}
      ) ++
        Enum.map(guests, &{"a made device, to a device a link brings", "ghostbox", &1, :accepted}) ++
        [{"a made device, to the gateway", "ghostbox", "#{gateway.dns_label}:30100", :denied}]

    # A device a link brings has an address in the organization's prefix, and
    # no range names it: on the ports open at the links' devices alone, there
    # is no way to anything the whole prefix names.
    brought =
      for port <- [5435, 6001], target <- ["[#{whole}]", "all"] do
        {"a device, to a range a link's device is in", Render.address(one), "#{target}:#{port}",
         :denied}
      end

    # Two tests in a row: the device made for the first is in the range the
    # second names, and is not there any more.
    in_a_row = [
      {"a device, to a tag nothing carries", Render.address(one), "tag:ghost:30103", :accepted},
      {"a device, to the whole prefix, in the test after", Render.address(one), "all:30103",
       :denied}
    ]

    cells =
      for {kind, source, target, answer} <- made ++ read ++ brought ++ in_a_row ++ found do
        %{kind: kind, source: source, target: target, accepted?: answer == :accepted}
      end

    policy =
      Policies.get(organization).raw_policy
      |> Jason.decode!()
      |> Map.update!("acls", &(&1 ++ rules))
      |> Map.update!("grants", &(&1 ++ grants))
      |> Map.update!(
        "hosts",
        &Map.merge(&1, %{
          "own" => Render.address(own),
          "nowhere" => nowhere_too,
          "all" => whole
        })
      )
      |> Map.update!("tagOwners", &Map.put(&1, "tag:ghost", ["*"]))

    tests = fn way ->
      for cell <- cells do
        side = if cell.accepted? == (way == :right), do: "accept", else: "deny"
        %{"src" => cell.source, "proto" => "tcp", side => [cell.target]}
      end
    end

    %{
      network: network,
      credential: credential,
      places: places,
      cells: cells,
      found: length(found),
      right: Jason.encode!(Map.put(policy, "tests", tests.(:right))),
      wrong: Jason.encode!(Map.put(policy, "tests", tests.(:wrong)))
    }
  end

  # The providers whose links bring devices, the one that brings most first.
  defp providers(places, links) do
    places
    |> Enum.filter(& &1.link_id)
    |> Enum.frequencies_by(&links[&1.link_id].provider_slug)
    |> Enum.sort_by(fn {slug, count} -> {-count, slug} end)
    |> Enum.map(&elem(&1, 0))
  end

  defp said(message) do
    cond do
      String.ends_with?(message, "to be denied, but it was accepted") -> :accepted
      String.ends_with?(message, "to be accepted, but it was denied") -> :denied
    end
  end

  defp whole(%Network{overlay_prefix: %Postgrex.INET{address: address, netmask: length}}),
    do: "#{:inet.ntoa(address)}/#{length}"

  defp free(network, index) do
    %Postgrex.INET{address: address} = Prefix.address(network.overlay_prefix, index)
    address |> :inet.ntoa() |> to_string()
  end

  # The id the tester gives the person it makes for a handle no member has.
  defp made_id(handle) do
    <<a::32, b::16, c::16, d::16, e::48, _rest::binary>> =
      :crypto.hash(:sha256, "6net:test:" <> handle)

    Enum.map_join([{a, 8}, {b, 4}, {c, 4}, {d, 4}, {e, 12}], "-", fn {part, width} ->
      part |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(width, "0")
    end)
  end

  # ── What the tester read ──────────────────────────────────────────────────

  # How many times the tester worked out an address, and how many places
  # each test's compile was given, in order. The compiler works addresses
  # out too, so who called is asked.
  defp reads(run) do
    calls = TracedCalls.during([{Prefix, :address, 2}, {Compiler, :compile, 2}], run)

    read =
      Enum.count(calls, &match?(%{function: {Prefix, :address, 2}, caller: {Tester, _, _}}, &1))

    given =
      for %{function: {Compiler, :compile, 2}, arguments: [_policy, opts]} <- calls,
          do: length(opts.grants)

    {read, given}
  end
end
