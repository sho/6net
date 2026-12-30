defmodule Sixnet.Overlay.InspectionCheckTest do
  @moduledoc """
  Whether one device may reach another is answered from the first one's rules,
  and as every rule of the network would answer it.

  `Sixnet.Overlay.Inspection.check/5` has the renderer give it one device's
  filters and looks for the pair among them. The filters of the whole network
  are the comparison, for every pair of devices of a generated installation's
  organization, on ports its policy opens and beside them.
  """

  use SixnetWeb.ConnCase, async: false

  import Ecto.Query

  alias Sixnet.GeneratedInstallation
  alias Sixnet.Overlay.Inspection
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.Policy.Compiler
  alias Sixnet.Overlay.ReachGrant
  alias Sixnet.Overlay.Render
  alias Sixnet.Repo
  alias Sixnet.TracedCalls

  @moduletag timeout: 300_000

  test "every pair is answered as the whole network's rules answer it" do
    installation = GeneratedInstallation.build(21)
    organization = installation.organizations.acme
    network = Repo.get!(Network, organization)
    input = GeneratedInstallation.policy_input()

    of = &Repo.all(from(row in &1, where: row.organization_id == ^organization))

    whole =
      %{
        input
        | policies: Map.take(input.policies, [organization]),
          reach_grants: of.(ReachGrant),
          services: NodeService |> of.() |> Repo.preload(:organization)
      }
      |> Render.filters_v2_for()
      |> Enum.group_by(&{&1["src"], &1["dst"]})

    places = Enum.filter(input.grants, &(&1.organization_id == organization))

    answers =
      for {src, at} <- Enum.with_index(places), dst <- places, src != dst do
        rules = Map.get(whole, {cidr(src), cidr(dst)}, [])
        port = port(rules, at)
        {answer, told} = Inspection.check(network, src.node_id, dst.node_id, port)

        open =
          Enum.find(rules, fn rule ->
            6 in (rule["protos"] || [6]) and
              Enum.any?(rule["port_ranges"], fn [first, last] -> port in first..last end)
          end)

        assert {answer, told[:filter]} == {if(open, do: :allowed, else: :denied), open}
        if answer == :denied, do: assert(told.reason == :port_not_declared == (rules != []))
        {answer, told[:reason]}
      end

    # Not an empty agreement: every answer there is of a policy.
    assert %{{:allowed, nil} => _, {:denied, :no_grant} => _, {:denied, :port_not_declared} => _} =
             Enum.frequencies(answers)
  end

  # The answer is the same either way, so what was built is looked at.
  test "no edge is built but the source's own" do
    installation = GeneratedInstallation.build(22)
    organization = installation.organizations.acme
    network = Repo.get!(Network, organization)
    input = GeneratedInstallation.policy_input()
    [src, dst | _] = Enum.filter(input.grants, &(&1.organization_id == organization))

    [%{arguments: [_policy, opts], returned: edges}] =
      TracedCalls.during([{Compiler, :compile, 2}], fn ->
        Inspection.check(network, src.node_id, dst.node_id, 22)
      end)

    assert opts.touching == MapSet.new([cidr(src)])
    assert Enum.all?(edges, fn {from, to, _proto, _range} -> cidr(src) in [from, to] end)
  end

  # A port the pair's rules open, by turns with one they do not name.
  defp port([], _at), do: 22
  defp port(_rules, at) when rem(at, 2) == 1, do: 64_999
  defp port([%{"port_ranges" => [[first, _last] | _]} | _rules], _at), do: max(first, 1)

  defp cidr(grant), do: Render.address(grant) <> "/128"
end
