defmodule SixnetWeb.Api.GatewayPlacementTest do
  @moduledoc """
  The job that places the installation's gateway, each minute, in every open
  network that holds a place and has no gateway, and what `health` says of a
  network's gateway.

  A node is rendered for all its networks or for none, so a network left with
  the gateway placed and no approved listener makes the gateway's node wait
  for every network. Before the job, the next enrolment minted in that network
  ended it. Each test here makes such a network, runs one pass, and looks at
  the gateway's node and at the network's `health`.
  """

  use SixnetWeb.ConnCase, async: false
  use Oban.Testing, repo: Sixnet.Repo

  import Ecto.Query
  import ExUnit.CaptureLog
  import Sixnet.AccountsFixtures, only: [machine_fixture: 1, system_org_fixture: 0]
  import Sixnet.OverlayFixtures, only: [overlay_scope_fixture: 0, platform_scope: 1]
  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.Overlay
  alias Sixnet.Overlay.GatewayPlacementWorker
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaim
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeGrantEvent
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.NodeServiceEvent
  alias Sixnet.Overlay.Nodes
  alias Sixnet.Overlay.Platform
  alias Sixnet.Overlay.RenderMark
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Overlay.Services
  alias Sixnet.Repo
  alias Sixnet.Tenants

  setup do
    :persistent_term.erase({GatewayPlacementWorker, :causes})
    # What is no longer so is info, below the test env's level.
    Logger.put_module_level(GatewayPlacementWorker, :info)

    on_exit(fn ->
      :persistent_term.erase({GatewayPlacementWorker, :causes})
      Logger.delete_module_level(GatewayPlacementWorker)
    end)

    platform!()
    {:ok, _tenant, credential} = Tenants.create("tenant-#{System.unique_integer([:positive])}")
    run_jobs()

    %{credential: credential, gateway: Platform.gateway_node()}
  end

  defp run_jobs,
    do: Oban.drain_queue(queue: :overlay, with_recursion: true, with_safety: false)

  defp actor(network), do: Actor.system(:test, network_id: network)

  # A network of the tenant's with the gateway placed and a server in it.
  defp served!(credential) do
    network = network!(credential)
    :ok = place_gateway!(credential, network)
    machine_node!(credential, network)
    run_jobs()
    network
  end

  # The network's gateway listener that is not removed, in whatever status.
  defp listener(network) do
    Repo.one(
      from(service in NodeService,
        where: service.organization_id == ^network,
        where: service.kind == :gateway and service.status != :removed
      )
    )
  end

  # What a placement leaves when its third transaction fails: the listener
  # declared and not approved.
  defp declared!(network) do
    Repo.update_all(from(s in NodeService, where: s.id == ^listener(network).id),
      set: [status: :declared]
    )

    :ok
  end

  defp remove!(network) do
    {:ok, _removed} = Services.remove(actor(network), listener(network), "taken out of service")
    run_jobs()
    :ok
  end

  # One pass, and what it logged of its own.
  defp pass do
    log = capture_log(fn -> assert :ok = perform_job(GatewayPlacementWorker, %{}) end)
    run_jobs()
    log |> String.split("\n") |> Enum.filter(&(&1 =~ "gateway")) |> Enum.join("\n")
  end

  # How the gateway's own node is rendered now.
  defp outcome(gateway) do
    {:ok, _jobs} = RenderWorker.enqueue([gateway.id])
    run_jobs()
    Repo.get!(RenderMark, gateway.id).outcome
  end

  defp place_of(node, network),
    do: Repo.get_by(NodeGrant, node_id: node.id, organization_id: network)

  # Every fact the two ledgers a placement writes hold for the network.
  defp facts(network) do
    for ledger <- [NodeGrantEvent, NodeServiceEvent] do
      Repo.aggregate(from(event in ledger, where: event.organization_id == ^network), :count)
    end
  end

  defp status(credential, network) do
    %{"gateway" => gateway} = call!(credential, :get, "/networks/#{network}/health", 200)
    assert Map.keys(gateway) == ["status"]
    gateway["status"]
  end

  # Another of the platform's machines, joined, with no place yet.
  defp second_gateway! do
    platform = platform_scope(overlay_scope_fixture())
    machine = machine_fixture(%{organization: system_org_fixture()})
    node = %{name: "gateway-two", machine_id: machine.id, head_node_id: "hn-gateway-two"}
    {:ok, new} = Overlay.enroll_node(platform, node)
    {platform, new}
  end

  defp queries(fun) do
    test = self()
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        handler,
        [:sixnet, :repo, :query],
        fn _event, _measurements, metadata, _config ->
          if self() == test, do: send(test, {:query, metadata.query})
        end,
        nil
      )

    fun.()
    :telemetry.detach(handler)

    Stream.repeatedly(fn -> receive(do: ({:query, query} -> query), after: (0 -> nil)) end)
    |> Enum.take_while(& &1)
  end

  describe "a pass" do
    test "finishes a placement that left the listener declared and not approved",
         %{credential: credential, gateway: gateway} do
      network = served!(credential)
      assert status(credential, network) == "approved"

      :ok = declared!(network)
      assert outcome(gateway) == :awaiting_gateway
      assert status(credential, network) == "declared"

      assert pass() == ""
      assert listener(network).status == :approved
      assert outcome(gateway) in [:rendered, :unchanged]
      assert status(credential, network) == "approved"
    end

    # An enrolment places the gateway before its device exists. The first of a
    # placement's three transactions, alone, is what one that stopped there
    # leaves: the gateway's address in a network with nothing else in it.
    test "finishes one that left the gateway its address and nothing else, in a network " <>
           "with no device",
         %{credential: credential, gateway: gateway} do
      network = network!(credential)
      assert status(credential, network) == "none"
      assert Grants.networks_without_gateway() == []

      {:ok, _grant} =
        Grants.grant(actor(Network.platform_id()), gateway, Repo.get!(Network, network))

      run_jobs()
      assert [%Network{id: ^network}] = Grants.networks_without_gateway()
      assert outcome(gateway) == :awaiting_gateway
      assert status(credential, network) == "none"

      assert pass() == ""
      assert listener(network).status == :approved
      assert outcome(gateway) in [:rendered, :unchanged]
      assert status(credential, network) == "approved"
    end

    test "places the gateway in a network where a device has a place and the gateway never " <>
           "had one",
         %{credential: credential, gateway: gateway} do
      network = network!(credential)
      machine_node!(credential, network)
      refute place_of(gateway, network)
      assert status(credential, network) == "none"

      assert pass() == ""
      assert %NodeGrant{status: :active} = place_of(gateway, network)
      assert listener(network).node_id == gateway.id
      assert status(credential, network) == "approved"
    end

    test "leaves a network with nothing in it, one whose only place has ended, a closed one, " <>
           "and one that has its gateway",
         %{credential: credential} do
      served = served!(credential)
      empty = network!(credential)

      left = network!(credential)
      gone = machine_node!(credential, left)
      call!(credential, :delete, "/networks/#{left}/nodes/#{gone}", 200)
      run_jobs()
      assert %NodeGrant{status: status} = place_of(%{id: gone}, left)
      assert status != :active

      closed = network!(credential)
      machine_node!(credential, closed)
      call!(credential, :put, "/networks/#{closed}/closure", 200)
      run_jobs()

      before = Enum.map([served, empty, left, closed], &facts/1)
      assert Grants.networks_without_gateway() == []
      assert pass() == ""
      assert Enum.map([served, empty, left, closed], &facts/1) == before
    end

    test "with nothing to do asks three questions, whatever the number of networks, and " <>
           "writes nothing",
         %{credential: credential} do
      served!(credential)
      one = queries(fn -> assert :ok = perform_job(GatewayPlacementWorker, %{}) end)

      for _ <- 1..4, do: served!(credential)
      five = queries(fn -> assert :ok = perform_job(GatewayPlacementWorker, %{}) end)

      assert length(one) == 3
      assert length(five) == 3
      assert Enum.all?(five, &String.starts_with?(&1, "SELECT"))
    end

    test "does nothing while the installation has no gateway", %{credential: credential} do
      network = served!(credential)
      :ok = declared!(network)
      :ok = remove!(Network.platform_id())
      assert is_nil(Platform.gateway_node())

      before = facts(network)
      assert pass() == ""
      assert facts(network) == before
      assert listener(network).status == :declared
    end

    # A pass with no gateway cannot ask whether a cause still stands. It says
    # nothing of one, and the pass that next has a gateway says what is so.
    test "says nothing of a cause that stands while the installation has no gateway",
         %{credential: credential, gateway: old} do
      network = served!(credential)
      :ok = remove!(network)
      assert pass() =~ "[error] Network #{network} has no gateway"

      :ok = remove!(Network.platform_id())
      assert is_nil(Platform.gateway_node())
      assert pass() == ""

      assert :persistent_term.get({GatewayPlacementWorker, :causes}) == [
               {:removed, network, old.id}
             ]

      # Another node is the gateway, and is placed where the old one's
      # listener was removed: the cause is over, and is said to be once.
      {platform, new} = second_gateway!()
      {:ok, _placed} = Overlay.place_gateway(platform, new, Overlay.platform_organization())
      run_jobs()

      assert pass() =~ "[info] No longer so: Network #{network} has no gateway"
      assert listener(network).node_id == new.id
      assert pass() == ""
    end

    test "is one job for its minute among those waiting and running, and is tried once" do
      insert = fn -> Oban.insert(GatewayPlacementWorker.new(%{})) end

      state! = fn id, state ->
        Repo.update_all(from(job in Oban.Job, where: job.id == ^id), set: [state: state])
      end

      assert {:ok, %Oban.Job{conflict?: false, id: id, max_attempts: 1}} = insert.()
      assert {:ok, %Oban.Job{conflict?: true, id: ^id}} = insert.()

      # A pass that is still running when the next minute comes.
      state!.(id, "executing")
      assert {:ok, %Oban.Job{conflict?: true, id: ^id}} = insert.()

      state!.(id, "completed")
      assert {:ok, %Oban.Job{conflict?: false, id: next}} = insert.()
      assert next != id
    end
  end

  describe "a listener removed on the node that is still the gateway" do
    test "is left as it is, said once, and said to be over when it is",
         %{credential: credential, gateway: gateway} do
      network = served!(credential)
      :ok = remove!(network)
      assert outcome(gateway) == :awaiting_gateway
      assert status(credential, network) == "removed"

      before = facts(network)
      log = pass()
      assert log =~ "[error] Network #{network} has no gateway"
      assert log =~ "the listener of the gateway's node #{gateway.id} there was removed"
      assert facts(network) == before
      assert is_nil(listener(network))
      assert status(credential, network) == "removed"

      # A cause that stands is not said again.
      assert pass() == ""
      assert facts(network) == before

      # The place ended, the network is another case: see the next test. The
      # removal is no longer what is reported.
      {:ok, _ended} = Grants.deactivate(actor(network), place_of(gateway, network), "moved")
      run_jobs()
      assert pass() =~ "[info] No longer so: Network #{network} has no gateway: the listener"
    end

    test "is refused by name, by a placement, with nothing written",
         %{credential: credential, gateway: gateway} do
      network = served!(credential)
      :ok = remove!(network)
      before = facts(network)

      assert Platform.place_gateway(actor(Network.platform_id()), gateway, %{id: network}) ==
               {:error, :gateway_removed}

      assert facts(network) == before

      # An enrolment there answers as it did, and the log names the reason.
      machine = machine!(credential, network)
      path = "/networks/#{network}/subjects/#{machine}/enrollments"

      log =
        capture_log(fn ->
          assert call!(credential, :post, path, 409) == %{"error" => "no_gateway"}
        end)

      assert log =~ "could not place the platform gateway #{gateway.id}"
      assert log =~ ":gateway_removed"
    end

    # The pass asks in which networks the listener was removed once for all
    # of them, and asks for no placement there.
    test "costs a pass one question more, whatever the number of such networks",
         %{credential: credential} do
      # The error line of each is the pass's own, and is not this test's.
      count = fn ->
        capture_log(fn ->
          asked = queries(fn -> assert :ok = perform_job(GatewayPlacementWorker, %{}) end)
          send(self(), {:asked, length(asked)})
        end)

        assert_received {:asked, asked}
        asked
      end

      :ok = remove!(served!(credential))
      one = count.()

      for _ <- 1..4, do: :ok = remove!(served!(credential))
      assert length(Grants.networks_without_gateway()) == 5
      assert {one, count.()} == {4, 4}
    end

    # That one question is the one a placement asks of a single network, so
    # the pass reports a removal exactly where a placement would be refused
    # for it.
    test "is named by the pass exactly where a placement is refused for it",
         %{credential: credential, gateway: gateway} do
      agree = fn network ->
        named? = MapSet.member?(Platform.gateway_removed_in(gateway), network)
        answer = Platform.place_gateway(actor(Network.platform_id()), gateway, %{id: network})
        assert named? == (answer == {:error, :gateway_removed})
        named?
      end

      network = served!(credential)
      refute agree.(network)
      :ok = declared!(network)
      refute agree.(network)
      :ok = remove!(network)
      assert agree.(network)

      # A removed listener of another kind on the gateway's node is not a
      # removed gateway: the network is one the gateway is to be placed in.
      other = served!(credential)

      Repo.update_all(from(s in NodeService, where: s.id == ^listener(other).id),
        set: [kind: :vmrunner, port: 7470, status: :removed]
      )

      assert status(credential, other) == "none"
      refute agree.(other)
      assert listener(other).status == :approved

      # Another node's listener standing there is refused for that.
      {platform, new} = second_gateway!()
      {:ok, _grant} = Grants.grant(actor(network), new, Repo.get!(Network, network))

      {:ok, %NodeService{status: :declared}} =
        Services.declare(platform, new, %{
          organization_id: network,
          kind: :gateway,
          port: 443,
          destination: nil
        })

      refute agree.(network)

      # And a place that ended, for that: see the next test.
      ended = served!(credential)
      :ok = remove!(ended)
      {:ok, _ended} = Grants.deactivate(actor(ended), place_of(gateway, ended), "moved")
      refute agree.(ended)
    end

    # A place that ended is never given again, so the network cannot have this
    # node. That is reported, pass after pass as one cause, and nothing is
    # written.
    test "and whose place was then ended is reported as refused",
         %{credential: credential, gateway: gateway} do
      network = served!(credential)
      :ok = remove!(network)
      {:ok, _ended} = Grants.deactivate(actor(network), place_of(gateway, network), "moved")
      run_jobs()
      assert outcome(gateway) in [:rendered, :unchanged]
      assert status(credential, network) == "none"

      before = facts(network)
      log = pass()
      assert log =~ "[error] Network #{network} has no gateway: node #{gateway.id} could not be"
      assert pass() == ""
      assert facts(network) == before
      assert place_of(gateway, network).status != :active
    end
  end

  # Every refusal a placement has, through the operator's door, in a network
  # with a device in it and no gateway. Each leaves the network's facts as
  # they were and the node asked for with no place there.
  describe "a placement that is refused" do
    setup %{credential: credential} do
      network = network!(credential)
      machine_node!(credential, network)
      run_jobs()
      %{network: network, platform: platform_scope(overlay_scope_fixture())}
    end

    defp refused(ctx, %Node{} = node, refusal) do
      before = facts(ctx.network)

      places =
        Repo.aggregate(from(g in NodeGrant, where: g.organization_id == ^ctx.network), :count)

      answer = Overlay.place_gateway(ctx.platform, node, Repo.get!(Network, ctx.network))

      case refusal do
        :changeset -> assert {:error, %Ecto.Changeset{}} = answer
        refusal -> assert answer == {:error, refusal}
      end

      assert facts(ctx.network) == before

      assert Repo.aggregate(
               from(g in NodeGrant, where: g.organization_id == ^ctx.network),
               :count
             ) ==
               places

      assert is_nil(listener(ctx.network))
    end

    # An operator's wrong node id. Before the test of whose machine it is was
    # asked first, the node was given an address here and refused only then.
    test "for a tenant's own server, or a person's device, gives it no address",
         %{credential: credential} = ctx do
      home = served!(credential)
      server = Repo.get!(Node, machine_node!(credential, home))
      refused(ctx, server, :gateway_not_platform_owned)
      assert is_nil(place_of(server, ctx.network))

      person = member!(credential, home)
      path = "/networks/#{home}/members/#{person}/enrollments"
      %{"enrollment" => material} = call!(credential, :post, path, 201, %{label: "laptop"})
      laptop = Repo.get!(Node, register!(material).id)
      refused(ctx, laptop, :kind_not_allowed_for_owner)
      assert is_nil(place_of(laptop, ctx.network))

      # The pass then places the gateway, and neither node is beside it.
      assert pass() == ""
      assert listener(ctx.network).status == :approved
      assert is_nil(place_of(server, ctx.network))
      assert is_nil(place_of(laptop, ctx.network))
    end

    test "for a node of the platform's that was revoked", ctx do
      {_platform, new} = second_gateway!()
      {:ok, revoked} = Nodes.revoke(actor(Network.platform_id()), new, "gone")
      refused(ctx, revoked, :node_not_active)
    end

    test "for another node while one's listener stands, and for a node whose listener was " <>
           "removed, and for one whose place ended",
         %{gateway: gateway} = ctx do
      {_platform, new} = second_gateway!()

      {:ok, _placed} =
        Overlay.place_gateway(ctx.platform, gateway, Repo.get!(Network, ctx.network))

      run_jobs()

      still = fn refusal ->
        before = facts(ctx.network)

        answer =
          Overlay.place_gateway(ctx.platform, refusal.node, Repo.get!(Network, ctx.network))

        assert facts(ctx.network) == before
        answer
      end

      assert still.(%{node: new}) == {:error, :gateway_already_placed}
      assert is_nil(place_of(new, ctx.network))

      :ok = remove!(ctx.network)
      assert still.(%{node: gateway}) == {:error, :gateway_removed}

      {:ok, _ended} =
        Grants.deactivate(actor(ctx.network), place_of(gateway, ctx.network), "moved")

      run_jobs()
      assert {:error, %Ecto.Changeset{}} = still.(%{node: gateway})
    end
  end

  describe "a network whose gateway listener is another node's" do
    test "is left to an operator by a pass, which reports it",
         %{credential: credential, gateway: gateway} do
      network = served!(credential)
      {platform, new} = second_gateway!()

      # A move's first two steps: the platform's own network names the new
      # node. This network still has the old node's listener, only declared.
      :ok = remove!(Network.platform_id())
      {:ok, _placed} = Overlay.place_gateway(platform, new, Overlay.platform_organization())
      assert Platform.gateway_node().id == new.id
      :ok = declared!(network)

      before = facts(network)
      log = pass()
      assert log =~ "[error] Network #{network} has no gateway: node #{new.id} could not be"
      assert log =~ ":gateway_already_placed"
      refute place_of(new, network)
      assert facts(network) == before
      assert listener(network).node_id == gateway.id
    end
  end

  describe "a pass beaten to a network" do
    # Something else gives the network its gateway between the pass's question
    # and its placement there. Here it is an operator placing another of the
    # platform's nodes, so the pass's own placement is refused.
    test "by another placement is refused there and reports nothing",
         %{credential: credential, gateway: gateway} do
      network = network!(credential)
      machine_node!(credential, network)
      {platform, new} = second_gateway!()
      test = self()
      handler = {__MODULE__, make_ref()}

      :ok =
        :telemetry.attach(
          handler,
          [:sixnet, :repo, :query],
          fn _event, _measurements, %{query: query}, _config ->
            if self() == test and query =~ ~s(FROM "networks") and query =~ "exists" and
                 !Process.put(handler, true) do
              {:ok, _placed} = Overlay.place_gateway(platform, new, Repo.get!(Network, network))
              send(test, handler)
            end
          end,
          nil
        )

      log = pass()
      :telemetry.detach(handler)
      assert_received ^handler

      assert log == ""
      assert listener(network).node_id == new.id
      refute place_of(gateway, network)
      assert status(credential, network) == "approved"
    end
  end

  describe "in a move of the gateway" do
    test "each network whose old listener was removed is given the new node by one pass",
         %{credential: credential, gateway: old} do
      first = served!(credential)
      second = served!(credential)
      {platform, new} = second_gateway!()

      :ok = remove!(Network.platform_id())
      {:ok, _placed} = Overlay.place_gateway(platform, new, Overlay.platform_organization())
      run_jobs()

      for network <- [first, second], do: :ok = remove!(network)
      assert outcome(old) == :awaiting_gateway
      # The old node keeps its place and has lost its listener: `removed`.
      assert status(credential, first) == "removed"

      assert pass() == ""

      for network <- [first, second] do
        assert %NodeService{status: :approved} = service = listener(network)
        assert service.node_id == new.id
        assert status(credential, network) == "approved"
      end

      assert outcome(new) in [:rendered, :unchanged]
    end
  end

  test "the job is run each minute" do
    crontab =
      Application.fetch_env!(:sixnet, Oban)[:plugins]
      |> Keyword.fetch!(Oban.Plugins.Cron)
      |> Keyword.fetch!(:crontab)

    assert {"* * * * *", GatewayPlacementWorker} in crontab
  end

  describe "one network" do
    # The first network's placement raises: a trigger refuses the fact that
    # gives the gateway its address there, with an error no writer expects.
    test "whose placement raises does not hold the next", %{credential: credential} do
      first = network!(credential)
      second = network!(credential)
      for network <- [first, second], do: machine_node!(credential, network)
      assert [%Network{id: ^first}, %Network{id: ^second}] = Grants.networks_without_gateway()

      Repo.query!("""
      CREATE FUNCTION pg_temp.refuse_a_network() RETURNS trigger AS $$
      BEGIN
        IF NEW.organization_id = '#{first}' THEN
          RAISE EXCEPTION 'refused by the test';
        END IF;
        RETURN NEW;
      END
      $$ LANGUAGE plpgsql
      """)

      Repo.query!("""
      CREATE TRIGGER refuse_a_network BEFORE INSERT ON #{NodeGrantEvent.__schema__(:source)}
      FOR EACH ROW EXECUTE FUNCTION pg_temp.refuse_a_network()
      """)

      log = pass()
      assert log =~ "[error] Network #{first} has no gateway"
      assert log =~ "Postgrex.Error"
      assert is_nil(listener(first))
      assert listener(second).status == :approved
      assert status(credential, second) == "approved"
    end
  end

  describe "one network whose placement" do
    # Nothing in the database makes a placement exit or throw, so the pass is
    # handed one that does, for the first network, and the real one for the
    # second.
    for {how, cause} <- [exits: "{:exit, :timeout}", throws: "{:throw, :unnamed}"] do
      test "#{how} does not hold the next", %{credential: credential, gateway: gateway} do
        first = network!(credential)
        second = network!(credential)
        for network <- [first, second], do: machine_node!(credential, network)
        networks = Grants.networks_without_gateway()
        assert [%Network{id: ^first}, %Network{id: ^second}] = networks

        place = fn
          _gateway, %Network{id: ^first} ->
            case unquote(how) do
              :exits -> exit({:timeout, {GenServer, :call, [self(), :checkout, 5_000]}})
              :throws -> throw({"a ball", make_ref()})
            end

          gateway, network ->
            Platform.place_gateway(actor(Network.platform_id()), gateway, network)
        end

        run = fn ->
          capture_log(fn ->
            assert :ok = GatewayPlacementWorker.pass(gateway, networks, place)
          end)
        end

        log = run.()

        assert log =~
                 "[error] Network #{first} has no gateway: node #{gateway.id} could not be " <>
                   "placed there, " <> unquote(cause)

        assert listener(second).status == :approved

        # The same cause at the next pass is not said again.
        assert run.() == ""
      end
    end
  end

  describe "`health` says of the network's gateway" do
    # A render of a node in the network is the judge: `approved` where it is
    # rendered, and no other word; any other word where it waits.
    test "`approved` exactly where a node in the network is rendered, through every state here",
         %{credential: credential, gateway: gateway} do
      network = served!(credential)
      server = %{id: machine_node!(credential, network)}
      run_jobs()

      agree = fn ->
        rendered? = outcome(server) in [:rendered, :unchanged]
        assert rendered? or outcome(server) == :awaiting_gateway
        assert status(credential, network) == "approved" == rendered?
        assert is_nil(Grants.gateway_service(network)) == not rendered?
        rendered?
      end

      assert agree.()
      :ok = declared!(network)
      refute agree.()
      pass()
      assert agree.()

      # An approved listener is not the whole of the render's question: its
      # node's claim has to be a machine of the platform's, and live. Made
      # here by ending the claim where it is stored.
      claim = from(claim in NodeClaim, where: claim.node_id == ^gateway.id)
      Repo.update_all(claim, set: [ended_at: DateTime.utc_now()])
      assert listener(network).status == :approved
      refute agree.()
      # A listener that stands and does not serve is `declared`, whatever its
      # row says: the word is for a reader, who is told that it is not served.
      assert status(credential, network) == "declared"
      Repo.update_all(claim, set: [ended_at: nil])
      assert agree.()

      :ok = remove!(network)
      refute agree.()
      {:ok, _ended} = Grants.deactivate(actor(network), place_of(gateway, network), "moved")
      run_jobs()
      refute agree.()
    end

    test "`none` for an installation with no gateway, and nothing of the platform's node",
         %{credential: credential, gateway: gateway} do
      network = served!(credential)
      :ok = remove!(Network.platform_id())
      :ok = remove!(network)
      {:ok, _ended} = Grants.deactivate(actor(network), place_of(gateway, network), "moved")
      run_jobs()

      health = call!(credential, :get, "/networks/#{network}/health", 200)
      assert health["gateway"] == %{"status" => "none"}
      refute Jason.encode!(health) =~ gateway.id
    end

    test "nothing of another tenant's network", %{credential: credential} do
      network = served!(credential)
      {:ok, _tenant, other} = Tenants.create("other-#{System.unique_integer([:positive])}")

      assert call!(other, :get, "/networks/#{network}/health", 404) == %{"error" => "not_found"}
    end
  end
end
