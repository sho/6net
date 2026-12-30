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
  alias Sixnet.Overlay.FarEndsWorker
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

  # The path the reconciler's statement asked of a stored policy for each
  # port, before it read every port a policy names at once
  # (`Renders.named_ports/1`). Kept here so that the set is held to it.
  @path_before "$.**.port_ranges ? (@[0] <= $port && @[1] >= $port)"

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

    # PostgreSQL overestimates what reading a policy's ports gives by so much
    # that it would compile the statement at every pass, which takes many
    # times as long as running it. The setting is the transaction's, and a
    # test is one transaction, so it is still there to be read.
    test "the reconciler's comparison is not compiled by the database" do
      Repo.query!("SET LOCAL jit = on")
      assert Renders.stale_node_ids(slack_seconds: 0) == []
      assert %Postgrex.Result{rows: [["off"]]} = Repo.query!("SHOW jit")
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

  describe "a service of a kind the tenant defined, under a policy that opens every port" do
    @printer 9100
    @without_printer [[0, 9099], [9101, 65_535]]

    setup ctx do
      open_every_port(ctx)
      run_queue()
      assert Renders.stale_node_ids(slack_seconds: 0) == []
      :ok
    end

    # Put through the API, and not written to the ledger as the tests above
    # write a kind with no row: the definition's `reach` goes with the
    # declaration, and is what says whose the port is.
    test "with the gateway's reach: every node is queued and named when it is put, the far " <>
           "ends behind, and again when it is removed",
         ctx do
      define!(ctx, "printer", %{reach: "gateway", carry: "socket"})
      id = put!(ctx, @printer, "printer")

      assert priorities() == %{ctx.node => 0, ctx.other => 1, ctx.gateway => 1}
      Repo.delete_all(Oban.Job)
      assert Enum.sort(Renders.stale_node_ids(slack_seconds: 0)) == network(ctx)

      run_all(network(ctx))
      assert stored(ctx, ctx.node) == @without_printer
      assert stored(ctx, ctx.other) == @without_printer
      assert Renders.stale_node_ids(slack_seconds: 0) == []

      call!(ctx.credential, :delete, "#{ctx.base}/services/#{id}", 200)
      assert priorities() == %{ctx.node => 0, ctx.other => 1, ctx.gateway => 1}
      Repo.delete_all(Oban.Job)
      assert Enum.sort(Renders.stale_node_ids(slack_seconds: 0)) == network(ctx)

      run_all(network(ctx))
      assert stored(ctx, ctx.node) == @open
      assert stored(ctx, ctx.other) == @open
    end

    for reach <- ~w(open owner) do
      test "with reach #{reach}: its host alone, put and removed, and no World but its host's moves",
           ctx do
        define!(ctx, "fax", %{reach: unquote(reach)})
        before = revisions(ctx)
        id = put!(ctx, @printer, "fax")

        assert queued() == [ctx.node]
        Repo.delete_all(Oban.Job)
        assert Renders.stale_node_ids(slack_seconds: 0) == [ctx.node]
        assert changed_by_rendering_every_node(ctx, before) -- [ctx.node] == []

        before = revisions(ctx)
        call!(ctx.credential, :delete, "#{ctx.base}/services/#{id}", 200)
        assert queued() == [ctx.node]
        Repo.delete_all(Oban.Job)
        assert Renders.stale_node_ids(slack_seconds: 0) == [ctx.node]
        assert changed_by_rendering_every_node(ctx, before) -- [ctx.node] == []
      end
    end

    defp define!(ctx, name, body),
      do: call!(ctx.credential, :put, "/service-kinds/#{name}", 200, body)

    defp put!(ctx, port, kind) do
      path = "#{ctx.base}/nodes/#{ctx.node}/services/#{port}"
      %{"id" => id} = call!(ctx.credential, :put, path, 200, %{kind: kind})
      id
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

  describe "whether a policy names a port, of a document the parser did not write" do
    @describetag linked: true

    # The question is asked inside the transaction that declares a service, so
    # it has an answer for any term and raises for none; and the reconciler
    # asks it of the stored document as a path, so the answer is the path's,
    # whatever the document is.
    test "each of these is answered as the reconciler's path answers it" do
      acls = fn ranges ->
        %{"acls" => [%{"dst" => [%{"target" => "*", "port_ranges" => ranges}]}]}
      end

      grants = fn ranges ->
        %{"grants" => [%{"dst" => ["*"], "ip" => [%{"proto" => "tcp", "port_ranges" => ranges}]}]}
      end

      for policy <- [acls, grants],
          {ranges, named?} <- [
            # No second port, or one that is no number: the range holds none.
            {[[22]], false},
            {[[7470]], false},
            {[[]], false},
            {[22], false},
            {[0, 65_535], false},
            {[["0", "65535"]], false},
            {[[0, nil]], false},
            {[[nil, 65_535]], false},
            {[[true, 65_535]], false},
            {[%{"first" => 0, "last" => 65_535}], false},
            {[nil], false},
            {"0-65535", false},
            {7470, false},
            {nil, false},
            {%{}, false},
            # A third member is not read, and a number need not be whole.
            {[[0, 65_535, 22]], true},
            {[[22, 22, 65_535]], false},
            {[[7469.5, 7470.5]], true},
            {[[7470.5, 7480]], false},
            # A first or a second that is a list stands for any of its members.
            {[[[9000, 22], [1, 9000]]], true},
            {[[[9000, 9001], [1, 9000]]], false},
            {[[[[0]], 65_535]], false},
            # One that holds the port, beside one that cannot be read.
            {[[22], [7470, 7470]], true},
            {[[22, 22], [7470]], false},
            # `port_ranges` inside `port_ranges` is read as any other.
            {%{"port_ranges" => [[0, 65_535]]}, true},
            {[%{"port_ranges" => [[0, 65_535]]}], true}
          ] do
        document = policy.(ranges)
        assert Compiler.names_port?(document, 7470) == named?, inspect(ranges)
        assert path_names_port?(document, 7470) == named?, inspect(ranges)
      end
    end

    test "a document of any shape is answered, wherever its `port_ranges` are" do
      open = %{"port_ranges" => [[0, 65_535]]}

      for {document, named?} <- [
            # Where the compiler would read no rule: a `dst` or an `ip` that is
            # no list, sections that are no lists, a document that is no map.
            {%{"acls" => [%{"dst" => "*:22"}]}, false},
            {%{"acls" => [%{"dst" => open}]}, true},
            {%{"grants" => [%{"ip" => "tcp:22"}]}, false},
            {%{"grants" => [%{"ip" => open}]}, true},
            {%{"exports" => %{"ip" => [open]}}, true},
            {%{"acls" => "none", "grants" => 7, "exports" => nil}, false},
            {%{"hosts" => %{"printer" => open}}, true},
            {%{"tests" => [[[open]]]}, true},
            {[open], true},
            {[[%{"a" => [open]}]], true},
            {open, true},
            {[[0, 65_535]], false},
            {"port_ranges", false},
            {7470, false},
            {7470.0, false},
            {true, false},
            {nil, false},
            {[], false},
            {%{}, false}
          ] do
        assert Compiler.names_port?(document, 7470) == named?, inspect(document)
        assert path_names_port?(document, 7470) == named?, inspect(document)
      end

      # What is no JSON at all, and a port that is no whole number: no.
      for term <- [:atom, {0, 65_535}, self(), %{port_ranges: [[0, 65_535]]}, ~D[2026-01-01]],
          do: refute(Compiler.names_port?(term, 7470), inspect(term))

      for port <- [nil, "7470", 7470.0, :port, [7470]],
          do: refute(Compiler.names_port?(open, port), inspect(port))
    end

    # Twenty thousand documents made from a fixed seed: maps, lists and
    # scalars nested to five deep, `port_ranges` among the keys, and numbers
    # either side of the port. The two answers are held together on every
    # one, and the seed gives both answers often.
    @tag timeout: 300_000
    test "the compiler's answer and the reconciler's path are one, over documents made at random" do
      :rand.seed(:exsss, {7470, 151, 20_261_229})

      cases =
        for _document <- 1..20_000 do
          port = Enum.random([0, 22, 7469, 7470, 7471, 65_535])
          {random_document(port, 5), port}
        end

      answers =
        cases
        |> Enum.chunk_every(1_000)
        |> Enum.flat_map(fn chunk ->
          {documents, ports} = Enum.unzip(chunk)

          %Postgrex.Result{rows: rows} =
            Repo.query!(
              """
              SELECT coalesce(c.port::numeric <@ #{Renders.named_ports("c.document")}, false),
                     jsonb_path_exists(c.document, '#{@path_before}',
                                       jsonb_build_object('port', c.port))
                FROM (SELECT d::jsonb AS document, p AS port, place
                        FROM unnest($1::text[], $2::int[]) WITH ORDINALITY AS u(d, p, place)) c
               ORDER BY c.place
              """,
              [Enum.map(documents, &Jason.encode!/1), ports]
            )

          Enum.map(rows, fn [in_the_set?, by_path?] -> {in_the_set?, by_path?} end)
        end)

      differing =
        for {{document, port}, {in_the_set?, _by_path?}} <- Enum.zip(cases, answers),
            in_the_set? != Compiler.names_port?(document, port),
            do: {document, port, in_the_set?}

      assert differing == []

      # And the set holds a port where the path the statement asked of each
      # port before was true of it, and nowhere else.
      moved =
        for {{document, port}, {in_the_set?, by_path?}} <- Enum.zip(cases, answers),
            in_the_set? != by_path?,
            do: {document, port, in_the_set?}

      assert moved == []

      # Both answers, often: 4,489 of these name their port.
      named = Enum.count(answers, fn {in_the_set?, _by_path?} -> in_the_set? end)
      assert named > 3_000, "only #{named} of 20,000 documents name their port"
      assert named < 17_000, "#{named} of 20,000 documents name their port"
    end

    test "a declaration under such a policy is made, and queues the nodes the reconciler " <>
           "then names" do
      platform!()

      for {document, every?} <- [
            {%{"acls" => [%{"action" => "accept", "src" => ["*"], "dst" => "*:7470"}]}, false},
            {%{"acls" => [%{"dst" => [%{"target" => "*", "port_ranges" => [[7470]]}]}]}, false},
            {%{"acls" => "none", "grants" => [%{"ip" => %{"port_ranges" => [[0, 65_535]]}}]},
             true},
            {%{"hosts" => %{"port_ranges" => [[7470, 7470, 22]]}}, true}
          ] do
        ctx = placed!()
        open_every_port(ctx)
        run_queue()

        {1, _} =
          Repo.update_all(
            from(p in "network_policies",
              where: p.organization_id == type(^ctx.network, Ecto.UUID)
            ),
            set: [parsed_policy: document]
          )

        owed = if every?, do: network(ctx), else: [ctx.node]

        assert declared_by_heartbeat(ctx) == :declared
        assert queued() == owed, inspect(document)

        Repo.delete_all(Oban.Job)
        assert Enum.sort(Renders.stale_node_ids(slack_seconds: 0)) == owed, inspect(document)

        # No World can be rendered under such a document, and the gateway's
        # is rendered for every network it is in. So the policy is put back
        # as the parser writes it, and each node given its mark by hand,
        # before the next document is tried.
        open_every_port(ctx)
        Repo.delete_all(Oban.Job)

        Repo.query!("""
        UPDATE overlay_render_marks SET rendered_at = clock_timestamp() AT TIME ZONE 'UTC'
        """)
      end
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

    # The far end's job was queued by the fan-out, outside any transaction,
    # and a fact joins no job its own transaction did not queue. So the
    # node's own render is a second job, taken first, and it cancels the one
    # that waits behind.
    test "a node waiting as a far end is given a render of its own by a fact, which is " <>
           "taken before every far end",
         ctx do
      assert declared_by_heartbeat(ctx) == :declared
      assert priorities()[ctx.other] == 1

      path = "#{ctx.base}/nodes/#{ctx.other}/services/9100"
      call!(ctx.credential, :put, path, 200, %{kind: "api"})

      waiting =
        for job <- all_enqueued(worker: RenderWorker), do: {job.args["node_id"], job.priority}

      assert Enum.sort(waiting) ==
               Enum.sort([{ctx.node, 0}, {ctx.gateway, 1}, {ctx.other, 0}, {ctx.other, 1}])

      assert taken_in_order(1) |> Enum.take(2) |> Enum.sort() == Enum.sort([ctx.node, ctx.other])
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

    # Once the burst has run, the door's event is still inside the slack, so
    # each pass names the whole network again for five minutes. Those are
    # second looks, and they wait behind every render a fact queues.
    test "once a burst has run, a pass queues what only the slack names behind, and a node " <>
           "that is owed a render where every render goes",
         %{there: there} = ctx do
      assert declared_by_heartbeat(ctx) == :declared
      run_queue()
      assert priorities() == %{}

      # Nothing is owed on the raw comparison; the slack names every node.
      everything = Enum.uniq(network(ctx) ++ network(there))
      assert %{owed: [], suspected: suspected} = Renders.stale_nodes()
      assert Enum.sort(suspected) == Enum.sort(everything)

      assert :ok = perform_job(ReconcileWorker, %{})
      assert priorities() == Map.new(everything, &{&1, 1})

      # The queue takes another organization's render, queued after the pass,
      # before any of them. It is a job of its own: a transaction joins no
      # job another left waiting.
      path = "#{there.base}/nodes/#{there.other}/services/9100"
      call!(there.credential, :put, path, 200, %{kind: "api"})

      waiting =
        for job <- all_enqueued(worker: RenderWorker), do: {job.args["node_id"], job.priority}

      assert Enum.sort(waiting) == Enum.sort([{there.other, 0} | Enum.map(everything, &{&1, 1})])
      # Its render cancels the other job that waits for the same node.
      assert hd(taken_in_order(1)) == there.other

      # A node whose render was lost has no mark, and is owed one whatever
      # the slack says: the next pass queues it first of all, and the rest
      # behind as before.
      Repo.delete_all(Oban.Job)

      Repo.delete_all(
        from(m in "overlay_render_marks", where: m.node_id == type(^ctx.other, Ecto.UUID))
      )

      assert %{owed: [lost], suspected: rest} = Renders.stale_nodes()
      assert lost == ctx.other
      assert Enum.sort(rest) == Enum.sort(everything -- [ctx.other])

      assert :ok = perform_job(ReconcileWorker, %{})
      assert priorities() == Map.put(Map.new(everything, &{&1, 1}), ctx.other, 0)
    end

    test "a pass queues behind what only the slack names, and a mismatched computer's " <>
           "node never" do
      assert ReconcileWorker.in_two(~w(a b c d e), ~w(b c e), ~w(c d)) == {~w(a c d), ~w(b e)}
      assert ReconcileWorker.in_two(~w(e b), ~w(b c e), []) == {[], ~w(e b)}
      assert ReconcileWorker.in_two(~w(a), [], ~w(a)) == {~w(a), []}
      assert ReconcileWorker.in_two([], ~w(b), ~w(c)) == {[], []}
    end

    test "the two lists of a pass share no node, and together are what it names", ctx do
      assert declared_by_heartbeat(ctx) == :declared
      Repo.delete_all(Oban.Job)

      # The door's event is later than every mark: its network is owed.
      assert %{owed: owed, suspected: suspected} = Renders.stale_nodes()
      assert Enum.sort(owed) == network(ctx)
      assert owed -- suspected == owed
      assert Renders.stale_node_ids() == owed ++ suspected

      # With no slack there is nothing to suspect, and a batch the owed fill
      # has no room for any. One with room for one more takes one.
      assert %{owed: ^owed, suspected: []} = Renders.stale_nodes(slack_seconds: 0)
      assert %{owed: [first], suspected: []} = Renders.stale_nodes(limit: 1)
      assert first == hd(owed)

      assert [_one | _more] = suspected
      room = length(owed) + 1
      assert %{owed: ^owed, suspected: [one]} = Renders.stale_nodes(limit: room)
      assert one == hd(suspected)

      # The room is what the owed leave of the batch, wherever in the order
      # they stand. With every mark put after every event nothing is owed;
      # the node enrolled last then loses its mark, and a batch of two holds
      # it and the first of the others, not the first two.
      Repo.query!("""
      UPDATE overlay_render_marks SET rendered_at = clock_timestamp() AT TIME ZONE 'UTC'
      """)

      assert %{owed: [], suspected: [earliest, _second, _third | _rest] = named} =
               Renders.stale_nodes()

      last = List.last(named)

      Repo.delete_all(
        from(m in "overlay_render_marks", where: m.node_id == type(^last, Ecto.UUID))
      )

      assert %{owed: [^last], suspected: [^earliest]} = Renders.stale_nodes(limit: 2)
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

    test "inside a transaction every job a call joins is brought forward, not only the first",
         %{there: there} = ctx do
      nodes = [ctx.other, ctx.node, there.other]

      {:ok, :ok} =
        Repo.transaction(fn ->
          assert {:ok, [%Oban.Job{priority: 3}, %Oban.Job{priority: 3}, %Oban.Job{priority: 3}]} =
                   RenderWorker.enqueue(nodes, Oban, priority: 3)

          # One call joins all three, and each is read back from the queue.
          assert {:ok, joined} = RenderWorker.enqueue(nodes, Oban, priority: 1)

          assert for(job <- joined, do: {job.priority, job.conflict?}) ==
                   List.duplicate({1, true}, 3)

          assert priorities() == Map.new(nodes, &{&1, 1})

          # Two of the three stand at a larger number than is asked for, and
          # the third at a smaller, which it keeps.
          assert {:ok, [%Oban.Job{priority: 0}]} = RenderWorker.enqueue([ctx.node])
          assert {:ok, _joined} = RenderWorker.enqueue(Enum.reverse(nodes), Oban, priority: 2)
          assert priorities() == %{ctx.other => 1, ctx.node => 0, there.other => 1}

          assert {:ok, _joined} = RenderWorker.enqueue(nodes)
          :ok
        end)

      assert priorities() == Map.new(nodes, &{&1, 0})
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

  describe "one fan-out for an event" do
    setup ctx do
      open_every_port(ctx)
      run_queue()
      {:ok, there: placed!()}
    end

    test "declared: the event's transaction queues its host's render and one fan-out for " <>
           "the organization, and the fan-out queues the rest behind when it runs",
         ctx do
      assert declared_by_heartbeat(ctx) == :declared
      assert queued_before_the_fan_out() == [ctx.node]
      assert fan_outs() == [ctx.network]

      # It is a job of the renders' queue, is not behind them, and is tried
      # again if it fails.
      assert [%Oban.Job{queue: "overlay", priority: 0, state: "available", max_attempts: 5}] =
               all_enqueued(worker: FarEndsWorker)

      assert fan_out() == 1
      assert fan_outs() == []
      assert priorities() == %{ctx.node => 0, ctx.other => 1, ctx.gateway => 1}
    end

    test "removed: its host and the gateway that held a path, and one fan-out", ctx do
      id = door!(ctx)
      call!(ctx.credential, :put, "#{ctx.base}/services/#{id}/approval", 200)
      run_queue()

      call!(ctx.credential, :delete, "#{ctx.base}/services/#{id}", 200)
      assert queued_before_the_fan_out() == Enum.sort([ctx.node, ctx.gateway])
      assert fan_outs() == [ctx.network]
      assert priorities() == %{ctx.node => 0, ctx.gateway => 0, ctx.other => 1}
    end

    test "no fan-out where no far end is owed: an approval, a heartbeat that finds the " <>
           "door standing, and a service that is for others",
         ctx do
      id = door!(ctx)
      run_queue()

      call!(ctx.credential, :put, "#{ctx.base}/services/#{id}/approval", 200)
      assert declared_by_heartbeat(ctx) == :approved
      path = "#{ctx.base}/nodes/#{ctx.other}/services/9100"
      %{"id" => api} = call!(ctx.credential, :put, path, 200, %{kind: "api"})
      call!(ctx.credential, :delete, "#{ctx.base}/services/#{api}", 200)

      assert fan_outs() == []
    end

    test "no fan-out under a policy that names the port in no rule", ctx do
      policy!(ctx, ~s({ "acls": [ { "action": "accept", "src": ["*"], "dst": ["*:22"] } ] }))
      run_queue()

      assert declared_by_heartbeat(ctx) == :declared
      call!(ctx.credential, :delete, "#{ctx.base}/services/#{door_id(ctx)}", 200)
      assert fan_outs() == []
      assert queued_before_the_fan_out() == [ctx.node]
    end

    test "a burst leaves one fan-out for each event and one render for each node: the " <>
           "first that runs stands for the others that wait",
         %{there: there} = ctx do
      assert declared_by_heartbeat(ctx) == :declared
      call!(ctx.credential, :delete, "#{ctx.base}/services/#{door_id(ctx)}", 200)
      assert declared_by_heartbeat(ctx) == :declared

      # Another organization's fan-out, which is no business of this one's.
      open_every_port(there)
      run_queue_keeping_the_fan_outs()
      assert declared_by_heartbeat(there) == :declared

      assert fan_outs() == Enum.sort([ctx.network, ctx.network, ctx.network, there.network])
      [first, second, third] = fan_out_jobs(ctx.network)
      [elsewhere] = fan_out_jobs(there.network)

      # A job of another worker that names the organization too, which is
      # nothing of a fan-out's.
      bystander = Oban.insert!(ReconcileWorker.new(%{organization_id: ctx.network}))

      assert :ok = FarEndsWorker.perform(first)
      assert %Oban.Job{state: "available", cancelled_at: nil} = Repo.get!(Oban.Job, bystander.id)
      Repo.delete!(bystander)

      for behind <- [second, third] do
        assert %Oban.Job{state: "cancelled", cancelled_at: %DateTime{}, meta: meta} =
                 Repo.get!(Oban.Job, behind.id)

        assert meta["absorbed_by"] == first.id
      end

      assert %Oban.Job{state: "available", meta: meta} = Repo.get!(Oban.Job, elsewhere.id)
      refute is_map_key(meta, "absorbed_by")

      # Nor does it stand for itself: its own row is the queue's to finish.
      assert %Oban.Job{state: "available", cancelled_at: nil, meta: meta} =
               Repo.get!(Oban.Job, first.id)

      refute is_map_key(meta, "absorbed_by")

      # One render a node, though three events owed each of them one.
      Repo.delete!(first)
      assert fan_outs() == [there.network]

      # The other organization's host has its own render, and nothing more
      # of that organization is queued until its fan-out runs.
      renders = for job <- all_enqueued(worker: RenderWorker), do: job.args["node_id"]
      assert Enum.sort(Enum.uniq(renders)) == Enum.sort([there.node | network(ctx)])
      assert Enum.count(renders, &(&1 == ctx.other)) == 1
      assert Enum.count(renders, &(&1 == ctx.gateway)) == 1
    end

    # Waiting is every state a queue has yet to start a job from. One that
    # failed and is to be tried again would otherwise queue the whole network
    # once more, for an event the renders here have read.
    test "a fan-out that waits to be tried again, or for its time, is stood for", ctx do
      assert declared_by_heartbeat(ctx) == :declared
      call!(ctx.credential, :delete, "#{ctx.base}/services/#{door_id(ctx)}", 200)
      assert declared_by_heartbeat(ctx) == :declared
      [first, failed, timed] = fan_out_jobs(ctx.network)

      for {job, state} <- [{failed, "retryable"}, {timed, "scheduled"}] do
        Repo.update_all(from(row in Oban.Job, where: row.id == ^job.id),
          set: [state: state, scheduled_at: DateTime.add(DateTime.utc_now(), 60)]
        )
      end

      assert :ok = FarEndsWorker.perform(first)

      for job <- [failed, timed] do
        assert %Oban.Job{state: "cancelled", meta: meta} = Repo.get!(Oban.Job, job.id)
        assert meta["absorbed_by"] == first.id
      end
    end

    test "a run that stops before it has queued every node stands for none: the others " <>
           "that wait are left to run for themselves",
         ctx do
      assert declared_by_heartbeat(ctx) == :declared
      call!(ctx.credential, :delete, "#{ctx.base}/services/#{door_id(ctx)}", 200)
      [first, second] = fan_out_jobs(ctx.network)

      [own, _linked] = FarEndsWorker.steps()
      stops = fn _org, _opts -> raise "the database went away" end

      assert_raise RuntimeError, "the database went away", fn ->
        FarEndsWorker.run(first, [own, stops])
      end

      for job <- [first, second] do
        assert %Oban.Job{state: "available", cancelled_at: nil, meta: meta} =
                 Repo.get!(Oban.Job, job.id)

        refute is_map_key(meta, "absorbed_by")
      end
    end

    test "a fan-out that comes to wait, or that a queue starts, while the nodes are being " <>
           "queued is not stood for: only those that waited before the first node was",
         ctx do
      assert declared_by_heartbeat(ctx) == :declared
      call!(ctx.credential, :delete, "#{ctx.base}/services/#{door_id(ctx)}", 200)
      assert declared_by_heartbeat(ctx) == :declared
      [first, waited, started] = fan_out_jobs(ctx.network)

      # Between the organization's own nodes and the linked ones: a queue
      # starts one of those that waited, and an event leaves another.
      [own, linked] = FarEndsWorker.steps()

      meanwhile = fn org, opts ->
        Repo.update_all(from(job in Oban.Job, where: job.id == ^started.id),
          set: [state: "executing"]
        )

        {:ok, _late} = FarEndsWorker.enqueue(org)
        linked.(org, opts)
      end

      assert :ok = FarEndsWorker.run(first, [own, meanwhile])

      assert %Oban.Job{state: "cancelled"} = Repo.get!(Oban.Job, waited.id)
      assert %Oban.Job{state: "executing", cancelled_at: nil} = Repo.get!(Oban.Job, started.id)

      late = List.last(fan_out_jobs(ctx.network))
      refute late.id in [first.id, waited.id, started.id]
      assert %Oban.Job{state: "available", cancelled_at: nil} = Repo.get!(Oban.Job, late.id)
    end

    test "a fan-out a queue has started is not stood for, and what it queues joins what waits",
         ctx do
      assert declared_by_heartbeat(ctx) == :declared
      call!(ctx.credential, :delete, "#{ctx.base}/services/#{door_id(ctx)}", 200)

      [first, second] = fan_out_jobs(ctx.network)

      Repo.update_all(from(job in Oban.Job, where: job.id == ^second.id),
        set: [state: "executing"]
      )

      assert :ok = FarEndsWorker.perform(first)
      assert %Oban.Job{state: "executing", cancelled_at: nil} = Repo.get!(Oban.Job, second.id)
      one_each = priorities_of_all()

      assert :ok = FarEndsWorker.perform(second)
      assert priorities_of_all() == one_each
      assert Enum.sort(Map.keys(one_each)) == network(ctx)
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

    test "run again after it queued half its nodes, it leaves no node without a job and " <>
           "none with two" do
      %{link: link, host: host} = exported!("tcp:7460-7480")
      body = %{version: "0.4.1", services: [%{kind: "vmrunner", port: @door}]}
      assert beat(link.partner, host, node_credential!(host), body).status == 204

      assert queued_before_the_fan_out() == [host]
      [job] = all_enqueued(worker: FarEndsWorker)
      org = job.args["organization_id"]

      # The first attempt queues the organization's own nodes and stops
      # before the other organization's.
      [own, _linked] = FarEndsWorker.steps()
      stops = fn _org, _opts -> raise "the database went away" end

      assert_raise RuntimeError, "the database went away", fn ->
        FarEndsWorker.fan_out(org, [own, stops])
      end

      half = priorities_of_all()
      assert host in Map.keys(half)
      assert link.ada_laptop not in Map.keys(half)

      # The job is as it was: nothing was stood for, and it runs again.
      assert %Oban.Job{state: "available"} = Repo.get!(Oban.Job, job.id)
      assert :ok = FarEndsWorker.perform(job)

      whole = priorities_of_all()
      assert link.ada_laptop in Map.keys(whole)
      assert whole[link.ada_laptop] == 1
      assert Map.take(whole, Map.keys(half)) == half

      # Every node the reconciler's comparison names for the event has one.
      Repo.delete!(job)
      owed = Enum.sort(Map.keys(whole))
      Repo.delete_all(Oban.Job)
      assert Enum.sort(Renders.stale_node_ids(slack_seconds: 0)) == owed

      # And a second run once those renders have gone queues each again, once.
      assert {:ok, again} = FarEndsWorker.fan_out(org)
      assert Enum.sort(Enum.uniq(for job <- again, do: job.args["node_id"])) == owed
      assert Enum.sort(Map.keys(priorities_of_all())) == owed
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

  # No service moves here, and no place in the other organization: what its
  # nodes are given of the export is the ports of the tag the node has now.
  describe "an exported node given another exported tag" do
    @describetag linked: true

    test "has the other organization's nodes queued, and they are given the tag's ports" do
      %{link: link, host: host, to: to} = exported!("tcp:5432-5433")
      export = &~s({ "to": "#{link.acme_org.slug}", "dst": ["#{&1}"], "ip": ["tcp:#{&2}"] })

      call!(link.cred, :put, "/networks/#{link.partner}/policy", 200, %{
        policy: """
        {
          "tagOwners": { "tag:shared-db": ["*"], "tag:replica": ["*"] },
          "exports": [ #{export.("tag:shared-db", 5432)}, #{export.("tag:replica", 5433)} ]
        }
        """
      })

      run_queue()
      assert ranges(link.ada_laptop, to) == [[5432, 5432]]

      tags = "/networks/#{link.partner}/nodes/#{host}/tags"
      call!(link.cred, :put, tags, 200, %{tags: ["tag:replica"]}, acting(link.ops_id))
      assert link.ada_laptop in queued()

      run_queue()
      assert ranges(link.ada_laptop, to) == [[5433, 5433]]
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

  # ── Documents ─────────────────────────────────────────────────────────────

  # Whether the set of ports the reconciler's statement reads off a document
  # holds the port, asked of the database. It is asked of the path the
  # statement used to ask of each port as well, and the two must agree.
  defp path_names_port?(document, port) do
    %Postgrex.Result{rows: [[in_the_set?, by_path?]]} =
      Repo.query!(
        "SELECT coalesce($2::int::numeric <@ #{Renders.named_ports("d.document")}, false), " <>
          "jsonb_path_exists(d.document, '#{@path_before}', jsonb_build_object('port', $2::int)) " <>
          "FROM (SELECT $1::text::jsonb AS document) d",
        [Jason.encode!(document), port]
      )

    assert in_the_set? == by_path?, inspect(document)
    in_the_set?
  end

  # A document made at random, to `depth`: most often a map, and otherwise a
  # list or a scalar. A map often has `port_ranges` among its keys, and what
  # is under that key is most often what the parser writes there or one step
  # from it, so that the port is named about as often as not.
  defp random_document(port, depth) do
    case :rand.uniform(if depth == 0, do: 2, else: 10) do
      roll when roll <= 2 ->
        random_scalar(port)

      roll when roll <= 4 ->
        for _member <- 1..(:rand.uniform(4) - 1)//1, do: random_document(port, depth - 1)

      _map ->
        Map.new(1..(:rand.uniform(4) - 1)//1, fn _key ->
          case Enum.random(["port_ranges", "port_ranges", "acls", "dst", "ip", "grants", "a"]) do
            "port_ranges" -> {"port_ranges", random_ranges(port, depth - 1)}
            key -> {key, random_document(port, depth - 1)}
          end
        end)
    end
  end

  defp random_ranges(port, depth) do
    case :rand.uniform(10) do
      roll when roll <= 7 ->
        for _range <- 1..(:rand.uniform(4) - 1)//1, do: random_range(port, depth)

      8 ->
        random_range(port, depth)

      _anything ->
        random_document(port, depth)
    end
  end

  defp random_range(port, depth) do
    case :rand.uniform(20) do
      roll when roll <= 11 -> [first_port(port), last_port(port)]
      roll when roll <= 13 -> [first_port(port), last_port(port), random_scalar(port)]
      roll when roll <= 15 -> [several(port, &first_port/1), several(port, &last_port/1)]
      16 -> [first_port(port)]
      17 -> []
      18 -> random_scalar(port)
      _anything -> random_document(port, depth)
    end
  end

  # The first port of a range and the last: most often a number on the side
  # of the port that holds it, and otherwise anything.
  defp first_port(port) do
    case :rand.uniform(10) do
      roll when roll <= 6 -> Enum.random([0, port, port - 1, port - 0.5])
      _anything -> random_scalar(port)
    end
  end

  defp last_port(port) do
    case :rand.uniform(10) do
      roll when roll <= 6 -> Enum.random([65_535, port, port + 1, port + 0.5])
      _anything -> random_scalar(port)
    end
  end

  # One end, or a list where one end should be: of ends, or of anything.
  defp several(port, an_end) do
    case :rand.uniform(3) do
      1 -> an_end.(port)
      2 -> for _member <- 1..(:rand.uniform(3) - 1)//1, do: an_end.(port)
      3 -> for _member <- 1..:rand.uniform(2), do: random_document(port, 1)
    end
  end

  defp random_scalar(port) do
    Enum.random([
      port,
      port,
      port - 1,
      port + 1,
      0,
      65_535,
      port + 0.5,
      port - 0.5,
      Integer.to_string(port),
      "*",
      true,
      false,
      nil
    ])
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

  # The id of the runner's door on the context's own machine.
  defp door_id(ctx) do
    Repo.one!(
      from(s in NodeService, where: s.node_id == ^ctx.node and s.port == @door, select: s.id)
    )
  end

  # A runner's door declared, and every render it owed run.
  defp door!(ctx) do
    assert declared_by_heartbeat(ctx) == :declared
    run_queue()
    assert stored(ctx, ctx.other) == @shut
    Repo.one!(from(s in NodeService, where: s.port == @door, select: s.id))
  end

  # The node of every render job waiting, each once, in order, once every
  # fan-out an event left has run.
  defp queued do
    fan_out()
    queued_before_the_fan_out()
  end

  # The nodes the event's own transaction queued a render of.
  defp queued_before_the_fan_out do
    for(%{args: args} <- all_enqueued(worker: RenderWorker), do: args["node_id"])
    |> Enum.uniq()
    |> Enum.sort()
  end

  # The organizations an event left a fan-out waiting for, one for each job.
  defp fan_outs do
    Enum.sort(for job <- all_enqueued(worker: FarEndsWorker), do: job.args["organization_id"])
  end

  # The fan-out jobs that wait for an organization, oldest first.
  defp fan_out_jobs(organization) do
    all_enqueued(worker: FarEndsWorker)
    |> Enum.filter(&(&1.args["organization_id"] == organization))
    |> Enum.sort_by(& &1.id)
  end

  # The priority of every render job waiting, by its node, as the queue
  # stands: no fan-out is run. One job a node.
  defp priorities_of_all do
    jobs = all_enqueued(worker: RenderWorker)
    by_node = Map.new(jobs, &{&1.args["node_id"], &1.priority})
    assert map_size(by_node) == length(jobs)
    by_node
  end

  # Runs every fan-out that waits, as a queue would: the stored job, outside
  # any transaction of the test's. Answers how many ran.
  defp fan_out do
    jobs = Enum.sort_by(all_enqueued(worker: FarEndsWorker), & &1.id)

    for job <- jobs, Repo.get(Oban.Job, job.id).state != "cancelled" do
      assert :ok = FarEndsWorker.perform(job)
      Repo.delete!(job)
    end
    |> length()
  end

  # The priority of every render job waiting, by its node, once every
  # fan-out has run. One job a node.
  defp priorities do
    fan_out()
    jobs = all_enqueued(worker: RenderWorker)
    by_node = Map.new(jobs, &{&1.args["node_id"], &1.priority})
    assert map_size(by_node) == length(jobs)
    by_node
  end

  # Has the queue take every job that waits, one at a time, and answers the
  # nodes in the order their renders ran. `cancelled` is how many of the
  # waiting jobs will not run, where a render cancels a second job waiting
  # for its node. One at a time because that is the order Oban fetches in:
  # of the jobs it takes together, which a queue then runs side by side, it
  # promises no order.
  defp taken_in_order(cancelled \\ 0) do
    fan_out()
    test = self()
    handler = "taken-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:sixnet, :overlay, :render],
      fn _event, _measured, %{node_id: node}, _config -> send(test, {:rendered, node}) end,
      nil
    )

    waiting = length(all_enqueued(worker: RenderWorker)) - cancelled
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

  # Runs the render jobs that wait and no fan-out, and leaves the fan-outs.
  defp run_queue_keeping_the_fan_outs do
    for node <- queued_before_the_fan_out(),
        do: assert(:ok = perform_job(RenderWorker, %{"node_id" => node}))

    Repo.delete_all(from(job in Oban.Job, where: job.worker == "Sixnet.Overlay.RenderWorker"))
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
