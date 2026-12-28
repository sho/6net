defmodule Sixnet.Overlay.ClaimLineConcurrencyTest do
  @moduledoc """
  A second tenant's claim on a device and a revision stored for it at once,
  on real connections.

  The numbers the enrolling tenant reads are the stored ones up to what was
  stored when another first claimed the device, and that is a number the
  claim reads under the render lock (`Sixnet.Overlay.Nodes.claim/3`). So a
  revision is stored before the claim counts or after the claim is
  committed, and never in between.

  And a claim that cannot have that lock, on real connections too: the
  sandbox's one connection holds the render lock from its first render to the
  end of the test, so only here can another hold it.
  """

  use ExUnit.Case, async: false

  import Ecto.Query

  alias Ecto.Adapters.SQL.Sandbox
  alias Sixnet.Actor
  alias Sixnet.Api
  alias Sixnet.HeldRenderLock
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Credentials
  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Overlay.EnrollmentEvent
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaim
  alias Sixnet.Overlay.Nodes
  alias Sixnet.Overlay.Render.Store
  alias Sixnet.Overlay.TenantRevision
  alias Sixnet.Overlay.TenantRevisionMark
  alias Sixnet.Repo
  alias Sixnet.Subjects.Subject
  alias Sixnet.Tenants
  alias Sixnet.Tenants.Tenant

  setup do
    Sixnet.Unboxed.discard_commits_on_exit()

    # Whatever of this is made is committed, so what removes it is there
    # first: by the names the tenants are given here.
    on_exit(fn ->
      unboxed(fn ->
        tenants = Repo.all(from(t in Tenant, where: like(t.name, "claim-line-%"), select: t.id))

        claimed =
          Repo.all(from(c in NodeClaim, where: c.tenant_id in ^tenants, select: c.node_id))

        # A tenant's numbers name their node with no foreign key.
        Repo.delete_all(from(r in TenantRevision, where: r.node_id in ^claimed))
        Repo.delete_all(from(m in TenantRevisionMark, where: m.node_id in ^claimed))
        Repo.delete_all(from(n in Node, where: n.id in ^claimed))

        networks = Repo.all(from(n in Network, where: n.tenant_id in ^tenants, select: n.id))
        Repo.delete_all(from(e in Enrollment, where: e.organization_id in ^networks))
        Repo.delete_all(from(e in EnrollmentEvent, where: e.organization_id in ^networks))
        Repo.delete_all(from(s in Subject, where: s.tenant_id in ^tenants))
        Repo.delete_all(from(n in Network, where: n.tenant_id in ^tenants))
        Repo.delete_all(from(t in Tenant, where: t.id in ^tenants))
      end)
    end)

    [one, two] =
      for name <- ~w(one two) do
        unique = System.unique_integer([:positive])

        {:ok, tenant, _credential} =
          unboxed(fn -> Tenants.create("claim-line-#{name}-#{unique}") end)

        network = UUIDv7.generate()
        machine = UUIDv7.generate()

        unboxed(fn ->
          {:ok, :created, _network} =
            Api.put_network(tenant, network, %{"name" => name, "slug" => "net-#{unique}"})

          {:ok, _machine} =
            Api.put_subject(tenant, network, machine, %{"kind" => "machine", "label" => name})
        end)

        %{tenant: tenant, network: network, machine: machine}
      end

    node =
      unboxed(fn ->
        scope = Actor.system(:test, network_id: one.network)
        owner = %{name: "box", head_node_id: "hn-#{UUIDv7.generate()}", machine_id: one.machine}
        {:ok, node} = Overlay.enroll_node(scope, owner)
        {:ok, _grant} = Overlay.grant_address(scope, node, Repo.get!(Network, one.network))
        node
      end)

    %{one: one, two: two, node: node}
  end

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)

  # One rule in the first shape or the second: a change from one to the other
  # is a change of shape alone.
  defp world(1), do: {1, %{"addresses" => [], "filters" => [rule(%{"ports" => [22]})]}}

  defp world(2),
    do: {2, %{"addresses" => [], "filters" => [rule(%{"port_ranges" => [[22, 22]]})]}}

  defp rule(ports), do: Map.merge(%{"src" => "fd06::1/128", "dst" => "fd06::2/128"}, ports)

  defp store!(node, shape) do
    {version, rendered} = world(shape)

    {:ok, {stored, _change}} =
      unboxed(fn -> Store.put_world(Repo, node.id, version, rendered) end)

    stored.revision
  end

  # What the enrolling tenant reads: the World it numbers so, or its newest.
  defp read(%{tenant: tenant, network: network}, node, number) do
    unboxed(fn ->
      case Api.Inspection.world(tenant, network, node.id, number && to_string(number)) do
        {:ok, %{world: %{revision: revision}}} -> revision
        {:error, :not_found} -> :not_found
      end
    end)
  end

  test "a revision stored while a claim is open is one from before it or one from after, and stays so",
       %{one: one, two: two, node: node} do
    test = self()
    assert store!(node, 1) == 1

    claim =
      Task.async(fn ->
        unboxed(fn ->
          Repo.transact(fn ->
            send(test, :begun)
            receive do: (:claim -> :ok)
            scope = Actor.system(:test, network_id: two.network)
            {:ok, _node} = Nodes.claim(scope, node, %{name: "work", machine_id: two.machine})
            send(test, :claimed)
            receive do: (:commit -> {:ok, :committed})
          end)
        end)
      end)

    # The claim's transaction is open and has not counted yet. A change of
    # shape alone is stored, and the first tenant reads it by its number.
    assert_receive :begun, 5_000
    assert store!(node, 2) == 2
    assert read(one, node, 2) == 2
    assert read(one, node, nil) == 2

    # The claim counts what is stored, and holds the render lock from there:
    # the next revision waits for it.
    send(claim.pid, :claim)
    assert_receive :claimed, 5_000
    later = Task.async(fn -> store!(node, 1) end)
    refute Task.yield(later, 300), "a revision was stored while the claim held the render lock"

    send(claim.pid, :commit)
    assert {:ok, :committed} = Task.await(claim)
    assert Task.await(later) == 3

    assert %NodeClaim{stored_world: 2, stored_config: 0} =
             unboxed(fn ->
               Repo.get_by!(NodeClaim, node_id: node.id, tenant_id: two.tenant.id)
             end)

    # The number the first read is still there, and its newest has not gone
    # down. The change of shape alone that was stored after the claim takes
    # none.
    assert read(one, node, 2) == 2
    assert read(one, node, 1) == 1
    assert read(one, node, nil) == 2
    assert read(one, node, 3) == :not_found
  end

  # How many rows every table has.
  defp rows do
    unboxed(fn ->
      %{rows: selects} =
        Repo.query!("""
        SELECT format('SELECT %L, count(*) FROM %I.%I', schemaname || '.' || tablename, schemaname, tablename)
        FROM pg_tables
        WHERE schemaname NOT IN ('pg_catalog', 'information_schema')
        """)

      Map.new(Repo.query!(Enum.map_join(selects, " UNION ALL ", &hd/1)).rows, &List.to_tuple/1)
    end)
  end

  # The device with a credential, and the second tenant's enrolment for its
  # machine, issued and not used: what an attach brings to the door.
  defp at_the_door(one, two, node) do
    SixnetWeb.ApiHelpers.platform_head!()
    unique = System.unique_integer([:positive])
    [credential, nonce] = ["credential-#{unique}", "nonce-#{unique}"]

    enrollment =
      unboxed(fn ->
        {:ok, _node} =
          Nodes.issue_credential(
            Actor.system(:test, network_id: one.network),
            node,
            Credentials.hash(credential)
          )

        Sixnet.OverlayFixtures.enrollment_fixture(
          Actor.system(:test, network_id: two.network),
          machine_id: two.machine,
          state: :issued,
          nonce_hash: Credentials.hash(nonce)
        )
      end)

    peer = unboxed(fn -> SixnetWeb.ApiHelpers.address!(one.network, node.id) end)

    attach = fn ->
      unboxed(fn ->
        body = Jason.encode!(%{enrollment_id: enrollment.id, nonce: nonce})

        conn =
          Plug.Test.conn(:post, "/overlay/enroll/attach", body)
          |> Plug.Conn.put_req_header("content-type", "application/json")
          |> Plug.Conn.put_req_header("x-overlay-peer", peer)
          |> Plug.Conn.put_req_header("x-node-capver", "2")
          |> Plug.Conn.put_req_header("authorization", "Bearer " <> credential)
          |> SixnetWeb.OverlayRouter.call(SixnetWeb.OverlayRouter.init([]))

        {conn.status, Jason.decode!(conn.resp_body),
         Plug.Conn.get_resp_header(conn, "retry-after")}
      end)
    end

    %{enrollment: enrollment, attach: attach}
  end

  defp enrollment(%Enrollment{id: id}), do: unboxed(fn -> Repo.get!(Enrollment, id) end)

  test "an attach that waits five seconds for the render lock is told to try again, with nothing written and the enrolment unspent",
       %{one: one, two: two, node: node} do
    %{enrollment: issued, attach: attach} = at_the_door(one, two, node)
    assert issued.state == :issued
    before = rows()

    # A render or a fill that has not finished holds the lock.
    holder = HeldRenderLock.hold()
    started = System.monotonic_time(:millisecond)
    assert {503, %{"error" => "retry"}, ["1"]} = attach.()
    waited = System.monotonic_time(:millisecond) - started
    assert waited >= 5_000 and waited < 14_000

    # No row was written anywhere, and the enrolment is as it was issued.
    assert rows() == before
    assert enrollment(issued) == issued

    # The same attach is good once the lock is let go.
    HeldRenderLock.let_go(holder)
    assert {200, %{"node_id" => attached, "network_id" => network}, []} = attach.()
    assert {attached, network} == {node.id, two.network}
    assert enrollment(issued).state != :issued

    assert %NodeClaim{stored_world: 0, stored_config: 0} =
             unboxed(fn ->
               Repo.get_by!(NodeClaim, node_id: node.id, tenant_id: two.tenant.id)
             end)
  end

  test "an attach waits for a render lock that is let go inside five seconds",
       %{one: one, two: two, node: node} do
    %{attach: attach} = at_the_door(one, two, node)
    holder = HeldRenderLock.hold()
    HeldRenderLock.let_go_in(holder, 400)
    started = System.monotonic_time(:millisecond)

    assert {200, %{"node_id" => _attached}, []} = attach.()
    assert System.monotonic_time(:millisecond) - started >= 300
  end
end
