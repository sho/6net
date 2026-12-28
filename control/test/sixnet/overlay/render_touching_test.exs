defmodule Sixnet.Overlay.RenderTouchingTest do
  @moduledoc """
  A render compiles the edges it keeps and no other, and keeps what it kept
  when it compiled them all.

  `Sixnet.Overlay.Render` keeps, of a policy's edges, those with an end at one
  of the node's own addresses. It tells the compiler which addresses those are
  (`Sixnet.Overlay.Policy.Compiler.compile/2`, `:touching`), and the compiler
  builds no pair with neither end among them. These tests hold the two to the
  same answer: for every node of a generated installation
  (`Sixnet.GeneratedInstallation`), what the renderer makes of the narrowed
  compile is, rule for rule and in the same order, what it makes of the whole
  compile with the other nodes' rules taken out.

  The whole compile is the comparison, not a stored answer, so the tests say
  nothing of what a selector covers. They say that narrowing changes nothing,
  whatever it covers. What the installation says of itself is checked first,
  so that the comparison is of something: each kind of selector has a device
  it covers and one it does not, and the gateway is named every way it can be
  and, as a destination, opened by none of them.
  """

  use SixnetWeb.ConnCase, async: false
  use Oban.Testing, repo: Sixnet.Repo

  alias Sixnet.GeneratedInstallation
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Policies
  alias Sixnet.Overlay.Policy.Compiler
  alias Sixnet.Overlay.Render
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Repo

  @moduletag timeout: 300_000

  for seed <- [1, 2] do
    test "every node's rules are those of the whole compile that touch it (seed #{seed})" do
      installation = GeneratedInstallation.build(unquote(seed))
      input = GeneratedInstallation.policy_input()
      whole = Render.filters_v2_for(input)

      # The installation has what it says: every kind of selector with a
      # device inside it and one outside.
      for kind <- installation.kinds do
        assert GeneratedInstallation.covers?(whole, kind, kind.covered),
               "#{kind.kind}, as #{kind.end}: no rule on #{kind.port} has #{kind.covered}"

        refute GeneratedInstallation.covers?(whole, kind, kind.uncovered),
               "#{kind.kind}, as #{kind.end}: a rule on #{kind.port} has #{kind.uncovered}"
      end

      # And the gateway, named every way it can be: what each rule opens,
      # which as a destination is never the gateway itself.
      for kind <- installation.gateway do
        for address <- kind.opened do
          assert GeneratedInstallation.covers?(whole, kind, address),
                 "#{kind.kind}, as #{kind.end}: no rule on #{kind.port} has #{address}"
        end

        for address <- kind.shut do
          refute GeneratedInstallation.covers?(whole, kind, address),
                 "#{kind.kind}, as #{kind.end}: a rule on #{kind.port} has #{address}"
        end
      end

      touched = same!(installation, input, whole)

      # Not an empty agreement: most nodes have rules, and a node with a place
      # in two organizations has rules at both addresses. The gateway that is
      # named has them at one: where it is the gateway. At its second place,
      # in `side`, it is a machine of the platform's that is not the gateway
      # there, and `side`'s policy gives nothing at it or from it.
      assert map_size(touched) > div(length(installation.nodes), 2)
      assert Enum.any?(touched, fn {_node, ends} -> MapSet.size(ends) > 1 end)
      assert MapSet.size(Map.fetch!(touched, installation.gateway_node)) == 1

      installation.later.()
      later = GeneratedInstallation.policy_input()
      later_whole = Render.filters_v2_for(later)
      assert later_whole != whole
      assert map_size(same!(installation, later, later_whole)) > 0
    end
  end

  test "a narrowed compile gives the edges that touch the set, as many times each, and no more" do
    installation = GeneratedInstallation.build(3)
    input = GeneratedInstallation.policy_input()

    for {organization, policy} <- input.policies do
      opts = opts(input, organization)
      every = Compiler.compile(policy, opts)

      sets = Enum.map(installation.nodes, &GeneratedInstallation.own_cidrs(input, &1))

      # One node's addresses, as a render asks. Then two nodes' at once, and
      # every node's at once, where an edge has both its ends in the set and is
      # still built once.
      pairs =
        sets |> Enum.chunk_every(2, 1, :discard) |> Enum.map(fn [a, b] -> MapSet.union(a, b) end)

      all = Enum.reduce(sets, MapSet.new(), &MapSet.union/2)

      for set <- sets ++ pairs ++ [all] do
        narrowed = Compiler.compile(policy, Map.put(opts, :touching, set))

        assert Enum.sort(narrowed) ==
                 every
                 |> Enum.filter(fn {src, dst, _proto, _range} -> src in set or dst in set end)
                 |> Enum.sort()
      end

      # Nothing named, nothing compiled; and no set at all is every edge.
      assert Compiler.compile(policy, Map.put(opts, :touching, MapSet.new())) == []
      assert Compiler.compile(policy, Map.put(opts, :touching, nil)) == every
    end
  end

  # A count, not a time: what is built for one node grows with the devices
  # there are, not with the pairs of them.
  test "a rule from everybody to everybody costs a node two edges for every other device" do
    installation = GeneratedInstallation.build(4)
    input = GeneratedInstallation.policy_input()
    organization = installation.organizations.acme
    opts = opts(input, organization)

    policy =
      parsed!(
        organization,
        ~s({"action": "accept", "proto": "tcp", "src": ["*"], "dst": ["*:22"]})
      )

    gateways = for service <- opts.services, service.kind == :gateway, do: service.node_id
    devices = Enum.reject(opts.grants, &(&1.node_id in gateways or not is_nil(&1.link_id)))
    count = length(devices)
    assert count > 20

    assert length(Compiler.compile(policy, opts)) == count * (count - 1)

    for device <- devices do
      own = MapSet.new([Render.address(device) <> "/128"])
      assert length(Compiler.compile(policy, Map.put(opts, :touching, own))) == 2 * (count - 1)
    end
  end

  test "a rule between a person's own devices costs a device two edges for each of their others" do
    installation = GeneratedInstallation.build(5)
    input = GeneratedInstallation.policy_input()
    organization = installation.organizations.acme
    opts = opts(input, organization)

    policy =
      parsed!(
        organization,
        ~s({"action": "accept", "proto": "tcp", "src": ["autogroup:self"], "dst": ["autogroup:self:22"]})
      )

    # The gateway is nobody's device here, whoever has a claim on its node.
    by_person =
      opts.grants
      |> Enum.filter(&(is_nil(&1.link_id) and opts.claims[&1.node_id][:user_id]))
      |> Enum.reject(&(&1.node_id == installation.gateway_node))
      |> Enum.group_by(&opts.claims[&1.node_id].user_id)

    assert Enum.any?(by_person, fn {_person, devices} -> length(devices) > 2 end)

    assert length(Compiler.compile(policy, opts)) ==
             by_person
             |> Enum.map(fn {_person, own} -> length(own) * (length(own) - 1) end)
             |> Enum.sum()

    for {_person, devices} <- by_person, device <- devices do
      own = MapSet.new([Render.address(device) <> "/128"])

      assert length(Compiler.compile(policy, Map.put(opts, :touching, own))) ==
               2 * (length(devices) - 1)
    end
  end

  # The saving is the renderer's to ask for. A render that stopped asking
  # would write the same Worlds and build every pair again, and no test of
  # what a World holds would notice.
  test "a render asks the compiler for the node's own addresses, in each of its organizations" do
    installation = GeneratedInstallation.build(6)
    node = installation.shared

    compiled = compiles(fn -> assert :ok = perform_job(RenderWorker, %{node_id: node}) end)

    own = GeneratedInstallation.own_cidrs(GeneratedInstallation.policy_input(), node)
    assert MapSet.size(own) == 2
    assert Enum.map(compiled, fn {asked, _edges} -> asked end) == [own, own]

    # And what it was handed back was the node's own and no more: the
    # renderer's filter, which comes after, had nothing to drop. If the
    # compiler built more, the filter would hide it from every World.
    for {_asked, edges} <- compiled do
      assert edges != []
      assert Enum.all?(edges, fn {src, dst, _proto, _range} -> src in own or dst in own end)
    end
  end

  # What each call of `Compiler.compile/2` was given as `:touching`, and the
  # edges it returned.
  defp compiles(render) do
    test = self()
    # A process is not sent the trace of its own calls, so another keeps them.
    tracer = spawn_link(fn -> keep_calls(test, []) end)
    target = {Compiler, :compile, 2}
    Code.ensure_loaded!(Compiler)
    assert :erlang.trace_pattern(target, [{:_, [], [{:return_trace}]}], []) == 1
    :erlang.trace(self(), true, [:call, {:tracer, tracer}])

    try do
      render.()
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
      {:trace, _pid, :call, {Compiler, :compile, [_policy, opts]}} ->
        keep_calls(test, [{Map.get(opts, :touching), nil} | calls])

      {:trace, _pid, :return_from, {Compiler, :compile, 2}, edges} ->
        [{asked, nil} | earlier] = calls
        keep_calls(test, [{asked, edges} | earlier])

      :calls ->
        send(test, {:calls, Enum.reverse(calls)})
    end
  end

  # What the renderer hands the compiler for one organization.
  defp opts(input, organization) do
    %{
      grants: Enum.filter(input.grants, &(&1.organization_id == organization)),
      services: Enum.filter(input.services, &(&1.organization_id == organization)),
      claims: Map.fetch!(input.claims, organization),
      platform_machines: Map.fetch!(input.platform_machines, organization),
      links_by_id: Map.fetch!(input.links_by_org, organization),
      link_ceilings: Map.fetch!(input.link_ceilings_by_org, organization)
    }
  end

  # A policy of this one rule, as the organization would store it.
  defp parsed!(organization, rule) do
    {:ok, %{parsed: policy}} =
      Policies.validate(Repo.get!(Network, organization), ~s({"acls": [#{rule}]}))

    policy
  end

  # Every node's rules by the narrowed compile are the whole compile's rules
  # that touch it. Answers the nodes that have any, with the addresses of
  # theirs the rules are at.
  defp same!(installation, input, whole) do
    every =
      for {organization, policy} <- input.policies do
        opts = opts(input, organization)
        {policy, opts, Compiler.compile(policy, opts)}
      end

    for node <- installation.nodes, reduce: %{} do
      touched ->
        own = GeneratedInstallation.own_cidrs(input, node)
        kept = Enum.filter(whole, &(&1["src"] in own or &1["dst"] in own))

        assert Render.filters_v2_for(Map.put(input, :node_id, node)) == kept

        # The compiler's own answer is already that, before the renderer's
        # filter: every edge of the whole compile with an end at the node, as
        # many times each, and no other. The filter would hide one too many.
        for {policy, opts, edges} <- every do
          assert Enum.sort(Compiler.compile(policy, Map.put(opts, :touching, own))) ==
                   edges
                   |> Enum.filter(fn {src, dst, _proto, _range} -> src in own or dst in own end)
                   |> Enum.sort()
        end

        ends =
          for rule <- kept,
              address <- [rule["src"], rule["dst"]],
              address in own,
              into: MapSet.new() do
            address
          end

        if kept == [], do: touched, else: Map.put(touched, node, ends)
    end
  end
end
