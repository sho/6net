defmodule Sixnet.Overlay.ReconcileCostTest do
  @moduledoc """
  What the reconciler's comparison costs over a fleet that has services.

  `Sixnet.Overlay.Renders.stale_node_ids/1` is the second net under every
  render: when its statement runs past the connection's timeout, no node owed
  a render for any reason is found. Most of what it asks is asked of each node
  and is cheap for each. What a policy adds for a service that is not for
  others is not, asked that way: it read every service of the node's
  organizations and walked the policy for each, and over two organizations of
  a few hundred nodes one statement took seventeen seconds, past the timeout.
  It is worked out once for the statement now (the three sets at the head of
  the query), and this holds the whole call to a bound a long way under the
  timeout, over a fleet of that shape.

  The fleet is two organizations of a hundred and twenty machines, each
  machine with three services that are for others, thirty of them with a
  runner's door besides, under a policy of a hundred rules one of which names
  the door's port. Every node has a mark later than every event, which is the
  expensive state: no arm of the comparison finds a signal, so every arm is
  read to its end for every node.
  """

  use SixnetWeb.ConnCase, async: false

  import Ecto.Query
  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.Ledger
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.NodeServiceEvent
  alias Sixnet.Overlay.Renders
  alias Sixnet.Repo

  @machines 120
  @doors 30
  @door 7470

  # A pass is two statements, each given the connection's fifteen seconds. At
  # this size the two together take some tens of milliseconds on a quiet
  # machine, and took over twenty seconds asked of each node. The bound is far
  # from both, so that a machine busy with other work does not fail it.
  @bound_ms 5_000

  # Every table the comparison reads, by name, and no table else: a bare
  # `ANALYZE` inside a test's transaction holds a lock on the shared catalogs
  # until the test ends. Every one and not only those filled here by hand,
  # because the build fills more (each machine's place makes paths), and a
  # table the planner knows nothing of is one it may read whole for every
  # node: without `reach_grants` and `reach_grant_events` in this list the
  # call took four seconds in about half the runs, in an arm that was there
  # before this test.
  @read ~w(nodes overlay_render_marks node_events node_grants node_grant_events node_services
           node_service_events reach_grants reach_grant_events org_egress_events
           network_policies network_policy_events overlay_ca_keys networks org_links)

  @tag timeout: 300_000
  @tag ownership_timeout: 300_000
  test "a pass over two organizations with a few hundred services and sixty doors stays " <>
         "far inside its timeout, quiet and with a door newly declared" do
    platform!()
    here = organization!()
    there = organization!()
    gateway = Repo.one!(gateway(here.network))
    assert gateway == Repo.one!(gateway(there.network))

    # In each: every machine's three, the doors, and the gateway's own.
    for %{network: network} <- [here, there] do
      assert Repo.aggregate(where(NodeService, organization_id: ^network), :count) ==
               @machines * 3 + @doors + 1
    end

    # Quiet: every mark an hour past every event, so that nothing is owed at
    # either slack and both statements of the real call read everything.
    marks!("(clock_timestamp() AT TIME ZONE 'UTC') + interval '1 hour'")
    for table <- @read, do: Repo.query!("ANALYZE #{table}")

    assert within_bound(fn -> Renders.stale_node_ids() end) == []

    # One door more, on a machine of the first organization, later than every
    # mark: that organization's nodes are owed a render, and no machine of the
    # other, whose policy names the port as well and whose doors are older.
    marks!("clock_timestamp() AT TIME ZONE 'UTC'")
    declare!(here.network, Enum.at(here.machines, @doors), "vmrunner", @door)

    owed = within_bound(fn -> Renders.stale_node_ids(slack_seconds: 0, limit: 1_000) end)
    assert Enum.sort(owed) == Enum.sort([gateway | here.machines])
  end

  defp within_bound(pass) do
    {micros, answer} = :timer.tc(pass)

    assert micros < @bound_ms * 1_000,
           "the reconciler's comparison took #{div(micros, 1_000)} ms, " <>
             "and may take #{@bound_ms}"

    answer
  end

  defp organization! do
    credential = credential!()
    network = network!(credential)
    place_gateway!(credential, network)

    machines =
      for _machine <- 1..@machines do
        node = machine_node!(credential, network)
        for port <- 9101..9103, do: declare!(network, node, "api", port)
        node
      end

    for node <- Enum.take(machines, @doors), do: declare!(network, node, "vmrunner", @door)

    others =
      for port <- 8001..8099, do: ~s({ "action": "accept", "src": ["*"], "dst": ["*:#{port}"] })

    rules = [~s({ "action": "accept", "src": ["*"], "dst": ["*:7000-7999"] }) | others]

    call!(credential, :put, "/networks/#{network}/policy", 200, %{
      policy: ~s({ "acls": [ #{Enum.join(rules, ", ")} ] })
    })

    %{network: network, machines: machines}
  end

  defp gateway(network) do
    from(s in NodeService,
      where: s.organization_id == ^network and s.kind == :gateway,
      select: s.node_id
    )
  end

  # A service declared as its ledger records it, which is all the comparison
  # reads of one.
  defp declare!(network, node, kind, port) do
    {:ok, _appended, %NodeService{}} =
      Ledger.append_now_projected(
        Repo,
        NodeServiceEvent.ledger_spec(),
        UUIDv7.generate(),
        Actor.system(:test, network_id: network),
        [
          %{
            kind: "declared",
            payload: %{
              "node_id" => node,
              "organization_id" => network,
              "kind" => kind,
              "port" => port,
              "destination" => nil,
              "desk_machine_id" => nil,
              "reach" => nil,
              "carry" => nil
            }
          }
        ],
        organization_id: network
      )

    :ok
  end

  # Gives every node a mark at `at`, an SQL expression, in place of rendering
  # each: a render of a node under a hundred rules is not what is measured.
  defp marks!(at) do
    Repo.query!("""
    INSERT INTO overlay_render_marks (node_id, rendered_at, outcome)
    SELECT id, #{at}, 'unchanged' FROM nodes
    ON CONFLICT (node_id) DO UPDATE SET rendered_at = excluded.rendered_at
    """)
  end
end
