defmodule Sixnet.Overlay.PolicyTestsTouchingTest do
  @moduledoc """
  A policy's tests are answered from the edges at each test's source, and a
  save builds no others.

  A test asks whether there is an edge from one of its source's addresses to
  one of a target's. `Sixnet.Overlay.Policy.Tester` asks the compiler for the
  edges at the source's addresses and no other
  (`Sixnet.Overlay.Policy.Compiler.compile/2`, `:touching`), and
  `Sixnet.Overlay.Policies.set/4` checks a policy without counting its edges,
  which `validate/2` alone does. Before, each test built every pair of
  devices the policy's rules name, and a save built them once more to count
  them and threw the count away.

  The set is of strings, and so is the question a test asks of an edge. They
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

  alias Sixnet.GeneratedInstallation
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Policies
  alias Sixnet.Overlay.Policy.Compiler
  alias Sixnet.Overlay.Policy.Validator
  alias Sixnet.Overlay.Prefix
  alias Sixnet.Overlay.Render
  alias Sixnet.Repo

  @moduletag timeout: 300_000

  test "every kind of source is answered as the whole compile answers it, both ways round" do
    asked = asked(GeneratedInstallation.build(7))
    %{network: network, cells: cells} = asked

    # Written as they are, every test passes.
    compiled =
      compiles(fn -> send(self(), {:answer, Policies.validate(network, asked.right)}) end)

    assert_received {:answer, {:ok, answer}}
    assert answer.tests_passed == length(cells)

    # One compile for each test, for its source's addresses, and one of every
    # edge, which is the count.
    {tests, [{nil, policy, opts, every}]} = Enum.split(compiled, length(cells))
    assert answer.compiled_rules == length(every)
    assert every == Compiler.compile(policy, opts)

    stored = MapSet.new(asked.places, &cidr/1)

    for {{set, policy, opts, edges}, cell} <- Enum.zip(tests, cells) do
      assert %MapSet{} = set, "#{cell.kind}: its compile was asked for every edge"

      # The set is of the strings an edge is written with: the address of a
      # place the test was given, or of one it made.
      written = MapSet.new(opts.grants, &cidr/1)
      assert MapSet.subset?(set, written), "#{cell.kind}: #{inspect(set)}"
      assert MapSet.subset?(set, stored) == not cell.synthesised?, cell.kind

      case cell.addresses do
        :one -> assert MapSet.size(set) == 1, cell.kind
        :several -> assert MapSet.size(set) > 1, cell.kind
      end

      # The edges from the source are the whole compile's, as many times
      # each. An edge is from the source by the same string or not at all:
      # no address of the set is written another way in an edge.
      whole = Compiler.compile(policy, Map.delete(opts, :touching))
      from = fn edges -> edges |> Enum.filter(&(elem(&1, 0) in set)) |> Enum.sort() end
      inside = MapSet.new(set, &parsed/1)

      assert from.(edges) == from.(whole), cell.kind
      assert from.(whole) == whole |> Enum.filter(&(parsed(elem(&1, 0)) in inside)) |> Enum.sort()

      # And nothing was built that has neither end at the source.
      assert Enum.all?(edges, fn {src, dst, _proto, _range} -> src in set or dst in set end)
      if cell.addresses == :one, do: assert(length(edges) < length(whole), cell.kind)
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

  # The saving is the save's to keep. A save that counted its edges again, or
  # a tester that stopped asking, would answer the same and build every pair,
  # and no test of what a save answers would notice.
  test "a save compiles once for each test, for that test's source, and never every edge" do
    asked = asked(GeneratedInstallation.build(8))
    %{network: network, credential: credential, cells: cells} = asked
    path = "/networks/#{network.id}/policy"
    before = Policies.get(network.id)

    saved =
      compiles(fn ->
        answer = call!(credential, :put, path, 200, %{policy: asked.right})
        assert answer["tests_passed"] == length(cells)
        assert answer["revision"] == before.revision + 1
        send(self(), {:warnings, answer["warnings"]})
      end)

    # What a save answers beside that is what the check answers: the
    # warnings, which here are of the gateway being named.
    assert_received {:warnings, [_ | _] = warnings}

    assert length(saved) == length(cells)
    assert Enum.all?(saved, fn {set, _policy, _opts, _edges} -> is_struct(set, MapSet) end)
    assert Policies.get(network.id).raw_policy == asked.right

    # A save that is refused built no more, and stored nothing.
    refused =
      compiles(fn ->
        answer = call!(credential, :put, path, 422, %{policy: asked.wrong})
        assert length(answer["diagnostics"]) == length(cells)
      end)

    assert length(refused) == length(cells)
    assert Enum.all?(refused, fn {set, _policy, _opts, _edges} -> is_struct(set, MapSet) end)
    assert Policies.get(network.id).raw_policy == asked.right

    # Whoever asks without saving is told how many edges there are, and that
    # is the one compile of them all.
    checked =
      compiles(fn ->
        answer = call!(credential, :post, path <> "/validate", 200, %{policy: asked.right})
        assert answer["tests_passed"] == length(cells)
        assert answer["warnings"] == warnings
        send(self(), {:count, answer["compiled_rules"]})
      end)

    assert_received {:count, count}
    assert [{nil, _policy, _opts, every}] = Enum.drop(checked, length(cells))
    assert count == length(every)
  end

  # A count, not a time: what a test builds grows with the devices there are,
  # not with the pairs of them.
  test "under a rule from everybody to everybody a test builds two edges for every other device" do
    asked = asked(GeneratedInstallation.build(9))
    %{network: network, credential: credential, one: one, target: target} = asked

    text =
      Jason.encode!(%{
        "acls" => [%{"action" => "accept", "proto" => "tcp", "src" => ["*"], "dst" => ["*:22"]}],
        "tests" => [%{"src" => Render.address(one), "accept" => ["#{target.dns_label}:22"]}]
      })

    assert [{set, _policy, opts, edges}] =
             compiles(fn ->
               call!(credential, :put, "/networks/#{network.id}/policy", 200, %{policy: text})
             end)

    assert set == MapSet.new([cidr(one)])

    gateways = for service <- opts.services, service.kind == :gateway, do: service.node_id
    devices = Enum.reject(opts.grants, &(&1.node_id in gateways or not is_nil(&1.link_id)))
    count = length(devices)
    assert count > 20
    assert length(edges) == 2 * (count - 1)

    assert {:ok, %{compiled_rules: every}} = Policies.validate(network, text)
    assert every == count * (count - 1)
  end

  # ── The question ──────────────────────────────────────────────────────────

  # `acme`'s policy with seven rules more, each on a port no other rule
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

    # A person with several devices, of which one is named by a rule.
    {person, [own | others]} =
      local
      |> Enum.filter(&claims[&1.node_id][:user_id])
      |> Enum.group_by(&claims[&1.node_id])
      |> Enum.find(fn {_person, own} -> length(own) > 2 end)

    assert others != [] and person.handle

    tagged = Enum.filter(local, &("tag:db" in &1.tags))
    assert length(tagged) > 1

    # Two addresses no device has.
    top = places |> Enum.map(& &1.host_index) |> Enum.max()
    [nowhere, nowhere_too] = for n <- [1000, 1001], do: free(network, top + n)
    nobody = "user:#{Ecto.UUID.generate()}"

    to = fn port -> "#{target.dns_label}:#{port}" end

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
      rule.(["autogroup:member"], 30_007)
    ]

    # {kind, source, the port of the rule asked about, the answer}
    one_address = [
      {"an address", Render.address(one), 30_001, :accepted},
      {"another address", Render.address(outside), 30_001, :denied},
      {"a device by name", hd(tagged).dns_label, 30_006, :accepted},
      {"a device by name, of another's rule", hd(tagged).dns_label, 30_001, :denied}
    ]

    several = [
      {"a prefix, through one address in it", ring, 30_001, :accepted},
      {"a host that is a prefix, through one address in it", "ring", 30_001, :accepted},
      {"the whole prefix, through one address in it", whole(network), 30_001, :accepted},
      {"a prefix the address is not in", around(outside, 124), 30_001, :denied},
      {"a host that is a prefix the address is not in", "far", 30_001, :denied},
      {"a person, through one of their devices", "user:#{person.user_id}", 30_002, :accepted},
      {"a person by handle, through one of their devices", person.handle, 30_002, :accepted},
      {"a person, none of whose devices it is", "user:#{person.user_id}", 30_001, :denied},
      {"a tag", "tag:db", 30_006, :accepted},
      {"a tag, of another's rule", "tag:db", 30_003, :denied}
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
      Policies.get(organization).raw_policy
      |> Jason.decode!()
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
      cells: cells,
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

  # Each call of `Compiler.compile/2` in order: what it was given as
  # `:touching`, its policy without the tests, its options, and the edges it
  # returned.
  defp compiles(run) do
    test = self()
    # A process is not sent the trace of its own calls, so another keeps them.
    tracer = spawn_link(fn -> keep_calls(test, []) end)
    target = {Compiler, :compile, 2}
    Code.ensure_loaded!(Compiler)
    assert :erlang.trace_pattern(target, [{:_, [], [{:return_trace}]}], []) == 1
    :erlang.trace(self(), true, [:call, {:tracer, tracer}])

    try do
      run.()
    after
      :erlang.trace(self(), false, [:call])
      :erlang.trace_pattern(target, false, [])
    end

    delivery = :erlang.trace_delivered(self())
    assert_receive {:trace_delivered, _pid, ^delivery}
    send(tracer, :calls)
    assert_receive {:calls, calls}
    calls
  end

  defp keep_calls(test, calls) do
    receive do
      {:trace, _pid, :call, {Compiler, :compile, [policy, opts]}} ->
        asked = {Map.get(opts, :touching), Map.delete(policy, "tests"), opts, nil}
        keep_calls(test, [asked | calls])

      {:trace, _pid, :return_from, {Compiler, :compile, 2}, edges} ->
        [{set, policy, opts, nil} | earlier] = calls
        keep_calls(test, [{set, policy, opts, edges} | earlier])

      :calls ->
        send(test, {:calls, Enum.reverse(calls)})
    end
  end
end
