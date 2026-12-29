defmodule Sixnet.Overlay.PolicyPlatformMachineDifferentialTest do
  @moduledoc """
  What the rule about the platform's machines takes from the policies of a
  whole installation, and that it gives nothing.

  A machine of the platform's with a place in an organization and no gateway
  listener there is given nothing by that organization's policy
  (`Sixnet.Overlay.Policy.Compiler`). These tests compile every policy of a
  generated installation (`Sixnet.GeneratedInstallation`) as it is compiled
  now and as it was compiled before the rule, with no such machine known, and
  hold the difference to four things:

    * nothing is gained: every edge compiled now was compiled before, as many
      times;
    * everything lost has an end at such a machine, and nothing kept has;
    * a policy compiled now is the policy compiled with the machine's place
      taken away, edge for edge and in the same order: the machine is not
      there, as far as a policy can tell;
    * an organization with no such machine compiles as it did.

  The compile before the rule is the comparison, not a stored answer, so
  nothing here says what a selector covers. In the installation `side` is the
  organization with such a machine: `acme`'s gateway has a second place there,
  `side`'s policy names it by address at each end, in a rule of one protocol,
  a rule of every protocol and a rule to every port, a person of `side` has a
  claim on it, and `*` covers it. Then `acme`'s own gateway is moved away, and
  everything `acme`'s policy says of it is said of such a machine.

  A render narrows a compile to the addresses of one node (`:touching`). For
  every node, the machine among them, the narrowed compile is the whole one's
  edges at that node: `Sixnet.Overlay.RenderTouchingTest` holds that with this
  rule in force. Here it is held that narrowing to the machine's own addresses
  compiles nothing, where before the rule it compiled something.
  """

  use SixnetWeb.ConnCase, async: false
  use Oban.Testing, repo: Sixnet.Repo

  alias Sixnet.Actor
  alias Sixnet.GeneratedInstallation
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Policy.Compiler
  alias Sixnet.Overlay.Services

  @moduletag timeout: 300_000

  for seed <- [1, 2] do
    test "a policy loses what it had at a platform's machine that is not the gateway, and " <>
           "nothing else (seed #{seed})" do
      installation = GeneratedInstallation.build(unquote(seed))
      side = installation.organizations.side

      first = compared(GeneratedInstallation.policy_input())

      # Not an empty agreement. `side` has the machine, and loses edges to it
      # and edges from it; some organization has none and compiles something.
      assert %{machines: [_machine], lost: lost} = Map.fetch!(first, side)
      {_at, cidrs} = Map.fetch!(first, side).found
      assert Enum.any?(lost, fn {_src, dst, _proto, _range} -> dst in cidrs end)
      assert Enum.any?(lost, fn {src, _dst, _proto, _range} -> src in cidrs end)
      assert Enum.any?(first, fn {_id, one} -> one.machines == [] and one.now != [] end)

      # Some time on, when a gateway is away and places have ended.
      installation.later.()
      later = compared(GeneratedInstallation.policy_input())
      assert %{machines: [_machine], lost: [_ | _]} = Map.fetch!(later, side)

      assert Map.new(later, fn {id, one} -> {id, one.now} end) !=
               Map.new(first, fn {id, one} -> {id, one.now} end)

      # And when `acme`'s gateway has moved away: its listener is removed and
      # the node keeps its place. `acme`'s policy names it by every kind of
      # selector there is, in `acls` and in `grants`, by itself and through a
      # group, at each end. All of that is now at a machine, and is lost.
      acme = installation.organizations.acme
      assert Map.fetch!(later, acme).machines == []
      listener = Grants.gateway_service(acme)
      {:ok, _removed} = Services.remove(Actor.system(:test, network_id: acme), listener, "moved")

      moved = compared(GeneratedInstallation.policy_input())
      assert %{machines: [%{node_id: node}], lost: lost} = Map.fetch!(moved, acme)
      assert node == installation.gateway_node
      {_at, cidrs} = Map.fetch!(moved, acme).found
      assert Enum.any?(lost, fn {_src, dst, _proto, _range} -> dst in cidrs end)
      assert Enum.any?(lost, fn {src, _dst, _proto, _range} -> src in cidrs end)
    end
  end

  # Every policy compiled both ways, by organization, with the four things
  # held of each.
  defp compared(input) do
    for {organization, policy} <- input.policies, into: %{} do
      opts = opts(input, organization)
      machines = Compiler.machines_beside_the_gateway(opts)
      nodes = MapSet.new(machines, & &1.node_id)
      cidrs = MapSet.new(machines, & &1.cidr)

      assert nodes == MapSet.difference(opts.platform_machines, gateways(opts)),
             "the machines the compiler names are not the platform's that are not the gateway"

      now = Compiler.compile(policy, opts)
      before = Compiler.compile(policy, %{opts | platform_machines: MapSet.new()})
      lost = before -- now

      assert now -- before == [], "a policy gained an edge by the rule"
      assert Enum.all?(lost, &at?(&1, cidrs)), "an edge was lost that has no end at a machine"
      refute Enum.any?(now, &at?(&1, cidrs)), "an edge is compiled at a machine"

      away = %{
        opts
        | grants: Enum.reject(opts.grants, &(&1.node_id in nodes)),
          platform_machines: MapSet.difference(opts.platform_machines, nodes)
      }

      assert Compiler.compile(policy, away) == now,
             "the policy compiles otherwise than with the machine's place taken away"

      # The compile a report makes as releases before the gateway's rule did
      # knows of no such machine, whatever it is handed.
      earlier = &Map.put(&1, :gateway_as_named, true)

      assert Compiler.compile(policy, earlier.(opts)) ==
               Compiler.compile(policy, earlier.(%{opts | platform_machines: MapSet.new()}))

      if machines == [] do
        assert now == before
      else
        assert Compiler.compile(policy, Map.put(opts, :touching, cidrs)) == []
        unknown = Map.put(%{opts | platform_machines: MapSet.new()}, :touching, cidrs)

        assert Enum.sort(Compiler.compile(policy, unknown)) ==
                 before |> Enum.filter(&at?(&1, cidrs)) |> Enum.sort()
      end

      {organization, %{machines: machines, now: now, lost: lost, found: {organization, cidrs}}}
    end
  end

  defp at?({src, dst, _proto, _range}, cidrs), do: src in cidrs or dst in cidrs

  # The nodes with a gateway listener among the services a policy reads.
  defp gateways(opts) do
    for service <- opts.services,
        service.kind == :gateway,
        into: MapSet.new(),
        do: service.node_id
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
end
