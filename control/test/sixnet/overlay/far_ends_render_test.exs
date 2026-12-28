defmodule Sixnet.Overlay.FarEndsRenderTest do
  @moduledoc """
  A service that takes its port out of a policy's rules, and the nodes that
  hold a copy of the rule.

  Under a policy a port is opened by a rule, and the rule is compiled into the
  World of every node it joins: the host's, which says who may come in, and
  each other node's, which says where it may go. A service that is not for
  others (a runner's door, the Sites computer's service) takes its port out of
  those rules from the moment it is declared until it is removed. The event
  that does so must render every node that holds the rule, not the host
  alone, or the other nodes' Worlds keep saying the port is open.

  Only where a rule names the port, though: a port no rule names is in no
  node's World, shut or not, and a runner's door on one costs its host's
  render and no more.

  Each test here says which nodes one service event queues a render of. Where
  that is every node, the jobs are run and both stored Worlds read; where it
  is the host alone, every node is rendered anyway and no World but the
  host's is found to have changed.
  """

  use SixnetWeb.ConnCase, async: true
  use Oban.Testing, repo: Sixnet.Repo

  import Ecto.Query
  import Sixnet.OrgLinkFixtures, only: [linked!: 0, guest_address: 1]
  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.Ledger
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.NodeServiceEvent
  alias Sixnet.Overlay.OrgLinks
  alias Sixnet.Overlay.ReconcileWorker
  alias Sixnet.Overlay.Policy.Compiler
  alias Sixnet.Overlay.Render
  alias Sixnet.Overlay.Render.Store
  alias Sixnet.Overlay.Renders
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Repo

  @door 7470
  @shut [[0, 7469], [7471, 65_535]]
  @open [[0, 65_535]]

  # The link's test makes its own two networks, platform and all, and the
  # compiler's needs none.
  setup ctx do
    if ctx[:linked], do: :ok, else: {:ok, network!()}
  end

  defp network! do
    platform!()
    placed!()
  end

  # A network of another tenant on the platform that is there: two machines'
  # nodes, and the platform's gateway placed in it, which is one node whatever
  # the number of networks.
  defp placed! do
    credential = credential!()
    network = network!(credential)
    place_gateway!(credential, network)

    ctx = %{
      credential: credential,
      network: network,
      base: "/networks/#{network}",
      node: machine_node!(credential, network),
      other: machine_node!(credential, network)
    }

    # The runner's credential is minted here, once: giving a node one is an
    # event of its own, and a heartbeat's renders are counted below.
    gateway = Repo.one!(from(s in NodeService, where: s.organization_id == ^network)).node_id
    ctx = Map.merge(ctx, %{gateway: gateway, runner: node_credential!(ctx.node)})
    run_queue()
    ctx
  end

  describe "a runner's door under a policy that opens every port" do
    setup ctx do
      open_every_port(ctx)
      run_queue()
      assert stored(ctx, ctx.node) == @open
      assert stored(ctx, ctx.other) == @open
      :ok
    end

    test "declared: every node of the network is queued, and once those jobs have run both " <>
           "stored Worlds shut the door",
         ctx do
      assert declared_by_heartbeat(ctx) == :declared
      assert queued() == network(ctx)

      # Until the jobs run, each World is the one stored before.
      assert stored(ctx, ctx.other) == @open

      run_queue()
      assert stored(ctx, ctx.node) == @shut
      assert stored(ctx, ctx.other) == @shut
    end

    # Every heartbeat of a runner but its first: the door stands, so nothing
    # is appended and nothing is owed.
    test "a heartbeat that declares nothing new writes no event and queues no render", ctx do
      assert declared_by_heartbeat(ctx) == :declared
      run_queue()

      events = Repo.aggregate(NodeServiceEvent, :count)
      assert declared_by_heartbeat(ctx) == :declared
      assert Repo.aggregate(NodeServiceEvent, :count) == events
      assert queued() == []
      assert Renders.stale_node_ids(slack_seconds: 0) == []
    end

    test "approved: the port was shut already, so its host and the gateway that is given " <>
           "a path, and no other node",
         ctx do
      id = door!(ctx)
      call!(ctx.credential, :put, "#{ctx.base}/services/#{id}/approval", 200)

      assert queued() == Enum.sort([ctx.node, ctx.gateway])
      Repo.delete_all(Oban.Job)

      assert Enum.sort(Renders.stale_node_ids(slack_seconds: 0)) ==
               Enum.sort([ctx.node, ctx.gateway])
    end

    test "removed: every node of the network is queued, and once those jobs have run both " <>
           "stored Worlds open the port again",
         ctx do
      id = door!(ctx)
      call!(ctx.credential, :delete, "#{ctx.base}/services/#{id}", 200)
      assert queued() == network(ctx)

      run_queue()
      assert stored(ctx, ctx.node) == @open
      assert stored(ctx, ctx.other) == @open
    end

    test "advertised again once removed: every node again", ctx do
      id = door!(ctx)
      call!(ctx.credential, :delete, "#{ctx.base}/services/#{id}", 200)
      run_queue()

      assert declared_by_heartbeat(ctx) == :declared
      assert queued() == network(ctx)
      run_queue()
      assert stored(ctx, ctx.other) == @shut
    end

    test "the reconciler's comparison names the same nodes, for a queue that lost them", ctx do
      assert Renders.stale_node_ids(slack_seconds: 0) == []

      assert declared_by_heartbeat(ctx) == :declared
      Repo.delete_all(Oban.Job)
      assert Enum.sort(Renders.stale_node_ids(slack_seconds: 0)) == network(ctx)
    end
  end

  describe "the reconciler's comparison, of an organization with more doors than one" do
    setup ctx do
      open_every_port(ctx)
      run_queue()
      door!(ctx)
      assert Renders.stale_node_ids(slack_seconds: 0) == []
      :ok
    end

    # It keeps one moment for an organization, the latest at which any door
    # on a port the policy names was declared or removed. An earlier door,
    # rendered since, must not hide a later one.
    test "a later door on the same port, on another machine: every node again", ctx do
      appended!(ctx, ctx.other, @door)
      assert Enum.sort(Renders.stale_node_ids(slack_seconds: 0)) == network(ctx)

      run_all(network(ctx))
      assert Renders.stale_node_ids(slack_seconds: 0) == []
    end

    test "a later door on another port the policy names: every node again", ctx do
      appended!(ctx, ctx.other, @door + 10)
      assert Enum.sort(Renders.stale_node_ids(slack_seconds: 0)) == network(ctx)

      run_all(network(ctx))
      assert Renders.stale_node_ids(slack_seconds: 0) == []
    end

    test "the first door removed, with a later one standing: every node again", ctx do
      appended!(ctx, ctx.other, @door + 10)
      run_all(network(ctx))

      [id] =
        Repo.all(
          from(s in NodeService, where: s.node_id == ^ctx.node and s.port == @door, select: s.id)
        )

      call!(ctx.credential, :delete, "#{ctx.base}/services/#{id}", 200)
      Repo.delete_all(Oban.Job)
      assert Enum.sort(Renders.stale_node_ids(slack_seconds: 0)) == network(ctx)
    end
  end

  describe "the Sites computer's service under a policy that opens every port" do
    test "placed, which declares and approves it in one call: every node of the network", ctx do
      %{node: %{id: site}} = site_computer!(ctx.credential, ctx.network)
      open_every_port(ctx)
      run_queue()

      %{"port" => port} = call!(ctx.credential, :put, "#{ctx.base}/site-runtime", 200)
      assert queued() == Enum.sort([site | network(ctx)])

      run_queue()
      assert [[0, before], [later, 65_535]] = stored(ctx, ctx.other, ctx.other, site)
      assert {before + 1, later - 1} == {port, port}
    end
  end

  describe "what does not move the rule" do
    test "with no policy, a runner's door queues its host alone, declared and removed", ctx do
      assert declared_by_heartbeat(ctx) == :declared
      assert queued() == [ctx.node]
      Repo.delete_all(Oban.Job)
      assert Renders.stale_node_ids(slack_seconds: 0) == [ctx.node]
      run_queue()

      [id] = Repo.all(from(s in NodeService, where: s.port == @door, select: s.id))
      call!(ctx.credential, :delete, "#{ctx.base}/services/#{id}", 200)
      assert ctx.other not in queued()
    end

    test "with the policy cleared, the same", ctx do
      open_every_port(ctx)
      call!(ctx.credential, :delete, "#{ctx.base}/policy", 200)
      run_queue()

      assert declared_by_heartbeat(ctx) == :declared
      assert queued() == [ctx.node]
      Repo.delete_all(Oban.Job)
      assert Renders.stale_node_ids(slack_seconds: 0) == [ctx.node]
    end

    test "a service that is for others, under the policy: never the other machine", ctx do
      open_every_port(ctx)
      run_queue()

      path = "#{ctx.base}/nodes/#{ctx.node}/services/9100"
      %{"id" => id} = call!(ctx.credential, :put, path, 200, %{kind: "api"})
      assert queued() == [ctx.node]
      Repo.delete_all(Oban.Job)
      assert Renders.stale_node_ids(slack_seconds: 0) == [ctx.node]
      run_queue()

      call!(ctx.credential, :put, "#{ctx.base}/services/#{id}/approval", 200)
      assert ctx.other not in queued()
      run_queue()

      call!(ctx.credential, :delete, "#{ctx.base}/services/#{id}", 200)
      assert ctx.other not in queued()
    end
  end

  # The port is opened to nobody by such a policy, so shutting it takes
  # nothing from anybody. The proof is the last line of each test: every node
  # is rendered, queued or not, and no World but a queued node's is new.
  describe "a runner's door under a policy no rule of which names its port" do
    for {says, policy} <- [
          {"an acls rule on another port", ~s({ "acls": [
             { "action": "accept", "src": ["*"], "dst": ["*:22"] } ] })},
          {"acls rules on the ports either side of it", ~s({ "acls": [
             { "action": "accept", "src": ["*"], "dst": ["*:7000-7469", "*:7471-7999"] } ] })},
          {"a grants rule on another port", ~s({ "grants": [
             { "src": ["*"], "dst": ["*"], "ip": ["tcp:7469", "udp:7471"] } ] })}
        ] do
      test "#{says}: declared and removed, its host and never the other machine", ctx do
        policy!(ctx, unquote(policy))
        run_queue()

        before = revisions(ctx)
        assert declared_by_heartbeat(ctx) == :declared
        assert queued() == [ctx.node]
        Repo.delete_all(Oban.Job)
        assert Renders.stale_node_ids(slack_seconds: 0) == [ctx.node]
        assert changed_by_rendering_every_node(ctx, before) -- [ctx.node] == []

        before = revisions(ctx)
        [id] = Repo.all(from(s in NodeService, where: s.port == @door, select: s.id))
        call!(ctx.credential, :delete, "#{ctx.base}/services/#{id}", 200)
        owed = queued()
        assert ctx.other not in owed
        Repo.delete_all(Oban.Job)
        assert ctx.other not in Renders.stale_node_ids(slack_seconds: 0)
        assert changed_by_rendering_every_node(ctx, before) -- owed == []
      end
    end
  end

  describe "a runner's door under a policy one rule of which names its port" do
    for {says, policy, opened} <- [
          {"an acls rule on the port alone",
           ~s({ "acls": [ { "action": "accept", "src": ["*"], "dst": ["*:7470"] } ] }), []},
          {"an acls rule on a range that ends at it",
           ~s({ "acls": [ { "action": "accept", "src": ["*"], "dst": ["*:7460-7470"] } ] }),
           [[7460, 7469]]},
          {"an acls rule on a range that begins at it",
           ~s({ "acls": [ { "action": "accept", "src": ["*"], "dst": ["*:7470-7480"] } ] }),
           [[7471, 7480]]},
          {"a grants rule, beside an acls rule that does not",
           ~s({ "acls": [ { "action": "accept", "src": ["*"], "dst": ["*:22"] } ],
                "grants": [ { "src": ["*"], "dst": ["*"], "ip": ["udp:7465-7475"] } ] }),
           [[22, 22], [7465, 7469], [7471, 7475]]}
        ] do
      test "#{says}: every node, declared and removed", ctx do
        policy!(ctx, unquote(policy))
        run_queue()
        assert 7470 in ports(stored(ctx, ctx.other))

        assert declared_by_heartbeat(ctx) == :declared
        assert queued() == network(ctx)
        Repo.delete_all(Oban.Job)
        assert Enum.sort(Renders.stale_node_ids(slack_seconds: 0)) == network(ctx)

        run_all(network(ctx))
        assert stored(ctx, ctx.node) == unquote(opened)
        assert stored(ctx, ctx.other) == unquote(opened)

        [id] = Repo.all(from(s in NodeService, where: s.port == @door, select: s.id))
        call!(ctx.credential, :delete, "#{ctx.base}/services/#{id}", 200)
        assert queued() == network(ctx)
        run_queue()
        assert 7470 in ports(stored(ctx, ctx.other))
      end
    end
  end

  # Nothing in this release writes a service of a kind with no row, so one is
  # appended to the ledger as a later release would, which queues nothing: the
  # reconciler's comparison is what finds it.
  describe "a service of a kind with no row, under the policy, by the reconciler's comparison" do
    setup ctx do
      open_every_port(ctx)
      run_queue()
      :ok
    end

    for {says, reach, owed} <- [
          {"carrying no answer", nil, :every_node},
          {"that says it is the gateway's alone", "gateway", :every_node},
          {"carrying a word this release does not know", "everyone", :every_node},
          {"that says it is open to the network", "open", :its_host},
          {"that says it is its owner's", "owner", :its_host}
        ] do
      test "#{says}: #{owed |> to_string() |> String.replace("_", " ")}", ctx do
        id = UUIDv7.generate()

        declared = %{
          "node_id" => ctx.node,
          "organization_id" => ctx.network,
          "kind" => "printer",
          "port" => 9300,
          "destination" => nil,
          "desk_machine_id" => nil,
          "reach" => unquote(reach),
          "carry" => nil
        }

        write = fn kind, payload ->
          {:ok, _appended, %NodeService{kind: "printer"}} =
            Ledger.append_now_projected(
              Repo,
              NodeServiceEvent.ledger_spec(),
              id,
              Actor.system(:test, network_id: ctx.network),
              [%{kind: kind, payload: payload}],
              organization_id: ctx.network
            )

          Enum.sort(Renders.stale_node_ids(slack_seconds: 0))
        end

        expected =
          case unquote(owed) do
            :every_node -> network(ctx)
            :its_host -> [ctx.node]
          end

        assert write.("declared", declared) == expected
        run_all(expected)
        assert write.("approved", %{}) == [ctx.node]
        run_all([ctx.node])
        assert write.("removed", %{}) == expected
      end
    end
  end

  describe "the port a service shuts" do
    @describetag linked: true

    test "of each kind in the table and of a kind with no row, in each state" do
      shuts = fn kind, reach, status ->
        Compiler.shut_port(%NodeService{
          node_id: "n",
          port: 9,
          kind: kind,
          reach: reach,
          status: status
        })
      end

      for kind <- ~w(db preview egress api gateway ssh desk)a,
          status <- [:declared, :approved, :removed],
          do: assert(shuts.(kind, nil, status) == nil, "#{kind} #{status}")

      for kind <- ~w(vmrunner site_runtime)a do
        assert shuts.(kind, nil, :declared) == {"n", 9, :others}
        assert shuts.(kind, nil, :approved) == {"n", 9, :others}
        assert shuts.(kind, nil, :removed) == nil
      end

      for {reach, shut} <- [
            {nil, {"n", 9, :everybody}},
            {"everyone", {"n", 9, :everybody}},
            {"gateway", {"n", 9, :others}},
            {"open", nil},
            {"owner", nil}
          ] do
        assert shuts.("printer", reach, :declared) == shut
        assert shuts.("printer", reach, :approved) == shut
        assert shuts.("printer", reach, :removed) == nil
      end

      assert Compiler.shut_port(nil) == nil
    end
  end

  describe "whether a rule of a policy names a port" do
    @describetag linked: true

    test "an acls rule, a grants rule or an exports rule whose range holds it, ends included" do
      acls = fn ranges ->
        %{
          "acls" => [
            %{"action" => "accept", "dst" => [%{"target" => "*", "port_ranges" => ranges}]}
          ]
        }
      end

      ips = fn key, ranges ->
        %{key => [%{"dst" => ["*"], "ip" => [%{"proto" => "tcp", "port_ranges" => ranges}]}]}
      end

      for policy <- [acls, &ips.("grants", &1), &ips.("exports", &1)] do
        assert Compiler.names_port?(policy.([[0, 65_535]]), 7470)
        assert Compiler.names_port?(policy.([[7470, 7470]]), 7470)
        assert Compiler.names_port?(policy.([[7460, 7470]]), 7470)
        assert Compiler.names_port?(policy.([[7470, 7480]]), 7470)
        assert Compiler.names_port?(policy.([[22, 22], [7000, 8000]]), 7470)

        refute Compiler.names_port?(policy.([[7471, 7480]]), 7470)
        refute Compiler.names_port?(policy.([[7460, 7469]]), 7470)
        refute Compiler.names_port?(policy.([[22, 22], [7471, 65_535]]), 7470)
        refute Compiler.names_port?(policy.([]), 7470)
      end

      # The second rule and the second entry of a rule are read as the first is.
      later =
        Map.update!(acls.([[22, 22]]), "acls", fn [rule] ->
          [
            rule,
            %{
              rule
              | "dst" => rule["dst"] ++ [%{"target" => "*", "port_ranges" => [[7470, 7470]]}]
            }
          ]
        end)

      assert Compiler.names_port?(later, 7470)
      refute Compiler.names_port?(later, 7471)

      # So is the second `ip` of a grants rule or an exports rule, which is
      # what `"ip": ["tcp:22", "tcp:7470"]` compiles to.
      for key <- ["grants", "exports"] do
        two = %{
          key => [
            %{
              "dst" => ["*"],
              "ip" => [
                %{"proto" => "tcp", "port_ranges" => [[22, 22]]},
                %{"proto" => "tcp", "port_ranges" => [[7470, 7470]]}
              ]
            }
          ]
        }

        assert Compiler.names_port?(two, 7470)
        assert Compiler.names_port?(two, 22)
        refute Compiler.names_port?(two, 7471)
      end

      # A stored policy carries every key, the empty ones as empty lists.
      empty = %{"acls" => [], "grants" => [], "exports" => [], "tests" => [], "hosts" => %{}}
      refute Compiler.names_port?(empty, 7470)
      assert Compiler.names_port?(Map.merge(empty, ips.("grants", [[7470, 7470]])), 7470)
      refute Compiler.names_port?(%{}, 7470)
      refute Compiler.names_port?(%{"acls" => nil}, 7470)
      refute Compiler.names_port?(nil, 7470)
    end
  end

  describe "whether a rule names a port, of a policy the parser did not write" do
    @describetag linked: true

    # The question is asked inside the transaction that declares a service, so
    # it has an answer for any document: a range it cannot read names every
    # port, which queues renders that change nothing and fails no declaration.
    test "a range that is not two ports, or ranges that are no list, name every port" do
      acls = fn ranges ->
        %{"acls" => [%{"dst" => [%{"target" => "*", "port_ranges" => ranges}]}]}
      end

      grants = fn ranges ->
        %{"grants" => [%{"dst" => ["*"], "ip" => [%{"proto" => "tcp", "port_ranges" => ranges}]}]}
      end

      for policy <- [acls, grants],
          ranges <- [
            [[22]],
            [[22, 22, 22]],
            [[]],
            [22],
            [["22", "22"]],
            [[22, nil]],
            [%{"first" => 22, "last" => 22}],
            [nil],
            "22",
            22,
            nil,
            %{}
          ] do
        assert Compiler.names_port?(policy.(ranges), 7470), inspect(ranges)
      end

      # One that can be read is, beside one that cannot.
      assert Compiler.names_port?(acls.([[22, 22], [7470]]), 7470)
      refute Compiler.names_port?(acls.([[22, 22]]), 7470)
    end

    test "a declaration under such a policy is made, and queues every node", ctx do
      ctx = Map.merge(ctx, network!())
      open_every_port(ctx)
      run_queue()

      {1, _} =
        Repo.update_all(
          from(p in "network_policies",
            where: p.organization_id == type(^ctx.network, Ecto.UUID)
          ),
          set: [
            parsed_policy: %{
              "acls" => [
                %{
                  "action" => "accept",
                  "src" => ["*"],
                  "dst" => [%{"target" => "*", "port_ranges" => [[22]]}]
                }
              ]
            }
          ]
        )

      assert declared_by_heartbeat(ctx) == :declared
      assert queued() == network(ctx)
    end
  end

  describe "two organizations whose policies differ on the port" do
    # This one's policy opens every port, the door's among them; the other's
    # opens 22 and no more. Each organization's door is answered by its own
    # policy, in the queue and in the reconciler's comparison alike.
    setup ctx do
      there = placed!()
      open_every_port(ctx)
      policy!(there, ~s({ "acls": [ { "action": "accept", "src": ["*"], "dst": ["*:22"] } ] }))
      run_queue()
      assert there.gateway == ctx.gateway
      {:ok, there: there}
    end

    test "a door where the policy names its port: every node of that organization, and no " <>
           "machine of the other",
         %{there: there} = ctx do
      assert declared_by_heartbeat(ctx) == :declared
      assert queued() == network(ctx)

      Repo.delete_all(Oban.Job)
      assert Enum.sort(Renders.stale_node_ids(slack_seconds: 0)) == network(ctx)
      run_all(network(ctx))

      # And the other's door, declared after: the first organization's policy
      # is not what answers for it.
      assert declared_by_heartbeat(there) == :declared
      assert queued() == [there.node]
      Repo.delete_all(Oban.Job)
      assert Renders.stale_node_ids(slack_seconds: 0) == [there.node]
    end

    test "a door where the policy does not: its host alone", %{there: there} do
      assert declared_by_heartbeat(there) == :declared
      assert queued() == [there.node]

      Repo.delete_all(Oban.Job)
      assert Renders.stale_node_ids(slack_seconds: 0) == [there.node]
    end
  end

  describe "which render a queue takes first" do
    setup ctx do
      open_every_port(ctx)
      run_queue()
      {:ok, there: placed!()}
    end

    test "the far ends of a shut port wait behind the host's own render and behind another " <>
           "organization's, though that one was queued after them",
         %{there: there} = ctx do
      assert declared_by_heartbeat(ctx) == :declared

      # Another organization's render, queued once the far ends are waiting.
      path = "#{there.base}/nodes/#{there.other}/services/9100"
      call!(there.credential, :put, path, 200, %{kind: "api"})

      assert priorities() == %{ctx.node => 0, ctx.gateway => 1, ctx.other => 1, there.other => 0}

      assert [ctx.node, there.other] == Enum.take(taken_in_order(), 2)
    end

    test "every one of a burst's far ends waits behind a render queued last of all",
         %{there: there} = ctx do
      assert declared_by_heartbeat(ctx) == :declared
      [id] = Repo.all(from(s in NodeService, where: s.port == @door, select: s.id))
      call!(ctx.credential, :delete, "#{ctx.base}/services/#{id}", 200)
      assert declared_by_heartbeat(ctx) == :declared

      path = "#{there.base}/nodes/#{there.node}/services/9100"
      call!(there.credential, :put, path, 200, %{kind: "api"})

      order = taken_in_order()
      assert Enum.sort(Enum.take(order, 2)) == Enum.sort([ctx.node, there.node])
      assert Enum.sort(Enum.drop(order, 2)) == Enum.sort([ctx.other, ctx.gateway])
    end

    test "a node waiting as a far end is brought forward by a render of its own, queued in " <>
           "a transaction",
         ctx do
      assert declared_by_heartbeat(ctx) == :declared
      assert priorities()[ctx.other] == 1

      path = "#{ctx.base}/nodes/#{ctx.other}/services/9100"
      call!(ctx.credential, :put, path, 200, %{kind: "api"})
      assert priorities() == %{ctx.node => 0, ctx.gateway => 1, ctx.other => 0}
    end

    # A sweep is not a fact. The reconciler's pass names a far end within its
    # slack because its render is waiting, and must not bring it forward.
    test "a sweep outside a transaction leaves a waiting far end where it is, and queues " <>
           "a node with no job waiting first of all",
         %{there: there} = ctx do
      assert declared_by_heartbeat(ctx) == :declared
      assert priorities() == %{ctx.node => 0, ctx.gateway => 1, ctx.other => 1}

      refute Repo.in_transaction?()

      assert {:ok, [%Oban.Job{priority: 1, conflict?: true}, %Oban.Job{priority: 0}]} =
               RenderWorker.enqueue([ctx.other, there.other])

      assert priorities() ==
               %{ctx.node => 0, ctx.gateway => 1, ctx.other => 1, there.other => 0}
    end

    test "the reconciler's pass does the same: every far end keeps its place", ctx do
      assert declared_by_heartbeat(ctx) == :declared
      before = priorities()
      assert before == %{ctx.node => 0, ctx.gateway => 1, ctx.other => 1}

      # It names all three, the far ends among them, and joins their jobs.
      assert Enum.sort(Renders.stale_node_ids(slack_seconds: 0)) == network(ctx)
      assert :ok = perform_job(ReconcileWorker, %{})
      assert Map.take(priorities(), network(ctx)) == before
    end

    test "inside a transaction a node joined to a waiting job is left with the smaller " <>
           "number of the two",
         ctx do
      {:ok, :ok} =
        Repo.transaction(fn ->
          assert {:ok, [%Oban.Job{priority: 2}]} =
                   RenderWorker.enqueue([ctx.other], Oban, priority: 2)

          assert {:ok, [%Oban.Job{priority: 1, conflict?: true}]} =
                   RenderWorker.enqueue([ctx.other], Oban, priority: 1)

          assert priorities() == %{ctx.other => 1}

          assert {:ok, [%Oban.Job{priority: 1, conflict?: true}]} =
                   RenderWorker.enqueue([ctx.other], Oban, priority: 2)

          assert priorities() == %{ctx.other => 1}

          assert {:ok, [%Oban.Job{priority: 0, conflict?: true}, %Oban.Job{priority: 0}]} =
                   RenderWorker.enqueue([ctx.other, ctx.node])

          :ok
        end)

      assert priorities() == %{ctx.other => 0, ctx.node => 0}
    end

    test "a node waiting for a render of its own is not put back by being a far end", ctx do
      path = "#{ctx.base}/nodes/#{ctx.other}/services/9100"
      call!(ctx.credential, :put, path, 200, %{kind: "api"})
      assert priorities() == %{ctx.other => 0}

      assert declared_by_heartbeat(ctx) == :declared
      assert priorities() == %{ctx.node => 0, ctx.gateway => 1, ctx.other => 0}

      # Nor by a render that may wait, asked for by itself.
      assert {:ok, [%Oban.Job{priority: 0}]} =
               RenderWorker.enqueue([ctx.other], Oban, RenderWorker.behind())

      assert priorities()[ctx.other] == 0
    end
  end

  describe "across a link" do
    @describetag linked: true

    test "a runner's door declared on an exported node: the other organization's nodes are " <>
           "queued, and once those jobs have run its member's World leaves the port out" do
      %{link: link, host: host, to: to} = exported!("tcp:7460-7480")
      assert ranges(link.ada_laptop, to) == [[7460, 7480]]

      body = %{version: "0.4.1", services: [%{kind: "vmrunner", port: @door}]}
      assert beat(link.partner, host, node_credential!(host), body).status == 204
      assert link.ada_laptop in queued()

      # They wait behind the host's own render, as the far ends at home do.
      assert priorities()[host] == 0
      assert priorities()[link.ada_laptop] == 1

      # For a queue that lost them, the reconciler's comparison names the
      # other organization's nodes too: every one the event queued.
      owed = queued()
      Repo.delete_all(Oban.Job)
      assert Enum.sort(Renders.stale_node_ids(slack_seconds: 0)) == owed
      {:ok, _jobs} = RenderWorker.enqueue(owed)

      run_queue()
      assert Renders.stale_node_ids(slack_seconds: 0) == []
      assert ranges(link.ada_laptop, to) == [[7460, 7469], [7471, 7480]]
      assert ranges(host, to) == [[7460, 7469], [7471, 7480]]
    end

    test "once the link is revoked: the other organization's nodes are neither queued nor " <>
           "named by the reconciler's comparison" do
      %{link: link, host: host} = exported!("tcp:7460-7480")
      runner = node_credential!(host)
      {:ok, _revoked} = OrgLinks.revoke(Actor.system(:test), link.partner_org, link.link_id)
      run_all(Renders.stale_node_ids(slack_seconds: 0))
      Repo.delete_all(Oban.Job)
      assert Renders.stale_node_ids(slack_seconds: 0) == []

      body = %{version: "0.4.1", services: [%{kind: "vmrunner", port: @door}]}
      assert beat(link.partner, host, runner, body).status == 204

      # The exporting organization's own, whose policy names the port still.
      owed = queued()
      assert host in owed
      assert link.ada_laptop not in owed

      Repo.delete_all(Oban.Job)
      assert Enum.sort(Renders.stale_node_ids(slack_seconds: 0)) == owed
    end

    test "on a port the export does not name: the other organization's nodes are not " <>
           "queued, and rendering its member changes nothing" do
      %{link: link, host: host, to: to} = exported!("tcp:7471-7480")
      assert ranges(link.ada_laptop, to) == [[7471, 7480]]
      before = Store.latest_world(link.ada_laptop).id

      body = %{version: "0.4.1", services: [%{kind: "vmrunner", port: @door}]}
      assert beat(link.partner, host, node_credential!(host), body).status == 204
      assert queued() == [host]
      assert Renders.stale_node_ids(slack_seconds: 0) == [host]

      run_all([host, link.ada_laptop])
      assert Store.latest_world(link.ada_laptop).id == before
    end
  end

  describe "a node whose place in an organization has ended" do
    @describetag linked: true

    # A node is in the comparison while it is a node anywhere. An exported
    # host whose export is withdrawn is one still, with a place in the other
    # organization that ended. The door is a service of a kind with no row on
    # the member's own device, on a port that organization's policy names.
    test "is owed nothing by a door declared there since" do
      %{link: link, host: host} = exported!("tcp:7460-7480")

      call!(link.cred, :put, "/networks/#{link.partner}/policy", 200, %{
        policy: ~s({ "tagOwners": { "tag:shared-db": ["*"] } })
      })

      run_queue()

      assert Repo.get_by!(NodeGrant, node_id: host, organization_id: link.acme).status ==
               :inactive

      assert Repo.get!(Node, host).status == :active
      assert Renders.stale_node_ids(slack_seconds: 0) == []

      {:ok, _appended, %NodeService{}} =
        Ledger.append_now_projected(
          Repo,
          NodeServiceEvent.ledger_spec(),
          UUIDv7.generate(),
          Actor.system(:test, network_id: link.acme),
          [
            %{
              kind: "declared",
              payload: %{
                "node_id" => link.ada_laptop,
                "organization_id" => link.acme,
                "kind" => "printer",
                "port" => @door,
                "destination" => nil,
                "desk_machine_id" => nil,
                "reach" => nil,
                "carry" => nil
              }
            }
          ],
          organization_id: link.acme
        )

      owed = Renders.stale_node_ids(slack_seconds: 0)
      assert link.ada_laptop in owed
      assert host not in owed
    end
  end

  # Two linked organizations, the one exporting its host to the other on
  # `ports` and the other granting its member the same.
  defp exported!(ports) do
    link = linked!()
    [host] = link.hosts
    [guest] = link.guests

    call!(link.cred, :put, "/networks/#{link.partner}/policy", 200, %{
      policy: ~s({
        "tagOwners": { "tag:shared-db": ["*"] },
        "exports": [ { "to": "#{link.acme_org.slug}", "dst": ["tag:shared-db"], "ip": ["#{ports}"] } ]
      })
    })

    call!(link.cred, :put, "/networks/#{link.acme}/policy", 200, %{
      policy: ~s({ "grants": [ {
        "src": ["ada@acme.test"],
        "dst": ["link:#{link.partner_org.slug}/*"],
        "ip": ["#{ports}"]
      } ] })
    })

    run_queue()
    %{link: link, host: host, to: "#{guest_address(guest)}/128"}
  end

  # A runner's door as its ledger records one declared, which queues nothing:
  # what the reconciler's comparison alone can find.
  defp appended!(ctx, node, port) do
    {:ok, _appended, %NodeService{}} =
      Ledger.append_now_projected(
        Repo,
        NodeServiceEvent.ledger_spec(),
        UUIDv7.generate(),
        Actor.system(:test, network_id: ctx.network),
        [
          %{
            kind: "declared",
            payload: %{
              "node_id" => node,
              "organization_id" => ctx.network,
              "kind" => "vmrunner",
              "port" => port,
              "destination" => nil,
              "desk_machine_id" => nil,
              "reach" => nil,
              "carry" => nil
            }
          }
        ],
        organization_id: ctx.network
      )

    :ok
  end

  # ── Asking ────────────────────────────────────────────────────────────────

  # The network's nodes: the two machines and its gateway.
  defp network(ctx), do: Enum.sort([ctx.node, ctx.other, ctx.gateway])

  defp open_every_port(ctx),
    do: policy!(ctx, ~s({ "acls": [ { "action": "accept", "src": ["*"], "dst": ["*:*"] } ] }))

  defp policy!(ctx, policy),
    do: call!(ctx.credential, :put, "#{ctx.base}/policy", 200, %{policy: policy})

  # Each node's newest stored World, by its id.
  defp revisions(ctx), do: Map.new(network(ctx), &{&1, Store.latest_world(&1).id})

  # Renders every node of the network, asked for or not, and names those whose
  # World is a new one: the nodes that were owed a render.
  defp changed_by_rendering_every_node(ctx, before) do
    run_all(network(ctx))
    for {node, id} <- revisions(ctx), id != before[node], do: node
  end

  defp ports(ranges), do: Enum.flat_map(ranges, fn [first, last] -> Enum.to_list(first..last) end)

  # A runner's heartbeat that advertises its door, and the state it leaves the
  # service in.
  defp declared_by_heartbeat(ctx) do
    body = %{version: "0.4.1", services: [%{kind: "vmrunner", port: @door}]}
    assert beat(ctx.network, ctx.node, ctx.runner, body).status == 204

    Repo.one!(
      from(s in NodeService,
        where: s.node_id == ^ctx.node and s.port == @door and s.kind == :vmrunner,
        select: s.status
      )
    )
  end

  # A runner's door declared, and every render it owed run.
  defp door!(ctx) do
    assert declared_by_heartbeat(ctx) == :declared
    run_queue()
    assert stored(ctx, ctx.other) == @shut
    Repo.one!(from(s in NodeService, where: s.port == @door, select: s.id))
  end

  # The node of every render job waiting, each once, in order.
  defp queued do
    for(%{args: args} <- all_enqueued(worker: RenderWorker), do: args["node_id"])
    |> Enum.uniq()
    |> Enum.sort()
  end

  # The priority of every render job waiting, by its node. One job a node.
  defp priorities do
    jobs = all_enqueued(worker: RenderWorker)
    by_node = Map.new(jobs, &{&1.args["node_id"], &1.priority})
    assert map_size(by_node) == length(jobs)
    by_node
  end

  # Has the queue take every job that waits, one at a time, and answers the
  # nodes in the order their renders ran. One at a time because that is the
  # order Oban fetches in: of the jobs it takes together, which a queue then
  # runs side by side, it promises no order.
  defp taken_in_order do
    test = self()
    handler = "taken-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:sixnet, :overlay, :render],
      fn _event, _measured, %{node_id: node}, _config -> send(test, {:rendered, node}) end,
      nil
    )

    waiting = length(all_enqueued(worker: RenderWorker))
    one_at_a_time = [queue: :overlay, with_limit: 1, with_recursion: true]

    assert %{success: ^waiting, failure: 0} =
             Oban.drain_queue(one_at_a_time ++ [with_safety: false])

    :telemetry.detach(handler)

    for _job <- 1..waiting//1 do
      assert_received {:rendered, node}
      node
    end
  end

  # Runs the render jobs that wait, those and no others, and leaves the queue
  # empty: a sandboxed test's render joins one still waiting for its node, so
  # the next event's jobs are only its own once these are gone.
  defp run_queue do
    for node <- queued(), do: assert(:ok = perform_job(RenderWorker, %{"node_id" => node}))
    Repo.delete_all(Oban.Job)
    :ok
  end

  defp run_all(nodes) do
    for node <- nodes, do: assert(:ok = perform_job(RenderWorker, %{"node_id" => node}))
    :ok
  end

  # The ports `reader`'s stored World says the other machine is let into on
  # the node. Nothing is rendered to answer.
  defp stored(ctx, reader), do: stored(ctx, reader, ctx.other, ctx.node)

  defp stored(ctx, reader, from, to) do
    [src, dst] = Enum.map([from, to], &"#{address(ctx, &1)}/128")
    world = Store.latest_world(reader).rendered

    for %{"src" => ^src, "dst" => ^dst, "port_ranges" => ranges} <- world["filters"],
        range <- ranges,
        do: range
  end

  # The ports a node's stored World carries towards an address, whoever from.
  defp ranges(node, dst) do
    world = Store.latest_world(node).rendered
    for %{"dst" => ^dst, "port_ranges" => ranges} <- world["filters"], range <- ranges, do: range
  end

  defp address(ctx, node) do
    NodeGrant
    |> Repo.get_by!(node_id: node, organization_id: ctx.network)
    |> Repo.preload(:organization)
    |> Render.address()
  end
end
