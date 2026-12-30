defmodule Sixnet.Overlay.LockOrderTest do
  @moduledoc """
  Pins the inter-ledger lock order in `Sixnet.Overlay`'s moduledoc:

      node_grant_events → node_service_events → reach_grant_events →
      org_egress_events → network_policy_events

  One decision here cascades into several streams, each with its own
  per-organization advisory lock, and a writer that takes two of them in one
  order while another takes them in the other deadlocks the moment they
  overlap. This reads the SQL a single caller actually emits.

  The keys are read off the query's parameters rather than its text, because
  `pg_advisory_xact_lock(hashtextextended($1::text, 0))` is the same statement
  for every lock in the system and only `$1` says which.
  """

  use Sixnet.DataCase, async: true

  import Sixnet.AccountsFixtures
  import Sixnet.OrgLinkFixtures
  import Sixnet.OverlayFixtures
  import SixnetWeb.ApiHelpers, only: [call!: 6]

  alias Sixnet.Actor
  alias Sixnet.Overlay
  alias Sixnet.Overlay.EgressSelection
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.OwnerReach
  alias Sixnet.Overlay.EnrollmentFlow
  alias Sixnet.Overlay.Policies
  alias Sixnet.Overlay.Services
  alias Sixnet.Subjects.Subject

  @order ~w[node_grant_events node_service_events reach_grant_events org_egress_events network_policy_events]

  # The whole order, subject locks included: the enrollment in front of the
  # organizations' five, and the node's own stream behind all of them.
  # `Sixnet.Overlay`'s moduledoc says why — a node is downstream of every
  # decision here and nothing is reached from its stream — and names the single
  # exception this file does not assert: a FIRST registration locks a node id it minted
  # microseconds earlier, which no other writer can name and which therefore
  # cannot be half of a cycle. A rebind takes no org lock at all and obeys the
  # order in the ordinary way, so a rebind is what is pinned below.
  @whole_order ~w[
    user_grants
    enrollment_events
    node_grant_events
    node_service_events
    reach_grant_events
    org_egress_events
    network_policy_events
    node_events
    overlay
  ]

  @expires_at ~U[2036-08-28 10:00:00.000000Z]

  setup do
    stub_head!()

    scope = workos_user_org_scope_fixture()

    # The widest shape a cascade can meet: a server publishing a relay that the
    # organization has selected AND that something has a path to, plus a laptop
    # holding a path as grantee. Each of the four ledgers a cascade writes has
    # work to do.
    {server, server_grant} = machine_node(scope, "server")
    {laptop, laptop_grant} = machine_node(scope, "laptop")

    {:ok, relay} =
      Overlay.declare_service(scope, server, %{
        organization_id: scope.network_id,
        kind: :egress,
        port: 1080,
        destination: nil
      })

    {:ok, relay} = Overlay.approve_service(scope, relay, "the relay we run")

    {:ok, _egress} = Overlay.select_egress_service(scope, network_of(scope), relay.id)

    {:ok, _reach} =
      Overlay.grant_reach(scope, %{
        grantee_node_id: laptop.id,
        service_id: relay.id,
        basis: :explicit,
        basis_ref: nil,
        expires_at: @expires_at
      })

    %{
      scope: scope,
      server: server,
      server_grant: server_grant,
      laptop: laptop,
      laptop_grant: laptop_grant,
      relay: relay
    }
  end

  defp unique, do: System.unique_integer([:positive])

  defp machine_node(scope, name) do
    machine = machine_fixture(%{organization: network_of(scope)})

    {:ok, node} =
      Overlay.enroll_node(scope, %{
        name: "#{name}-#{unique()}",
        head_node_id: "hn-#{unique()}",
        machine_id: machine.id
      })

    {:ok, grant} = Overlay.grant_address(scope, node, network_of(scope))

    {node, grant}
  end

  test "Nodes.revoke/3 takes the org locks in order", ctx do
    locks =
      capture_org_locks(fn ->
        {:ok, _node} =
          Overlay.revoke_node(ctx.scope, ctx.server, network_of(ctx.scope), "seized")
      end)

    assert_in_order(locks, ctx.scope.network_id)
  end

  test "Grants.deactivate/3 takes the org locks in order", ctx do
    locks =
      capture_org_locks(fn ->
        {:ok, _grant} = Overlay.deactivate_address(ctx.scope, ctx.server_grant, "retired")
      end)

    assert_in_order(locks, ctx.scope.network_id)

    # And it really did take all five — an order over one lock proves nothing.
    assert Map.fetch!(locks, ctx.scope.network_id) == @order
  end

  test "Services.remove/3 takes the org locks in order", ctx do
    locks =
      capture_org_locks(fn ->
        {:ok, _service} = Overlay.remove_service(ctx.scope, ctx.relay, "stopped listening")
      end)

    assert_in_order(locks, ctx.scope.network_id)

    # `remove/3` takes three of the five; it has no business with node grants
    # or with the policy.
    assert Map.fetch!(locks, ctx.scope.network_id) ==
             ~w[node_service_events reach_grant_events org_egress_events]
  end

  # A heartbeat re-advertises its whole set every few seconds. A port already
  # holding its live listener is read without a lock, so beats do not queue
  # behind each other; only a port that needs a write takes the service lock.
  test "a heartbeat locks only when its port needs a write", ctx do
    {box, _grant} = user_node_fixture(ctx.scope)
    org_id = ctx.scope.network_id
    beat = fn -> Services.declare_advertised(box, [%{kind: "api", port: 8080}]) end

    first = capture_org_locks(fn -> {:ok, [_declared]} = beat.() end)
    assert Map.fetch!(first, org_id) == ~w[node_service_events]

    again = capture_org_locks(fn -> {:ok, [_live]} = beat.() end)
    assert again == %{}
  end

  test "a relay nothing reaches, on a node that is itself a grantee, still orders", ctx do
    # The shape that inverts the order when nobody takes the locks up front:
    # `remove_services/4` skips the reach grants (no path points at the relay)
    # and still deselects (the organization selected it), so org egress would be
    # locked BEFORE the reach grants that `revoke_for_grantee_in_org/4` then
    # withdraws. It is the one shape the wide setup above does not produce.
    {:ok, _service} = Overlay.remove_service(ctx.scope, ctx.relay, "no longer reachable")

    {:ok, unreached} =
      Overlay.declare_service(ctx.scope, ctx.server, %{
        organization_id: ctx.scope.network_id,
        kind: :egress,
        port: 1081,
        destination: nil
      })

    {:ok, unreached} = Overlay.approve_service(ctx.scope, unreached, "the relay we run")

    {:ok, _egress} =
      Overlay.select_egress_service(ctx.scope, network_of(ctx.scope), unreached.id)

    # And the server is the grantee of a path of its own, to a service on the
    # laptop, so the grantee half has work after the service half.
    {:ok, elsewhere_service} =
      Overlay.declare_service(ctx.scope, ctx.laptop, %{
        organization_id: ctx.scope.network_id,
        kind: :db,
        port: 5432,
        destination: "10.0.0.4:5432"
      })

    {:ok, _reach} =
      Overlay.grant_reach(ctx.scope, %{
        grantee_node_id: ctx.server.id,
        service_id: elsewhere_service.id,
        basis: :db_grant,
        basis_ref: elsewhere_service.id,
        expires_at: @expires_at
      })

    locks =
      capture_org_locks(fn ->
        {:ok, _grant} = Overlay.deactivate_address(ctx.scope, ctx.server_grant, "retired")
      end)

    assert_in_order(locks, ctx.scope.network_id)
    assert Map.fetch!(locks, ctx.scope.network_id) == @order
  end

  test "revoking a node that spans two organizations orders each of them", ctx do
    elsewhere = bound_to(ctx.scope, organization_fixture())
    {:ok, _grant} = Overlay.grant_address(elsewhere, ctx.laptop, network_of(elsewhere))

    locks =
      capture_org_locks(fn ->
        {:ok, _node} = Overlay.revoke_node(ctx.scope, ctx.laptop, network_of(ctx.scope), "lost")
      end)

    for organization_id <- [ctx.scope.network_id, elsewhere.network_id] do
      assert_in_order(locks, organization_id)
    end
  end

  # Two callers that each need both organizations' locks take them in the order
  # of the organizations' ids, one organization's whole and then the next's.
  test "the locks of two organizations are taken in the order of their ids, however they are named",
       ctx do
    elsewhere = bound_to(ctx.scope, organization_fixture())
    {:ok, _grant} = Overlay.grant_address(elsewhere, ctx.laptop, network_of(elsewhere))
    ids = Enum.sort([ctx.scope.network_id, elsewhere.network_id])
    in_order = for id <- ids, table <- @order, do: "#{table}:org:#{id}"

    named_backwards =
      capture_lock_keys(fn ->
        {:ok, :ok} =
          Repo.transaction(fn -> Grants.lock_organizations(Enum.reverse(ids)) end)
      end)

    assert named_backwards == in_order

    # A node in both, whose own lock comes after every one of them.
    revoked =
      capture_lock_keys(fn ->
        {:ok, _node} = Overlay.revoke_node(ctx.scope, ctx.laptop, network_of(ctx.scope), "lost")
      end)

    assert Enum.take(revoked, length(in_order) + 1) ==
             in_order ++ ["node_events:#{ctx.laptop.id}"]
  end

  test "deselecting a removed relay locks before it reads, and locks even with nothing to do",
       ctx do
    # A relay nothing has selected: the read below finds no row, and the lock is
    # taken anyway. A writer that takes a lock only sometimes has no place in an
    # order — and a read that decides "nothing to do" outside the lock is a
    # check-then-act `select_service/3` can win.
    {:ok, spare} =
      Overlay.declare_service(ctx.scope, ctx.server, %{
        organization_id: ctx.scope.network_id,
        kind: :db,
        port: 5432,
        destination: "10.0.0.4:5432"
      })

    queries =
      capture_queries(fn ->
        {:ok, :not_selected} =
          EgressSelection.deselect_removed_service(ctx.scope, Repo.get!(NodeService, spare.id))
      end)

    lock =
      Enum.find_index(queries, &org_lock_for?(&1, "org_egress_events", ctx.scope.network_id))

    read = Enum.find_index(queries, &reads_org_egress?/1)

    assert lock, "the org egress lock was never taken: #{inspect(queries)}"
    assert read, "org_egress was never read: #{inspect(queries)}"

    assert lock < read,
           "the selection was read before the lock that protects it: #{inspect(queries)}"
  end

  test "a rebind takes the node's own lock after the enrollment's, and no org lock", ctx do
    enrollment = issued_enrollment(ctx.scope)

    callback = %{
      preauth_key_id: enrollment.preauth_key_id,
      node_key: "nodekey:#{unique()}",
      machine_key: "mkey:#{unique()}",
      head_node_id: "hn-#{unique()}"
    }

    # The first registration is the documented exception — it locks a node id
    # it minted in the same call — so it is done outside the capture. What is
    # pinned here is the retry: the head came round again with a new id of its
    # own, and this is the shape the rule has to hold for.
    {:ok, _answer} = Overlay.head_register(callback)

    tables =
      capture_lock_tables(fn ->
        {:ok, _answer} = Overlay.head_register(%{callback | head_node_id: "hn-#{unique()}"})
      end)

    assert tables == ~w[user_grants enrollment_events node_events]
    assert_whole_order(tables)
  end

  test "machine admission keeps enrollment ahead of grant locks", ctx do
    machine = machine_fixture(%{organization: network_of(ctx.scope)})

    tables =
      capture_lock_tables(fn ->
        assert {:ok, _} =
                 Overlay.mint_enrollment(ctx.scope, %{
                   machine_id: machine.id,
                   nonce_hash: "lock-order-#{unique()}"
                 })
      end)

    assert_whole_order(tables)
    assert hd(tables) == "enrollment_events"
  end

  test "revoking a node takes every org lock it will need before the node's own", ctx do
    tables =
      capture_lock_tables(fn ->
        {:ok, _node} =
          Overlay.revoke_node(ctx.scope, ctx.server, network_of(ctx.scope), "seized")
      end)

    assert_whole_order(tables)

    # And it really did take all five before the node — a revocation that
    # cascaded nowhere would satisfy the order for free. No enrollment: a
    # revocation is a decision about a node, not about how it got here.
    assert tables == @order ++ ["node_events", "overlay"]
  end

  # The attach ends the claim the node has, and its places with it, so it holds
  # every organization the node is in before the node.
  test "an attach that renews a machine's claim orders every organization's locks", ctx do
    elsewhere = bound_to(ctx.scope, organization_fixture())
    {:ok, _grant} = Overlay.grant_address(elsewhere, ctx.server, network_of(elsewhere))
    machine = Repo.get!(Subject, ctx.server.machine_id)
    SixnetWeb.ApiHelpers.platform_head!()

    {:ok, %{enrollment: %{id: id}, nonce: nonce}} =
      EnrollmentFlow.create_for_machine(ctx.scope, machine, replace: true, reason: "replaced")

    keys =
      capture_lock_keys(fn ->
        assert {:ok, _attached} =
                 EnrollmentFlow.attach(ctx.server, %{enrollment_id: id, nonce: nonce})
      end)

    ids = Enum.sort([ctx.scope.network_id, elsewhere.network_id])
    in_order = for id <- ids, table <- @order, do: "#{table}:org:#{id}"
    enrollment = ["enrollment_events:org:#{ctx.scope.network_id}"]

    {before, [_node | later]} = Enum.split_while(keys, &(&1 != "node_events:#{ctx.server.id}"))
    assert Enum.filter(before, &(&1 =~ ":org:")) == enrollment ++ in_order
    assert Enum.filter(later, &(&1 =~ ":org:")) == []
  end

  # What makes last a safe place for the policy's ledger. Everything that takes
  # the organization's locks together ends with it, and a policy write takes it
  # first in the transaction it writes in.
  #
  # The network exports to another, so the write has guests to see to. That
  # takes the grants' lock, which is first in the order, and does it in
  # transactions of its own after the policy's has committed.
  test "a policy write takes no ledger's lock after the policy's that comes before it" do
    %{partner_org: network, guests: [guest]} = linked!()

    fn -> {:ok, _policy, _checked} = Policies.set(Actor.system(:test), network, "{}") end
    |> capture_lock_transactions()
    |> assert_policy_last()

    assert Repo.reload!(guest).status == :inactive
  end

  # What it writes hangs on what it reads there: that the network is open, and
  # the version it replaces.
  test "a policy write reads nothing in its transaction before it has the policy's lock" do
    %{partner_org: network} = linked!()
    save = fn -> {:ok, _policy, _checked} = Policies.set(Actor.system(:test), network, "{}") end

    [[first | rest]] =
      for statements <- save |> capture_queries() |> transactions(),
          Enum.any?(statements, &org_lock_for?(&1, "network_policy_events", network.id)),
          do: statements

    assert org_lock_for?(first, "network_policy_events", network.id)
    assert Enum.any?(rest, &reads_table?(&1, "networks"))
    assert Enum.any?(rest, &reads_table?(&1, "network_policies"))
  end

  # The key's row, which a call that takes over a stale claim takes as well. It
  # holds no lock that a policy's writer waits for, so what matters is that the
  # writer waits for nothing once it has the row.
  test "a policy write with a key takes the key's row last, and nothing after it" do
    %{cred: cred, partner: network} = linked!()
    path = "/networks/#{network}/policy"

    queries =
      capture_queries(fn ->
        call!(cred, :put, path, 200, %{policy: "{}"}, %{"idempotency-key" => "one"})
      end)

    queries |> lock_transactions() |> assert_policy_last()

    [write] =
      for statements <- transactions(queries),
          Enum.any?(statements, &org_lock_for?(&1, "network_policy_events", network)),
          do: Enum.map(statements, &elem(&1, 0))

    assert {before, [last]} = Enum.split(write, -1)
    assert last =~ ~s(UPDATE "idempotency_keys")
    refute Enum.any?(before, &(&1 =~ "idempotency_keys"))
  end

  test "a policy's clearing takes no ledger's lock after the policy's that comes before it" do
    %{partner_org: network, guests: [guest]} = linked!()

    fn -> {:ok, _policy} = Policies.clear(Actor.system(:test), network) end
    |> capture_lock_transactions()
    |> assert_policy_last()

    assert Repo.reload!(guest).status == :inactive
  end

  test "nested revocation cannot acquire an implicit organization lock set", ctx do
    assert {:error, :revocation_locks_required} =
             Repo.transact(fn ->
               Sixnet.Overlay.Nodes.revoke(ctx.scope, ctx.server, "nested without seed")
             end)

    assert Repo.reload!(ctx.server).status == :active
  end

  describe "a person's own paths (OwnerReach)" do
    setup ctx do
      {mac, mac_grant} = user_node_fixture(ctx.scope)
      {ryzen, _grant} = user_node_fixture(ctx.scope)

      {:ok, ssh} =
        Overlay.declare_service(ctx.scope, ryzen, %{
          organization_id: ctx.scope.network_id,
          kind: :ssh,
          port: 22
        })

      %{mac: mac, mac_grant: mac_grant, ssh: ssh}
    end

    test "approving a person's ssh takes the org locks in order", ctx do
      locks =
        capture_org_locks(fn ->
          {:ok, _ssh} = Overlay.approve_service(ctx.scope, ctx.ssh, "their own machines")
        end)

      assert_in_order(locks, ctx.scope.network_id)

      # It opened the mac's path, so the reach ledger really was reached.
      assert Map.fetch!(locks, ctx.scope.network_id) ==
               ~w[node_service_events reach_grant_events]
    end

    test "granting a person's machine with a sibling's ssh approved takes them in order",
         ctx do
      {:ok, _ssh} = Overlay.approve_service(ctx.scope, ctx.ssh, "their own machines")

      {:ok, third} =
        Overlay.enroll_node(ctx.scope, %{
          name: "third-#{unique()}",
          head_node_id: "hn-#{unique()}",
          user_id: ctx.scope.id
        })

      locks =
        capture_org_locks(fn ->
          {:ok, _grant} = Overlay.grant_address(ctx.scope, third, network_of(ctx.scope))
        end)

      assert_in_order(locks, ctx.scope.network_id)

      assert Map.fetch!(locks, ctx.scope.network_id) ==
               ~w[node_grant_events node_service_events reach_grant_events]
    end

    # The lock that closes the race between the two derivations: an approval
    # reading the person's grants and a grant reading the person's services
    # must each do so under the service ledger's org lock, or each can read
    # before the other commits and neither opens the path.
    test "both derivations lock the service ledger before they read", ctx do
      {:ok, ssh} = Overlay.approve_service(ctx.scope, ctx.ssh, "their own machines")
      org_id = ctx.scope.network_id

      for derive <- [
            fn -> OwnerReach.for_service(ctx.scope, ssh, []) end,
            fn -> OwnerReach.for_grant(ctx.scope, ctx.mac_grant, []) end
          ] do
        queries = capture_queries(fn -> {:ok, []} = derive.() end)

        lock = Enum.find_index(queries, &org_lock_for?(&1, "node_service_events", org_id))
        read = Enum.find_index(queries, &reads_table?(&1, "node_grants"))

        assert lock, "the service ledger's org lock was never taken: #{inspect(queries)}"
        assert read, "no grant was read: #{inspect(queries)}"
        assert lock < read, "read before the lock that serializes it: #{inspect(queries)}"
      end
    end

    # The door declares and approves in one transaction. The port is read under
    # the service ledger's org lock, so two declarations of one fresh port
    # serialize instead of racing to the unique index inside that transaction.
    test "a person declaring their own ssh reads the port under the lock, then orders", ctx do
      {box, _grant} = user_node_fixture(ctx.scope)
      org_id = ctx.scope.network_id
      declare = fn -> Overlay.declare_own_service(ctx.scope, box.id, %{kind: :ssh, port: 22}) end

      queries = capture_queries(fn -> {:ok, %{approved?: true}} = declare.() end)

      lock = Enum.find_index(queries, &org_lock_for?(&1, "node_service_events", org_id))
      read = Enum.find_index(queries, &reads_table?(&1, "node_services"))

      assert lock, "the service ledger's org lock was never taken: #{inspect(queries)}"
      assert read, "the port was never read: #{inspect(queries)}"
      assert lock < read, "the port was read before the lock: #{inspect(queries)}"

      {other, _grant} = user_node_fixture(ctx.scope)

      locks =
        capture_org_locks(fn ->
          {:ok, _declared} =
            Overlay.declare_own_service(ctx.scope, other.id, %{kind: :ssh, port: 22})
        end)

      assert_in_order(locks, org_id)

      assert Map.fetch!(locks, org_id) == ~w[node_service_events reach_grant_events]
    end

    test "reactivating a person's machine takes every lock before the node's own", ctx do
      {:ok, _ssh} = Overlay.approve_service(ctx.scope, ctx.ssh, "their own machines")
      {:ok, _grant} = Overlay.deactivate_address(ctx.scope, ctx.mac_grant, "membership ended")

      # `overlay:prefix` is the installation-wide lock `ensure/4` takes before
      # its transaction opens, outside the order on purpose (`Grants`' moduledoc).
      tables =
        capture_lock_tables(fn ->
          {:ok, _grant} = Grants.ensure(ctx.scope, ctx.mac, network_of(ctx.scope))
        end)
        |> List.delete("overlay")

      assert_whole_order(tables)

      # All five, whatever becomes of the place: whether it changes hands is
      # decided under the node's lock, and ending it then takes every one.
      assert tables == @order ++ ["node_events"]
    end

    # Its place elsewhere is one that may end with this one, over a link.
    test "a decision about a person's device takes every lock before the node's own", ctx do
      elsewhere = bound_to(ctx.scope, organization_fixture())
      {:ok, _grant} = Overlay.grant_address(elsewhere, ctx.mac, network_of(elsewhere))
      gateway_fixture(ctx.scope)

      # Its person is one of the platform's too, by the fixture above.
      platform = Sixnet.Overlay.Network.platform_id()
      ids = Enum.sort([platform, ctx.scope.network_id, elsewhere.network_id])

      for decide <- [&Overlay.end_place/4, &Overlay.put_place/4] do
        keys =
          capture_lock_keys(fn ->
            {:ok, _place} = decide.(ctx.scope, ctx.mac, network_of(ctx.scope), nil)
          end)

        assert ["user_grants:" <> _person | keys] = keys
        {before, [_node | later]} = Enum.split_while(keys, &(&1 != "node_events:#{ctx.mac.id}"))

        assert before ==
                 for(id <- ids, do: "enrollment_events:org:#{id}") ++
                   for(id <- ids, table <- @order, do: "#{table}:org:#{id}")

        assert Enum.filter(later, &(&1 =~ ":org:")) == []
      end
    end
  end

  defp issued_enrollment(scope) do
    {:ok, enrollment} =
      Overlay.mint_enrollment(scope, %{
        user_id: scope.id,
        nonce_hash: "sha256:#{unique()}"
      })

    {:ok, enrollment} =
      Overlay.issue_enrollment(
        scope,
        enrollment,
        "pk-#{unique()}",
        DateTime.add(DateTime.utc_now(), 600, :second)
      )

    enrollment
  end

  # The ledgers whose locks were taken, in the order they were FIRST taken —
  # org locks and subject locks together, told apart by nothing, because the
  # order in `Sixnet.Overlay`'s moduledoc is one order over both.
  defp assert_whole_order(tables) do
    assert tables != [],
           "no advisory locks were captured at all; an empty capture passes an order check for free"

    assert tables == Enum.filter(@whole_order, &(&1 in tables)),
           """
           the overlay locks were taken out of order.

           taken:    #{inspect(tables)}
           expected: #{inspect(Enum.filter(@whole_order, &(&1 in tables)))}

           The order is `Sixnet.Overlay`'s moduledoc:
           #{Enum.join(@whole_order, " → ")}
           """
  end

  # One transaction took the policy's lock, and after it none that comes before
  # it. A later one took the grants', so there was one to take.
  defp assert_policy_last(transactions) do
    policy = "network_policy_events"
    earlier = Enum.take_while(@whole_order, &(&1 != policy))

    assert [tables] = Enum.filter(transactions, &(policy in &1))
    [^policy | after_it] = Enum.drop_while(tables, &(&1 != policy))
    assert Enum.filter(after_it, &(&1 in earlier)) == [], inspect(tables)

    [_policy | later] = Enum.drop_while(transactions, &(&1 != tables))
    assert Enum.any?(later, &("node_grant_events" in &1)), inspect(transactions)
  end

  # The ledgers each of the caller's transactions locked, in the order first
  # taken. One with no lock is left out.
  defp capture_lock_transactions(fun), do: fun |> capture_queries() |> lock_transactions()

  defp lock_transactions(queries),
    do: queries |> transactions() |> Enum.map(&lock_tables/1) |> Enum.reject(&(&1 == []))

  # What was asked between one of these and the next.
  defp transactions(queries) do
    queries
    |> Enum.chunk_by(fn {query, _params} -> query in ["begin", "commit", "rollback"] end)
    |> Enum.reject(fn [{query, _params} | _rest] -> query in ["begin", "commit", "rollback"] end)
  end

  defp capture_lock_tables(fun), do: fun |> capture_queries() |> lock_tables()

  # The key of every lock, in the order first taken.
  defp capture_lock_keys(fun), do: fun |> capture_queries() |> lock_keys()

  defp lock_tables(queries),
    do: queries |> lock_keys() |> Enum.map(&(&1 |> String.split(":") |> hd())) |> Enum.uniq()

  defp lock_keys(queries) do
    queries
    |> Enum.flat_map(fn
      {query, [key]} -> if advisory_lock?(query), do: [key], else: []
      {_query, _params} -> []
    end)
    |> Enum.uniq()
  end

  # The order the locks were FIRST taken in, per organization. First is what
  # matters: an advisory transaction lock is held to the commit, so a second
  # take is re-entrant and cannot invert anything.
  defp assert_in_order(locks, organization_id) do
    taken = Map.get(locks, organization_id, [])

    # Without this the assertion below is vacuous: `[] == []` passes, so a
    # capture that saw nothing — a renamed lock key, a telemetry handler that
    # never attached, a call that silently did no work — would read as an
    # order held perfectly.
    assert taken != [],
           """
           no org locks were captured for #{organization_id}.

           captured, by organization: #{inspect(locks)}

           An empty capture passes the order check for free, so it is a failure
           here rather than a pass.
           """

    assert taken == Enum.filter(@order, &(&1 in taken)),
           """
           the org locks for #{organization_id} were taken out of order.

           taken:    #{inspect(taken)}
           expected: #{inspect(Enum.filter(@order, &(&1 in taken)))}

           The order is `Sixnet.Overlay`'s moduledoc:
           #{Enum.join(@order, " → ")}
           """
  end

  defp capture_org_locks(fun) do
    fun
    |> capture_queries()
    |> Enum.flat_map(fn
      {query, [key]} -> if advisory_lock?(query), do: [key], else: []
      {_query, _params} -> []
    end)
    |> Enum.flat_map(fn key ->
      case String.split(key, ":org:") do
        [table, organization_id] -> [{organization_id, table}]
        _subject_key -> []
      end
    end)
    |> Enum.group_by(fn {organization_id, _table} -> organization_id end, fn {_org, table} ->
      table
    end)
    |> Map.new(fn {organization_id, tables} -> {organization_id, Enum.uniq(tables)} end)
  end

  defp advisory_lock?(query), do: String.contains?(query, "pg_advisory_xact_lock")

  defp org_lock_for?({query, [key]}, table, organization_id),
    do: advisory_lock?(query) and key == "#{table}:org:#{organization_id}"

  defp org_lock_for?({_query, _params}, _table, _organization_id), do: false

  defp reads_table?({query, _params}, table),
    do: String.starts_with?(query, "SELECT") and String.contains?(query, ~s("#{table}"))

  defp reads_org_egress?({query, _params}),
    do: String.starts_with?(query, "SELECT") and String.contains?(query, ~s("org_egress"))

  defp capture_queries(fun) do
    test_pid = self()
    handler_id = {__MODULE__, System.unique_integer([:positive])}

    :telemetry.attach(
      handler_id,
      [:sixnet, :repo, :query],
      fn _event, _measurements, metadata, _config ->
        if self() == test_pid,
          do: send(test_pid, {:captured_query, metadata.query, metadata.params})
      end,
      nil
    )

    fun.()
    :telemetry.detach(handler_id)

    drain_captured([])
  end

  defp drain_captured(acc) do
    receive do
      {:captured_query, query, params} -> drain_captured([{query, params} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
