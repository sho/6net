defmodule Sixnet.Overlay.PolicyTestsTouchingTest do
  @moduledoc """
  A policy's tests are answered as the edges from each test's source would
  answer them, and neither a save nor a check builds an edge.

  A test asks whether a rule opens a port from one of its source's addresses to
  one of a target's. `Sixnet.Overlay.Policy.Tester` has the compiler read the
  policy and the organization once (`Sixnet.Overlay.Policy.Compiler.prepare/2`)
  and asks it, for each test, what is open from the source's addresses to the
  targets' (`opened_from/4`). `Sixnet.Overlay.Policies.set/4` checks a policy
  without counting its edges, which `validate/3` alone does (`count/2`).

  The addresses are strings, and so are those of an edge. They
  have to be the same strings for every way a test can name its source: a
  prefix or a host that is one names the devices inside it, a person names
  each device they have, and a source nothing has yet is a device made for
  the test. If the set were ever the source as it is written, or one address
  of several, a test that expects a deny would pass where the policy accepts:
  so each of those is asked here with an answer that hangs on one address,
  and asked both ways round.
  """

  use SixnetWeb.ConnCase, async: false

  import SixnetWeb.ApiHelpers

  alias Sixnet.CountedRules
  alias Sixnet.GeneratedInstallation
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Policies
  alias Sixnet.Overlay.Policy.Compiler
  alias Sixnet.Overlay.Policy.Tester
  alias Sixnet.Overlay.Policy.Validator
  alias Sixnet.Overlay.Prefix
  alias Sixnet.Overlay.Render
  alias Sixnet.Repo
  alias Sixnet.TracedCalls

  @moduletag timeout: 300_000

  test "every kind of source is answered as the whole compile answers it, both ways round" do
    asked = asked(GeneratedInstallation.build(7))
    %{network: network, cells: cells} = asked

    # Written as they are, every test passes.
    compiled =
      questions(fn -> send(self(), {:answer, Policies.validate(network, asked.right)}) end)

    assert_received {:answer, {:ok, answer}}
    assert answer.tests_passed == length(cells)

    # One question for each test, from its source's addresses, and no edge:
    # the count is of what the rules come to.
    %{policy: policy, opts: opts, asked: tests, compiled: 0, counted: [count]} = compiled
    assert length(tests) == length(cells)
    assert answer.compiled_rules == count
    assert count == CountedRules.count(policy, opts)

    stored = MapSet.new(asked.places, &cidr/1)

    for {test, cell} <- Enum.zip(tests, cells) do
      # The set is of the strings an edge is written with: the address of a
      # place the test was given, or of one it made.
      written = MapSet.new(test.opts.grants, &cidr/1)
      assert MapSet.subset?(test.from, written), "#{cell.kind}: #{inspect(test.from)}"
      assert MapSet.subset?(test.from, stored) == not cell.synthesised?, cell.kind

      case cell.addresses do
        :one -> assert MapSet.size(test.from) == 1, cell.kind
        :several -> assert MapSet.size(test.from) > 1, cell.kind
      end

      # The whole compile's edges from the source, to the target, on its port:
      # there is one where the answer is that there is. An edge is from the
      # source by the same string or not at all: no address of the set is
      # written another way in an edge.
      whole = Compiler.compile(policy, test.opts)
      inside = MapSet.new(test.from, &parsed/1)
      [port] = test.ports

      from = Enum.filter(whole, &(elem(&1, 0) in test.from))
      assert from == Enum.filter(whole, &(parsed(elem(&1, 0)) in inside)), cell.kind

      through =
        for {_src, dst, proto, {first, last}} <- from,
            dst in test.to and proto in [nil, 6] and port in first..last,
            uniq: true,
            do: dst

      open =
        for {ranges, at} <- test.opened,
            Enum.any?(ranges, fn {first, last} -> port in first..last end),
            dst <- at,
            do: dst

      assert Enum.sort(open) == Enum.sort(through), cell.kind
      assert open != [] == cell.accepted?, cell.kind
    end

    # Written the other way round, every test fails, in order, and says the
    # answer: an accept that holds through one address of a prefix is a deny
    # that fails through it.
    assert {:error, {:invalid_policy, failures}} = Policies.validate(network, asked.wrong)

    expected =
      for {cell, at} <- Enum.with_index(cells) do
        if cell.accepted?,
          do: {"$.tests[#{at}].deny", :accepted},
          else: {"$.tests[#{at}].accept", :denied}
      end

    assert Enum.map(failures, &{&1.path, said(&1.message)}) == expected

    # Not an empty question: both answers, and each kind of source the set
    # could be wrong for.
    assert Enum.any?(cells, &(&1.accepted? and &1.addresses == :several))
    assert Enum.any?(cells, &(not &1.accepted? and &1.addresses == :several))
    assert Enum.any?(cells, &(&1.accepted? and &1.synthesised?))
    assert Enum.any?(cells, &(not &1.accepted? and &1.synthesised?))
  end

  # The saving is the save's to keep. One that counted its edges, or built
  # them, would answer the same, and no test of what a save answers would
  # notice.
  test "a save reads the organization once, asks once for each test, and builds no edge" do
    asked = asked(GeneratedInstallation.build(8))
    %{network: network, credential: credential, cells: cells} = asked
    path = "/networks/#{network.id}/policy"
    before = Policies.get(network.id)

    saved =
      questions(fn ->
        answer = call!(credential, :put, path, 200, %{policy: asked.right})
        assert answer["tests_passed"] == length(cells)
        assert answer["revision"] == before.revision + 1
        send(self(), {:warnings, answer["warnings"]})
      end)

    # What a save answers beside that is what the check answers: the
    # warnings, which here are of the gateway being named.
    assert_received {:warnings, [_ | _] = warnings}

    assert %{compiled: 0, counted: []} = saved
    assert length(saved.asked) == length(cells)
    assert Policies.get(network.id).raw_policy == asked.right

    # A save that is refused built none either, and stored nothing.
    refused =
      questions(fn ->
        answer = call!(credential, :put, path, 422, %{policy: asked.wrong})
        assert length(answer["diagnostics"]) == length(cells)
      end)

    assert %{compiled: 0, counted: []} = refused
    assert length(refused.asked) == length(cells)
    assert Policies.get(network.id).raw_policy == asked.right

    # Whoever asks without saving is told how many edges there are, and they
    # are counted and not built.
    checked =
      questions(fn ->
        answer = call!(credential, :post, path <> "/validate", 200, %{policy: asked.right})
        assert answer["tests_passed"] == length(cells)
        assert answer["warnings"] == warnings
        send(self(), {:count, answer["compiled_rules"]})
      end)

    assert_received {:count, count}
    assert %{compiled: 0, counted: [^count]} = checked
    assert length(checked.asked) == length(cells)
  end

  test "under a rule from everybody to everybody every pair of devices is counted" do
    asked = asked(GeneratedInstallation.build(9))
    %{network: network, one: one, target: target} = asked

    text =
      Jason.encode!(%{
        "acls" => [%{"action" => "accept", "proto" => "tcp", "src" => ["*"], "dst" => ["*:22"]}],
        "tests" => [%{"src" => Render.address(one), "accept" => ["#{target.dns_label}:22"]}]
      })

    asked = questions(fn -> send(self(), {:answer, Policies.validate(network, text)}) end)
    assert_received {:answer, {:ok, %{compiled_rules: every}}}

    gateways = for service <- asked.opts.services, service.kind == :gateway, do: service.node_id

    devices =
      Enum.reject(asked.opts.grants, &(&1.node_id in gateways or not is_nil(&1.link_id)))

    count = length(devices)
    assert count > 20
    assert every == count * (count - 1)
  end

  # A test asks once for all its targets, of the addresses and the ports they
  # name: a target left out of that would be denied whatever the policy says. So the cells are asked again, every
  # source's in one test, and each target is answered as it is alone.
  test "a test of several targets answers each as a test of it alone does" do
    %{network: network, cells: cells, policy: policy} = asked(GeneratedInstallation.build(11))

    together =
      cells
      |> Enum.group_by(& &1.source)
      |> Enum.filter(fn {_source, cells} -> length(cells) > 1 end)
      |> Enum.sort()

    tests = fn way ->
      for {source, cells} <- together do
        {accepted, denied} = Enum.split_with(cells, & &1.accepted?)
        {accept, deny} = if way == :right, do: {accepted, denied}, else: {denied, accepted}

        %{"src" => source, "proto" => "tcp"}
        |> Map.merge(%{
          "accept" => Enum.map(accept, & &1.target),
          "deny" => Enum.map(deny, & &1.target)
        })
        |> Map.reject(fn {_key, value} -> value == [] end)
      end
    end

    text = fn way -> Jason.encode!(Map.put(policy, "tests", tests.(way))) end

    assert {:ok, %{tests_passed: passed}} = Policies.validate(network, text.(:right))
    assert passed == length(together)

    # The other way round every target fails, in the order a test's are
    # asked, and says its own answer.
    assert {:error, {:invalid_policy, failures}} = Policies.validate(network, text.(:wrong))

    expected =
      for {{_source, cells}, at} <- Enum.with_index(together),
          {denied, accepted} = Enum.split_with(cells, &(not &1.accepted?)),
          {cell, side, answer} <-
            Enum.map(denied, &{&1, "accept", :denied}) ++
              Enum.map(accepted, &{&1, "deny", :accepted}) do
        {"$.tests[#{at}].#{side}", answer, cell.target}
      end

    told =
      for failure <- failures do
        [_, target] = Regex.run(~r/ -> (.+) \(proto /, failure.message)
        {failure.path, said(failure.message), target}
      end

    assert told == expected

    # Not an empty question: tests of several targets at several devices,
    # with both answers in one test.
    at = fn cell -> String.replace(cell.target, ~r/:\d+$/, "") end

    assert Enum.count(together, fn {_source, cells} -> length(Enum.uniq_by(cells, at)) > 1 end) >
             1

    assert Enum.any?(together, fn {_source, cells} ->
             Enum.any?(cells, & &1.accepted?) and not Enum.all?(cells, & &1.accepted?)
           end)
  end

  # A count, not a time, and not of calls: of the work done, as the VM counts
  # it. Every target is answered from one asking, so one more target costs no
  # reading of the rules, and nothing for each device its source names.
  test "what one more target costs does not grow with the devices of its test" do
    %{network: network, target: target} = asked(GeneratedInstallation.build(10))

    # From every device, under a rule from everybody to everybody, to one
    # device on ports nothing opens.
    cost = fn targets ->
      text =
        Jason.encode!(%{
          "acls" => [%{"action" => "accept", "proto" => "tcp", "src" => ["*"], "dst" => ["*:22"]}],
          "tests" => [
            %{
              "src" => whole(network),
              "deny" => for(port <- 1..targets, do: "#{target.dns_label}:#{1000 + port}")
            }
          ]
        })

      calls =
        TracedCalls.during([{Tester, :run, 3}], fn ->
          assert {:ok, %{tests_passed: 1}} = Policies.validate(network, text)
        end)

      [%{arguments: [parsed, _network, opts]}] = calls

      {:reductions, before} = Process.info(self(), :reductions)
      assert {:ok, 1} = Tester.run(parsed, network, opts)
      {:reductions, later} = Process.info(self(), :reductions)
      later - before
    end

    # Two hundred targets more, of one device.
    assert (cost.(400) - cost.(200)) / 200 < 200
  end

  # Both answers and both sides of a test, in each arrangement of them. Each
  # target is answered for itself when it alone is written the other way.
  test "each target is answered for itself, however many a test accepts and denies" do
    %{network: network, policy: policy, one: one, target: target, own: own} =
      asked(GeneratedInstallation.build(12))

    # `one` reaches the first on 30001 and the second on 30008, and neither
    # on the other's port.
    open = ["#{target.dns_label}:30001", "#{own.dns_label}:30008"]
    shut = ["#{target.dns_label}:30008", "#{own.dns_label}:30001"]

    text = fn accept, deny ->
      test =
        Map.reject(
          %{"src" => Render.address(one), "proto" => "tcp", "accept" => accept, "deny" => deny},
          fn {_side, targets} -> targets == [] end
        )

      Jason.encode!(Map.put(policy, "tests", [test]))
    end

    shapes = [
      {"two accepted and none denied", open, []},
      {"two accepted and one denied", open, Enum.take(shut, 1)},
      {"two denied", [], shut},
      {"two denied, and two accepted at the same devices", open, shut}
    ]

    for {shape, accept, deny} <- shapes do
      assert {:ok, %{tests_passed: 1}} = Policies.validate(network, text.(accept, deny)), shape

      for raw <- accept ++ deny do
        {accept, deny, side, answer} =
          if raw in accept,
            do: {accept -- [raw], deny ++ [raw], "deny", :accepted},
            else: {accept ++ [raw], deny -- [raw], "accept", :denied}

        assert {:error, {:invalid_policy, [failure]}} =
                 Policies.validate(network, text.(accept, deny))

        assert {failure.path, said(failure.message)} == {"$.tests[0].#{side}", answer}, shape
        assert failure.message =~ " -> #{raw} (proto ", shape
      end
    end
  end

  # ── The question ──────────────────────────────────────────────────────────

  # `acme`'s policy with nine rules more, each on a port no other rule
  # names, and a test for every kind of source: `cells`, each with whether it
  # is accepted. `right` is the policy with every test written as its answer
  # is, and `wrong` with every one written the other way.
  defp asked(installation) do
    organization = installation.organizations.acme
    network = Repo.get!(Network, organization)
    input = GeneratedInstallation.policy_input()
    claims = Map.fetch!(input.claims, organization)

    places =
      input.grants
      |> Enum.filter(&(&1.organization_id == organization and &1.status == :active))
      |> Enum.sort_by(& &1.host_index)

    local = Enum.filter(places, &(is_nil(&1.link_id) and &1.node_id != installation.gateway_node))
    machines = Enum.reject(local, &(claims[&1.node_id][:user_id] || &1.tags != []))

    # A machine, the others around it, one that is not and has others around
    # it too, and the device every rule here is to.
    [one, target | _] = machines
    ring = around(one, 124)
    several? = fn prefix -> Enum.count(local, &inside?(prefix, &1)) > 1 end

    outside =
      Enum.find(
        machines,
        &(&1 != target and not inside?(ring, &1) and several?.(around(&1, 124)))
      )

    assert several?.(ring)

    # A person with several devices, of which one is named by a rule: one of
    # `group:eng`, whom `acme`'s own rule to `autogroup:self` is from.
    stored = Jason.decode!(Policies.get(organization).raw_policy)
    engineers = stored["groups"]["group:eng"]

    {person, [own | others]} =
      local
      |> Enum.filter(&claims[&1.node_id][:user_id])
      |> Enum.group_by(&claims[&1.node_id])
      |> Enum.find(fn {person, own} -> length(own) > 2 and person.handle in engineers end)

    assert others != []

    tagged = Enum.filter(local, &("tag:db" in &1.tags))
    assert length(tagged) > 1

    # Two addresses no device has.
    top = places |> Enum.map(& &1.host_index) |> Enum.max()
    [nowhere, nowhere_too] = for n <- [1000, 1001], do: free(network, top + n)
    nobody = "user:#{Ecto.UUID.generate()}"

    # To the device every rule here is to, or to another, or to a person's
    # devices, or to a range.
    to = fn
      {"user:" <> _ = person, port} -> "#{person}:#{port}"
      {range, port} when is_binary(range) -> "[#{range}]:#{port}"
      {place, port} -> "#{place.dns_label}:#{port}"
      port -> "#{target.dns_label}:#{port}"
    end

    rule = fn src, port ->
      %{"action" => "accept", "proto" => "tcp", "src" => src, "dst" => [to.(port)]}
    end

    rules = [
      rule.([Render.address(one)], 30_001),
      rule.([Render.address(own)], 30_002),
      rule.(["tag:nothing"], 30_003),
      rule.(["nobody@example.com"], 30_004),
      rule.([nowhere, "nowhere"], 30_005),
      rule.(["tag:db"], 30_006),
      rule.(["autogroup:member"], 30_007),
      # To one device of the person each, on a port of its own.
      %{rule.([Render.address(one)], 30_008) | "dst" => [to.({own, 30_008})]},
      %{rule.([Render.address(one)], 30_009) | "dst" => [to.({hd(others), 30_009})]}
    ]

    # {kind, source, the port of the rule asked about, the answer}
    one_address = [
      {"an address", Render.address(one), 30_001, :accepted},
      {"another address", Render.address(outside), 30_001, :denied},
      {"a device by name", hd(tagged).dns_label, 30_006, :accepted},
      {"a device by name, of another's rule", hd(tagged).dns_label, 30_001, :denied},
      # `acme`'s own rule from `group:eng` to `autogroup:self`: an edge
      # between two devices of one person and no other.
      {"a person's device, to another of their own", Render.address(own), {hd(others), 21_000},
       :accepted},
      {"a person's device, to nobody's, on that port", Render.address(own), 21_000, :denied},
      # A device two rules are from, asked by the second.
      {"a person's device, as a member", Render.address(own), 30_007, :accepted},
      # The only edge on the port is to this device, and the range it asks
      # about has it inside: an edge to the source is not one from it.
      {"a device, to a range it is in itself", Render.address(target),
       {around(target, 124), 30_001}, :denied},
      # A target of several addresses, open at one of them on one port and at
      # another on another: whichever comes first, one answer hangs on the
      # other.
      {"a device, to a person through one of their devices", Render.address(one),
       {"user:#{person.user_id}", 30_008}, :accepted},
      {"a device, to a person through another of their devices", Render.address(one),
       {"user:#{person.user_id}", 30_009}, :accepted},
      {"a device, to a person none of whose devices it is", Render.address(one),
       {"user:#{person.user_id}", 30_001}, :denied},
      # A second target this source is denied, so that its cells together
      # are a test that denies two and accepts others.
      {"a device, to one its rule on that port is not to", Render.address(one), {own, 30_001},
       :denied}
    ]

    several = [
      {"a prefix, through one address in it", ring, 30_001, :accepted},
      {"a host that is a prefix, through one address in it", "ring", 30_001, :accepted},
      {"the whole prefix, through one address in it", whole(network), 30_001, :accepted},
      # A second target each of these is accepted at through that address: so
      # that their cells together, turned over, are a test that denies two,
      # each through one address of many.
      {"a prefix, through one address in it, to another device", ring, {own, 30_008}, :accepted},
      {"the whole prefix, through one address in it, to another device", whole(network),
       {own, 30_008}, :accepted},
      {"a prefix the address is not in", around(outside, 124), 30_001, :denied},
      {"a host that is a prefix the address is not in", "far", 30_001, :denied},
      {"a person, through one of their devices", "user:#{person.user_id}", 30_002, :accepted},
      {"a person by handle, through one of their devices", person.handle, 30_002, :accepted},
      {"a person, none of whose devices it is", "user:#{person.user_id}", 30_001, :denied},
      {"a tag", "tag:db", 30_006, :accepted},
      {"a tag, of another's rule", "tag:db", 30_003, :denied},
      {"a person, to one of their own devices", "user:#{person.user_id}", {hd(others), 21_000},
       :accepted}
    ]

    synthesised = [
      {"a tag nothing carries", "tag:nothing", 30_003, :accepted},
      {"a tag nothing carries, of another's rule", "tag:nothing", 30_006, :denied},
      {"a handle nobody has", "nobody@example.com", 30_004, :accepted},
      {"a handle nobody has, as a person's device", "nobody@example.com", 30_007, :accepted},
      {"a person nobody is", nobody, 30_007, :accepted},
      {"a person nobody is, of another's rule", nobody, 30_004, :denied},
      {"an address nobody has", nowhere, 30_005, :accepted},
      {"a host that is an address nobody has", "nowhere", 30_005, :accepted},
      {"an address nobody has, of another's rule", nowhere, 30_001, :denied}
    ]

    cells =
      for {rows, addresses, synthesised?} <- [
            {one_address, :one, false},
            {several, :several, false},
            {synthesised, :one, true}
          ],
          {kind, source, port, answer} <- rows do
        %{
          kind: kind,
          source: source,
          target: to.(port),
          accepted?: answer == :accepted,
          addresses: addresses,
          synthesised?: synthesised?
        }
      end

    policy =
      stored
      |> Map.update!("acls", &(&1 ++ rules))
      |> Map.update!("tagOwners", &Map.put(&1, "tag:nothing", ["*"]))
      |> Map.update!("hosts", fn hosts ->
        Map.merge(hosts, %{
          "ring" => ring,
          "far" => around(outside, 124),
          "nowhere" => nowhere_too
        })
      end)

    tests = fn way ->
      for cell <- cells do
        side = if cell.accepted? == (way == :right), do: "accept", else: "deny"
        %{"src" => cell.source, "proto" => "tcp", side => [cell.target]}
      end
    end

    %{
      network: network,
      credential: Map.fetch!(installation.credentials, organization),
      places: places,
      one: one,
      target: target,
      own: own,
      cells: cells,
      policy: policy,
      right: Jason.encode!(Map.put(policy, "tests", tests.(:right))),
      wrong: Jason.encode!(Map.put(policy, "tests", tests.(:wrong)))
    }
  end

  defp said(message) do
    cond do
      String.ends_with?(message, "to be denied, but it was accepted") -> :accepted
      String.ends_with?(message, "to be accepted, but it was denied") -> :denied
    end
  end

  # ── Addresses ─────────────────────────────────────────────────────────────

  # A place's address as an edge writes it.
  defp cidr(place), do: Render.address(place) <> "/128"

  defp parsed(cidr) do
    {:ok, address, 128} = Validator.parse_ipv6_cidr(cidr)
    address
  end

  defp whole(%Network{overlay_prefix: %Postgrex.INET{address: address, netmask: length}}),
    do: "#{:inet.ntoa(address)}/#{length}"

  defp free(network, index) do
    %Postgrex.INET{address: address} = Prefix.address(network.overlay_prefix, index)
    address |> :inet.ntoa() |> to_string()
  end

  # The prefix of `length` bits a place's address is in.
  defp around(place, length) do
    {:ok, address, 128} = Validator.parse_ipv6_cidr(Render.address(place))
    bits = for group <- Tuple.to_list(address), into: <<>>, do: <<group::16>>
    <<head::bitstring-size(^length), _rest::bitstring>> = bits
    masked = <<head::bitstring, 0::size(128 - length)>>
    "#{:inet.ntoa(List.to_tuple(for <<group::16 <- masked>>, do: group))}/#{length}"
  end

  defp inside?(prefix, place) do
    {:ok, network, length} = Validator.parse_ipv6_cidr(prefix)
    {:ok, address, 128} = Validator.parse_ipv6_cidr(Render.address(place))
    Validator.cidr_contains?(network, length, address)
  end

  # ── What the compiler was asked ───────────────────────────────────────────

  # What a run asked of the compiler: the policy without its tests and the
  # options, as its one `prepare/2` was given them; each `opened_from/4` in
  # order, with the options as they are with that test's devices, what was asked
  # and what was answered; what each `count/2` came to; and how many times the
  # edges were compiled.
  defp questions(run) do
    calls =
      TracedCalls.during(
        [
          {Compiler, :prepare, 2},
          {Compiler, :opened_from, 4},
          {Compiler, :count, 2},
          {Compiler, :compile, 2}
        ],
        run
      )

    of = fn name -> Enum.filter(calls, &(elem(&1.function, 1) == name)) end

    # An organization is read once, however many tests there are.
    [%{arguments: [policy, opts]}] = of.(:prepare)

    asked =
      for %{arguments: [_prepared, made, asked, _step], returned: opened} <- of.(:opened_from) do
        opts =
          opts
          |> Map.update!(:grants, &(made.grants ++ &1))
          |> Map.update!(:claims, &Map.merge(&1, made.claims))

        Map.merge(asked, %{opts: opts, opened: opened})
      end

    %{
      policy: Map.delete(policy, "tests"),
      opts: opts,
      asked: asked,
      counted: Enum.map(of.(:count), & &1.returned),
      compiled: length(of.(:compile))
    }
  end
end
