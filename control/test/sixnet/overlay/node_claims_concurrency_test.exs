defmodule Sixnet.Overlay.NodeClaimsConcurrencyTest do
  @moduledoc """
  Two tenants and a device, deciding at the same moment on real connections.

  Whoever wins, what is left must agree with itself: a node is live exactly
  while a tenant has it, and an address is live only in the networks of a
  tenant that does. A sandboxed test cannot see a missing lock, because its one
  connection is the lock.
  """

  use ExUnit.Case, async: false

  import Ecto.Query
  import ExUnit.CaptureLog
  import SixnetWeb.ApiHelpers

  alias Ecto.Adapters.SQL.Sandbox
  alias Sixnet.Actor
  alias Sixnet.AfterCommit
  alias Sixnet.Overlay
  alias Sixnet.Overlay.ClaimExpiry
  alias Sixnet.Overlay.ClaimExpirySweeper
  alias Sixnet.Overlay.Credentials
  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Overlay.EnrollmentFlow
  alias Sixnet.Overlay.GrantWorker
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaim
  alias Sixnet.Overlay.NodeClaims
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.Nodes
  alias Sixnet.Overlay.UserGrants
  alias Sixnet.Repo
  alias Sixnet.Subjects.Membership
  alias Sixnet.Subjects.Subject
  alias Sixnet.Tenants
  alias Sixnet.Tenants.Tenant

  setup do
    Sixnet.Unboxed.discard_commits_on_exit()
    Req.Test.set_req_test_to_shared()
    platform_head!()

    # Deliberately without the platform's gateway, which would be committed on
    # the one row every other test reads. So enrolments are minted by the
    # overlay's own calls and not over HTTP, which wants a gateway.
    [one, two] = for _ <- 1..2, do: unboxed(&tenant!/0)
    tenants = [one.id, two.id]
    on_exit(fn -> cleanup(tenants) end)

    %{one: one, two: two, laptop: unboxed(fn -> join!(one) end)}
  end

  defp cleanup(tenants) do
    unboxed(fn ->
      nodes = Repo.all(from(c in NodeClaim, where: c.tenant_id in ^tenants, select: c.node_id))
      Repo.delete_all(from(n in Node, where: n.id in ^nodes))
      Repo.delete_all(from(n in Network, where: n.tenant_id in ^tenants))
      Repo.delete_all(from(s in Subject, where: s.tenant_id in ^tenants))
      Repo.delete_all(from(t in Tenant, where: t.id in ^tenants))
    end)
  end

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)

  defp tenant! do
    {:ok, tenant, credential} = Tenants.create("claims-#{System.unique_integer([:positive])}")
    network = network!(credential)

    %{
      id: tenant.id,
      credential: credential,
      network: network,
      person: member!(credential, network),
      actor: Actor.system(:test, network_id: network)
    }
  end

  # What an enrolment minted over HTTP leaves.
  defp mint!(tenant, person \\ nil) do
    n = System.unique_integer([:positive])
    owner = %{user_id: person || tenant.person, nonce_hash: Credentials.hash("nonce-#{n}")}
    {:ok, enrollment} = Overlay.mint_enrollment(tenant.actor, owner)
    until = DateTime.add(DateTime.utc_now(), 600)
    {:ok, _issued} = Overlay.issue_enrollment(tenant.actor, enrollment, "pak-#{n}", until)
    %{enrollment_id: enrollment.id, nonce: "nonce-#{n}", ordinal: n}
  end

  defp join!(tenant) do
    n = mint!(tenant).ordinal

    {:ok, %{node_id: id}} =
      EnrollmentFlow.register(%{
        preauth_key_id: "pak-#{n}",
        node_key: "nodekey:#{n}",
        machine_key: "mkey:#{n}",
        head_node_id: "hn-#{n}"
      })

    place!(tenant, id)
    Repo.get!(Node, id)
  end

  # What the queue would do, without emptying a queue other tests may read.
  defp place!(tenant, node),
    do:
      GrantWorker.perform(%Oban.Job{
        args: %{"node_id" => node, "organization_id" => tenant.network}
      })

  defp attach(node, material),
    do: Overlay.attach_node(node, Map.take(material, [:enrollment_id, :nonce]))

  defp release(tenant, node), do: Nodes.release(tenant.actor, node, tenant.id, "test")

  # Both at once, each on a connection of its own.
  defp race(funs) do
    parent = self()

    tasks =
      for fun <- funs do
        Task.async(fn ->
          unboxed(fn ->
            send(parent, {:ready, self()})
            receive do: (:go -> fun.())
          end)
        end)
      end

    for %{pid: pid} <- tasks, do: assert_receive({:ready, ^pid}, 5_000)
    for %{pid: pid} <- tasks, do: send(pid, :go)
    Task.await_many(tasks, 30_000)
  end

  # `first` holds its transaction open until `second` is seen waiting for it.
  defp in_turn(first, second) do
    parent = self()

    holding =
      Task.async(fn ->
        unboxed(fn ->
          AfterCommit.transact(fn ->
            result = first.()
            send(parent, :written)
            receive do: (:commit -> {:ok, result})
          end)
        end)
      end)

    assert_receive :written, 10_000
    waiting = Task.async(fn -> unboxed(second) end)
    refute Task.yield(waiting, 200), "the second did not wait for the first"
    send(holding.pid, :commit)
    {:ok, result} = Task.await(holding, 10_000)
    {result, Task.await(waiting, 10_000)}
  end

  defp live(node), do: unboxed(fn -> node.id |> NodeClaims.live() |> Enum.map(& &1.tenant_id) end)

  defp placed(node) do
    unboxed(fn ->
      Repo.all(
        from(g in NodeGrant,
          join: n in assoc(g, :organization),
          where: g.node_id == ^node.id and g.status == :active,
          select: n.tenant_id
        )
      )
    end)
  end

  # What must be true however a race went.
  defp assert_consistent(node) do
    live = live(node)
    status = unboxed(fn -> Repo.get!(Node, node.id).status end)
    assert status == if(live == [], do: :revoked, else: :active)
    assert live == Enum.uniq(live)
    assert placed(node) -- live == [], "an address is live in a tenant that let the node go"
    live
  end

  defp state(material),
    do: unboxed(fn -> Repo.get!(Enrollment, material.enrollment_id).state end)

  test "one enrolment, two devices: one has it and the other is told on", ctx do
    other = unboxed(fn -> join!(ctx.one) end)
    material = unboxed(fn -> mint!(ctx.two) end)

    capture_log(fn ->
      answers = race([fn -> attach(ctx.laptop, material) end, fn -> attach(other, material) end])
      assert [{:error, :compromised}] = Enum.reject(answers, &match?({:ok, _}, &1))
    end)

    had = Enum.filter([ctx.laptop, other], &(ctx.two.id in live(&1)))
    assert [_only_one] = had
    for node <- [ctx.laptop, other], do: assert_consistent(node)
  end

  test "one device, one enrolment, twice: the same answer", ctx do
    material = unboxed(fn -> mint!(ctx.two) end)
    attach = fn -> attach(ctx.laptop, material) end
    assert [{:ok, answer}, {:ok, answer}] = race([attach, attach])
    assert assert_consistent(ctx.laptop) == [ctx.one.id, ctx.two.id]
  end

  test "one device, two people of one tenant: one claim", ctx do
    person = unboxed(fn -> member!(ctx.two.credential, ctx.two.network) end)
    materials = unboxed(fn -> [mint!(ctx.two), mint!(ctx.two, person)] end)
    answers = race(for material <- materials, do: fn -> attach(ctx.laptop, material) end)

    assert [{:error, :already_claimed}] = Enum.reject(answers, &match?({:ok, _}, &1))
    assert assert_consistent(ctx.laptop) == [ctx.one.id, ctx.two.id]
    assert Enum.sort(Enum.map(materials, &state/1)) == [:exchanged, :issued]
  end

  test "attached as the only tenant lets go: attached and kept, or revoked and refused", ctx do
    material = unboxed(fn -> mint!(ctx.two) end)

    [attached, released] =
      race([fn -> attach(ctx.laptop, material) end, fn -> release(ctx.one, ctx.laptop) end])

    assert {:ok, %Node{status: :revoked}} = released

    case attached do
      {:ok, _} ->
        assert assert_consistent(ctx.laptop) == [ctx.two.id]
        assert state(material) == :exchanged

      {:error, :refused} ->
        assert assert_consistent(ctx.laptop) == []
        assert state(material) == :issued
    end
  end

  describe "in turn," do
    test "an attach before the release keeps the node", ctx do
      material = unboxed(fn -> mint!(ctx.two) end)

      assert {{:ok, _}, {:ok, _}} =
               in_turn(
                 fn -> attach(ctx.laptop, material) end,
                 fn -> release(ctx.one, ctx.laptop) end
               )

      assert assert_consistent(ctx.laptop) == [ctx.two.id]
    end

    test "a release before the attach refuses it", ctx do
      material = unboxed(fn -> mint!(ctx.two) end)
      seeded = MapSet.new([ctx.one.network])

      assert {{:ok, _}, {:error, :refused}} =
               in_turn(
                 fn ->
                   :ok = Sixnet.Overlay.Grants.lock_organizations([ctx.one.network])
                   Nodes.release(ctx.one.actor, ctx.laptop, ctx.one.id, "test", seeded)
                 end,
                 fn -> attach(ctx.laptop, material) end
               )

      assert assert_consistent(ctx.laptop) == []
    end

    test "an address asked for before the release and made after it is not made", ctx do
      unboxed(fn -> {:ok, _} = attach(ctx.laptop, mint!(ctx.two)) end)
      seeded = MapSet.new([ctx.one.network, ctx.two.network])

      in_turn(
        fn ->
          :ok = Sixnet.Overlay.Grants.lock_organizations(Enum.sort(MapSet.to_list(seeded)))
          {:ok, _} = Nodes.release(ctx.two.actor, ctx.laptop, ctx.two.id, "test", seeded)
        end,
        fn -> place!(ctx.two, ctx.laptop.id) end
      )

      assert assert_consistent(ctx.laptop) == [ctx.one.id]
      assert placed(ctx.laptop) == [ctx.one.id]
    end
  end

  describe "a renewal held open across the claim's deadline" do
    defp render_queued(nodes) do
      unboxed(fn ->
        Repo.all(
          from(job in Oban.Job,
            where: job.worker == "Sixnet.Overlay.RenderWorker",
            where: job.state in ["available", "scheduled", "retryable"],
            where: fragment("?->>'node_id'", job.args) in ^Enum.map(nodes, & &1.id),
            select: fragment("?->>'node_id'", job.args)
          )
        )
      end)
    end

    defp out?(tenant, node) do
      unboxed(fn ->
        network = Repo.get!(Network, tenant.network)
        ClaimExpiry.lapsed_place?(node.id, network)
      end)
    end

    test "has the device's peers rendered again once it commits", %{one: one, laptop: laptop} do
      peer = unboxed(fn -> join!(one) end)
      deadline = DateTime.add(unboxed(&ClaimExpiry.clock/0), 4, :second)

      unboxed(fn ->
        {:ok, _claim} =
          Overlay.set_claim_expiry(one.actor, laptop, one.id, deadline, shorten: true)

        # Whatever was queued so far is not this test's to count.
        Repo.delete_all(from(job in Oban.Job, where: job.worker == "Sixnet.Overlay.RenderWorker"))
      end)

      # The renewal reads the clock and the claim before the deadline, and is
      # then held with its transaction open.
      parent = self()

      renewal =
        Task.async(fn ->
          unboxed(fn ->
            AfterCommit.transact(fn ->
              later = DateTime.add(deadline, 180 * 86_400, :second)
              {:ok, claim} = Overlay.set_claim_expiry(one.actor, laptop, one.id, later, [])
              send(parent, {:renewed, ClaimExpiry.clock()})
              receive do: (:commit -> {:ok, claim})
            end)
          end)
        end)

      assert_receive {:renewed, decided}, 10_000

      assert DateTime.compare(decided, deadline) == :lt,
             "the renewal was not made before the deadline"

      # The deadline passes. A peer that renders now reads the expiry the
      # claim had, finds the device out, and drops it.
      Process.sleep(
        max(DateTime.diff(deadline, unboxed(&ClaimExpiry.clock/0), :millisecond), 0) + 200
      )

      assert out?(one, laptop)

      send(renewal.pid, :commit)
      assert {:ok, %NodeClaim{lapsed_at: nil}} = Task.await(renewal, 10_000)

      # Afterwards nothing is due, so no sweep will ever render that peer: the
      # renewal has to have queued it, and it did.
      refute out?(one, laptop)
      assert unboxed(fn -> ClaimExpirySweeper.sweep() end) == {:ok, %{lapsed: 0}}
      assert Enum.sort(render_queued([laptop, peer])) == Enum.sort([laptop.id, peer.id])
    end
  end

  describe "an enrolment taken back as a device joins by it" do
    defp callback(material) do
      n = material.ordinal

      %{
        preauth_key_id: "pak-#{n}",
        node_key: "nodekey:#{n}",
        machine_key: "mkey:#{n}",
        head_node_id: "hn-#{n}"
      }
    end

    defp take_back(tenant, %{enrollment_id: id}) do
      enrollment = Repo.get!(Enrollment, id)
      Overlay.cancel_enrollment(tenant.actor, enrollment, tenant.id, "test")
    end

    test "either never joins, or is gone", ctx do
      for _each <- 1..10 do
        material = unboxed(fn -> mint!(ctx.one) end)

        [joined, {:ok, cancelled}] =
          race([
            fn -> EnrollmentFlow.register(callback(material)) end,
            fn -> take_back(ctx.one, material) end
          ])

        case joined do
          {:ok, %{node_id: id}} ->
            assert %{status: :revoked, node_id: ^id} = cancelled
            assert assert_consistent(%Node{id: id}) == []

          {:error, :refused} ->
            assert %{status: :refused, node_id: nil} = cancelled
            assert unboxed(fn -> Repo.get!(Enrollment, material.enrollment_id).node_id end) == nil
        end
      end
    end

    test "and waits for a registration already under way", ctx do
      material = unboxed(fn -> mint!(ctx.one) end)

      assert {{:ok, %{node_id: id}}, {:ok, %{status: :revoked, node_id: id}}} =
               in_turn(
                 fn -> EnrollmentFlow.register(callback(material)) end,
                 fn -> take_back(ctx.one, material) end
               )

      assert assert_consistent(%Node{id: id}) == []

      # The address the registration queued is not made once it is gone.
      unboxed(fn -> place!(ctx.one, id) end)
      assert placed(%Node{id: id}) == []
    end

    test "or for a device another tenant has", ctx do
      material = unboxed(fn -> mint!(ctx.two) end)
      id = ctx.laptop.id

      assert {{:ok, _}, {:ok, %{status: :revoked, node_id: ^id}}} =
               in_turn(
                 fn -> attach(ctx.laptop, material) end,
                 fn -> take_back(ctx.two, material) end
               )

      assert assert_consistent(ctx.laptop) == [ctx.one.id]
    end
  end

  describe "both tenants let go at once" do
    setup ctx do
      unboxed(fn ->
        {:ok, _} = attach(ctx.laptop, mint!(ctx.two))
        place!(ctx.two, ctx.laptop.id)
      end)

      assert Enum.sort(placed(ctx.laptop)) == Enum.sort([ctx.one.id, ctx.two.id])
      :ok
    end

    test "and the node ends, with whichever is second", ctx do
      assert [{:ok, %{status: :revoked}}, {:ok, %{status: :revoked}}] =
               race([
                 fn -> release(ctx.one, ctx.laptop) end,
                 fn -> release(ctx.two, ctx.laptop) end
               ])

      assert assert_consistent(ctx.laptop) == []
      assert placed(ctx.laptop) == []
    end

    test "one of them by ending a membership", ctx do
      end_membership = fn ->
        call!(
          ctx.two.credential,
          :delete,
          "/networks/#{ctx.two.network}/members/#{ctx.two.person}",
          200
        )

        UserGrants.reconcile(ctx.two.person)
      end

      race([fn -> release(ctx.one, ctx.laptop) end, end_membership])
      assert assert_consistent(ctx.laptop) == []
      assert placed(ctx.laptop) == []
    end
  end

  # What a person's tenant does to their memberships holds the locks of the
  # person's networks while another tenant, under another person's lock, gives
  # the device a network sorting before them. The membership's row is held here,
  # which stops the first between taking its locks and acting on them.
  describe "a second tenant attaches and lets go while the first ends a membership," do
    setup ctx do
      # `behind` is the one whose network is locked first.
      [behind, owner] = Enum.sort_by([ctx.one, ctx.two], & &1.network)
      laptop = if owner == ctx.one, do: ctx.laptop, else: unboxed(fn -> join!(owner) end)
      %{behind: behind, owner: owner, laptop: laptop, material: unboxed(fn -> mint!(behind) end)}
    end

    defp person(tenant), do: Repo.get!(Subject, tenant.person)
    defp network(tenant), do: Repo.get!(Network, tenant.network)

    # `fun` on a connection of its own. An error is an answer, so that a
    # deadlock is reported as one and not as a crash.
    defp connected(fun) do
      parent = self()

      task =
        Task.async(fn ->
          unboxed(fn ->
            %{rows: [[backend]]} = Repo.query!("SELECT pg_backend_pid()")
            send(parent, {:connected, self(), backend})

            try do
              fun.()
            rescue
              error -> {:raised, Exception.message(error)}
            end
          end)
        end)

      pid = task.pid
      assert_receive {:connected, ^pid, backend}, 10_000
      {task, backend}
    end

    defp await_blocked({task, backend}, left \\ 2_000) do
      %{rows: [[blocked]]} =
        unboxed(fn -> Repo.query!("SELECT cardinality(pg_blocking_pids($1)) > 0", [backend]) end)

      cond do
        blocked ->
          :ok

        answer = Task.yield(task, 5) ->
          flunk("it did not wait, and answered #{inspect(answer)}")

        left == 0 ->
          flunk("it neither waited nor answered")

        true ->
          await_blocked({task, backend}, left - 1)
      end
    end

    # Runs `first` up to the owner's membership rows, then `meanwhile`, then
    # lets `first` go on.
    defp held_at_membership(owner, first, meanwhile) do
      parent = self()

      {holder, _backend} =
        connected(fn ->
          Repo.transaction(fn ->
            Repo.all(from(m in Membership, where: m.user_id == ^owner.person, lock: "FOR UPDATE"))

            send(parent, :held)
            receive do: (:let_go -> :ok)
          end)
        end)

      assert_receive :held, 10_000
      {task, _backend} = running = connected(first)
      await_blocked(running)
      result = meanwhile.()
      send(holder.pid, :let_go)
      Task.await(holder, 10_000)
      {Task.await(task, 30_000), result}
    end

    # The release is left waiting for the owner's network with its own locked.
    defp against_attach_and_release(ctx, first) do
      {answer, releasing} =
        held_at_membership(ctx.owner, first, fn ->
          assert {:ok, _} = unboxed(fn -> attach(ctx.laptop, ctx.material) end)
          {task, _backend} = running = connected(fn -> release(ctx.behind, ctx.laptop) end)
          await_blocked(running)
          task
        end)

      {answer, Task.await(releasing, 30_000)}
    end

    test "ending a membership", ctx do
      first = fn -> Overlay.end_membership(person(ctx.owner), network(ctx.owner)) end
      assert {{:ok, _}, {:ok, _}} = against_attach_and_release(ctx, first)
      assert assert_consistent(ctx.laptop) == []
    end

    test "closing the network", ctx do
      first = fn -> Overlay.close_network(network(ctx.owner)) end
      assert {{:ok, _}, {:ok, _}} = against_attach_and_release(ctx, first)
      assert assert_consistent(ctx.laptop) == [ctx.owner.id]
    end

    test "reopening the network", ctx do
      unboxed(fn -> {:ok, _} = Overlay.close_network(network(ctx.owner)) end)
      first = fn -> Overlay.reopen_network(network(ctx.owner)) end
      assert {{:ok, _}, {:ok, _}} = against_attach_and_release(ctx, first)
      assert assert_consistent(ctx.laptop) == [ctx.owner.id]
    end

    # One transaction for both memberships, which is what a key makes of it.
    test "removing the person from all their networks, with an Idempotency-Key", ctx do
      unboxed(fn ->
        second = network!(ctx.owner.credential)
        path = "/networks/#{second}/members/#{ctx.owner.person}"
        call!(ctx.owner.credential, :put, path, 200)
      end)

      first = fn ->
        path = "/people/#{ctx.owner.person}"
        call!(ctx.owner.credential, :delete, path, 200, %{}, %{"idempotency-key" => "leaving"})
      end

      assert {%{"removed_at" => removed}, {:ok, _}} = against_attach_and_release(ctx, first)
      assert removed
      assert assert_consistent(ctx.laptop) == []
    end

    # A tenant that came and went while the first was held: the device ends with
    # the owner's claim, and takes with it a network the owner never locked.
    defp come_and_go(ctx) do
      unboxed(fn ->
        {:ok, _} = attach(ctx.laptop, ctx.material)
        only_theirs = MapSet.new([ctx.behind.network])

        AfterCommit.transact(fn ->
          :ok = Sixnet.Overlay.Grants.lock_organizations([ctx.behind.network])
          Nodes.release(ctx.behind.actor, ctx.laptop, ctx.behind.id, "test", only_theirs)
        end)
      end)
    end

    test "and a set that has grown is locked anew, from the beginning", ctx do
      first = fn -> Overlay.end_membership(person(ctx.owner), network(ctx.owner)) end

      log =
        capture_log(fn ->
          assert {{:ok, _ended}, {:ok, _}} =
                   held_at_membership(ctx.owner, first, fn -> come_and_go(ctx) end)
        end)

      assert log =~ "org set changed"
      assert assert_consistent(ctx.laptop) == []
    end

    test "or, where the locks are a caller's, the caller is told to send it again", ctx do
      path = "/networks/#{ctx.owner.network}/members/#{ctx.owner.person}"
      key = %{"idempotency-key" => "ending"}
      first = fn -> call!(ctx.owner.credential, :delete, path, 503, %{}, key) end

      capture_log(fn ->
        assert {%{"error" => "retry"}, {:ok, _}} =
                 held_at_membership(ctx.owner, first, fn -> come_and_go(ctx) end)
      end)

      assert assert_consistent(ctx.laptop) == [ctx.owner.id]
      unboxed(fn -> call!(ctx.owner.credential, :delete, path, 200, %{}, key) end)
      assert assert_consistent(ctx.laptop) == []
    end
  end
end
