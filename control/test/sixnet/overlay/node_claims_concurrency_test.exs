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
end
