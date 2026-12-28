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

  Then a size no installation has, for the one cost that is not a node's own:
  two thousand organizations more, each with a runner's door its policy names
  and each exporting to two hundred of the others over an active link, their
  doors on the machines already there. That is four hundred thousand far
  ends. The comparison reads them once for the statement, and the quiet call
  takes about three quarters of a second. Read once for each node, as they
  were when the per-node question was asked of the set itself, the same call
  took twelve seconds, and the bound is five.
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

  # The organizations added for the last size, and how many of the others
  # each exports to.
  @many 2_000
  @links 200

  # A pass is two statements, each given the connection's fifteen seconds. At
  # this size the two together take some tens of milliseconds on a quiet
  # machine, and took over twenty seconds asked of each node. The bound is far
  # from both, so that a machine busy with other work does not fail it.
  @bound_ms 5_000

  # Every table the comparison reads, by name, and no table else: a bare
  # `ANALYZE` inside a test's transaction holds a lock on the shared catalogs
  # until the test ends. Every one and not only those filled here by hand,
  # because the build fills more (each machine's place makes paths), and the
  # plan is then chosen from what the tables hold, as it is where autovacuum
  # has analysed them.
  @read ~w(nodes overlay_render_marks node_events node_grants node_grant_events node_services
           node_service_events reach_grants reach_grant_events org_egress_events
           network_policies network_policy_events overlay_ca_keys networks org_links)

  @tag timeout: 300_000
  @tag ownership_timeout: 300_000
  test "a pass over two organizations with a few hundred services and sixty doors stays " <>
         "far inside its timeout, quiet and with a door newly declared, and so does one " <>
         "over four hundred thousand far ends" do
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

    # The two thousand organizations, their doors on the machines of the two, one
    # machine each in turn. Quiet again: both statements read every far end.
    machines = here.machines ++ there.machines
    many = many!(here.network, machines)

    assert Repo.aggregate(where(NodeService, kind: :vmrunner, port: @door), :count) ==
             2 * @doors + 1 + @many

    marks!("(clock_timestamp() AT TIME ZONE 'UTC') + interval '1 hour'")
    for table <- @read, do: Repo.query!("ANALYZE #{table}")

    assert within_bound(fn -> Renders.stale_node_ids() end) == []

    # The door of one of them is declared again, later than every mark: owed
    # a render are the machine it is on and the machines the two hundred
    # organizations it exports to have their doors on, and no other node.
    marks!("clock_timestamp() AT TIME ZONE 'UTC'")
    declared_again!(Enum.at(many, 500))

    far =
      for place <- 500..(500 + @links),
          uniq: true,
          do: Enum.at(machines, rem(place, 2 * @machines))

    assert length(far) == @links + 1
    owed = within_bound(fn -> Renders.stale_node_ids(slack_seconds: 0, limit: 1_000) end)
    assert Enum.sort(owed) == Enum.sort(far)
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

  # Two thousand organizations of the tenant `network` is of, made as their rows
  # and not through the API, which would take minutes: each with the policy
  # `network` has, one of `machines` placed in it, in turn, a runner's door on
  # that machine with the event that declared it, and an active link to each
  # of the next two hundred. Answers the organizations and their doors, in
  # order.
  defp many!(network, machines) do
    organizations = for _organization <- 1..@many, do: UUIDv7.generate()
    doors = for _organization <- 1..@many, do: UUIDv7.generate()
    hosts = for place <- 0..(@many - 1), do: Enum.at(machines, rem(place, length(machines)))
    ids = &Enum.map(&1, fn id -> Ecto.UUID.dump!(id) end)
    rows = [ids.(organizations), ids.(doors), ids.(hosts), Ecto.UUID.dump!(network)]

    many = """
    many AS (
      SELECT t.organization, t.door, t.host, t.place,
             (clock_timestamp() AT TIME ZONE 'UTC') AS at
        FROM unnest($1::uuid[], $2::uuid[], $3::uuid[])
             WITH ORDINALITY AS t(organization, door, host, place)
    )
    """

    for statement <- [
          """
          INSERT INTO networks (id, name, slug, tenant_id, inserted_at, updated_at)
          SELECT m.organization, 'many ' || m.place, 'many-' || m.place, o.tenant_id, m.at, m.at
            FROM many m, networks o
           WHERE o.id = $4
          """,
          """
          INSERT INTO network_policies
                 (organization_id, raw_policy, parsed_policy, etag, revision, inserted_at, updated_at)
          SELECT m.organization, p.raw_policy, p.parsed_policy, p.etag, 1, m.at, m.at
            FROM many m, network_policies p
           WHERE p.organization_id = $4
          """,
          """
          INSERT INTO node_grants
                 (node_id, organization_id, host_index, dns_label, status, inserted_at, updated_at)
          SELECT m.host, m.organization, 2, 'runner', 'active', m.at, m.at
            FROM many m
           WHERE $4::uuid IS NOT NULL
          """,
          """
          INSERT INTO node_services
                 (id, node_id, organization_id, kind, port, status, inserted_at, updated_at)
          SELECT m.door, m.host, m.organization, 'vmrunner', #{@door}, 'declared', m.at, m.at
            FROM many m
           WHERE $4::uuid IS NOT NULL
          """,
          """
          INSERT INTO node_service_events
                 (node_service_id, organization_id, seq, org_seq, kind, occurred_at, inserted_at)
          SELECT m.door, m.organization, 1, 1, 'declared', m.at, m.at
            FROM many m
           WHERE $4::uuid IS NOT NULL
          """,
          """
          INSERT INTO org_links
                 (provider_org_id, consumer_org_id, status, accepted_at, inserted_at, updated_at)
          SELECT m.organization, c.organization, 'active', m.at, m.at, m.at
            FROM many m
            JOIN many c ON c.place IN (
                   SELECT 1 + (m.place - 1 + step) % #{@many} FROM generate_series(1, #{@links}) step
                 )
           WHERE $4::uuid IS NOT NULL
          """
        ] do
      Repo.query!("WITH " <> many <> statement, rows, timeout: 120_000)
    end

    Enum.zip(organizations, doors)
  end

  # A second `declared` on a door made by `many!/2`, as its row.
  defp declared_again!({organization, door}) do
    Repo.query!(
      """
      INSERT INTO node_service_events
             (node_service_id, organization_id, seq, org_seq, kind, occurred_at, inserted_at)
      VALUES ($1, $2, 2, 2, 'declared',
              clock_timestamp() AT TIME ZONE 'UTC', clock_timestamp() AT TIME ZONE 'UTC')
      """,
      [Ecto.UUID.dump!(door), Ecto.UUID.dump!(organization)]
    )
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
