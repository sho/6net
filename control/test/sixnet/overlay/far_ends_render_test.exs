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

      # A stored policy carries every key, the empty ones as empty lists.
      empty = %{"acls" => [], "grants" => [], "exports" => [], "tests" => [], "hosts" => %{}}
      refute Compiler.names_port?(empty, 7470)
      assert Compiler.names_port?(Map.merge(empty, ips.("grants", [[7470, 7470]])), 7470)
      refute Compiler.names_port?(%{}, 7470)
      refute Compiler.names_port?(%{"acls" => nil}, 7470)
      refute Compiler.names_port?(nil, 7470)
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

      run_queue()
      assert ranges(link.ada_laptop, to) == [[7460, 7469], [7471, 7480]]
      assert ranges(host, to) == [[7460, 7469], [7471, 7480]]
    end

    test "on a port the export does not name: the other organization's nodes are not " <>
           "queued, and rendering its member changes nothing" do
      %{link: link, host: host, to: to} = exported!("tcp:7471-7480")
      assert ranges(link.ada_laptop, to) == [[7471, 7480]]
      before = Store.latest_world(link.ada_laptop).id

      body = %{version: "0.4.1", services: [%{kind: "vmrunner", port: @door}]}
      assert beat(link.partner, host, node_credential!(host), body).status == 204
      assert queued() == [host]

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
