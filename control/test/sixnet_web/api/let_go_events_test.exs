defmodule SixnetWeb.Api.LetGoEventsTest do
  @moduledoc """
  What `GET /events` says of a node the tenant lets go of, by everything that
  lets go of one but the removal of a computer, a machine or a runtime, which is
  `SixnetWeb.Api.RemoveSubjectTest`'s.
  """

  # Not async: these revoke nodes that have keys, which takes one lock for the
  # whole installation (see `SixnetWeb.Api.SharedDeviceTest`).
  use SixnetWeb.ConnCase, async: false
  use Oban.Testing, repo: Sixnet.Repo

  import Ecto.Query
  import Sixnet.OverlayFixtures, only: [enrollment_fixture: 2]
  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.Nodes
  alias Sixnet.Overlay.ReplacementWorker
  alias Sixnet.Repo
  alias Sixnet.Subjects.Subject

  # Each call, and whose nodes it can let go of.
  @calls [
    {"DELETE /nodes/:node_id", [:machine, :computer, :person, :runtime]},
    {"DELETE /networks/:network_id/nodes/:node_id", [:machine, :computer, :person]},
    {"DELETE /computers/:computer_id/nodes", [:computer]},
    {"DELETE /enrollments/:enrollment_id", [:machine, :computer, :person]}
  ]

  setup do
    platform!()
    owner = credential!()
    network = network!(owner)
    place_gateway!(owner, network)
    # What the set-up queued, so that each test runs only its own.
    run_jobs()
    %{owner: owner, network: network, base: "/networks/#{network}"}
  end

  defp run_jobs, do: Oban.drain_queue(queue: :overlay, with_recursion: true, with_safety: false)

  # A device that has registered and been given no address yet.
  defp joined!(ctx, :runtime) do
    id = subject!(ctx, %{kind: "runtime", label: "run"})
    actor = Actor.system(:test, network_id: ctx.network)
    attrs = %{case_runtime_id: id, name: "run", head_node_id: "hn-run"}
    {:ok, %{id: node}} = Overlay.enroll_node(actor, attrs)
    %{node: node, runtime: id}
  end

  defp joined!(ctx, :machine) do
    machine = machine!(ctx.owner, ctx.network)
    made = enrolled!(ctx, "#{ctx.base}/subjects/#{machine}/enrollments", %{})
    Map.put(made, :machine, machine)
  end

  defp joined!(ctx, :person) do
    person = member!(ctx.owner, ctx.network)
    made = enrolled!(ctx, "#{ctx.base}/members/#{person}/enrollments", %{label: "laptop"})
    Map.put(made, :person, person)
  end

  defp joined!(ctx, :computer) do
    computer = subject!(ctx, %{kind: "computer", label: "guest", runner: "test-runner"})
    machine = subject!(ctx, %{kind: "machine", label: "guest", computer_id: computer})

    ctx
    |> enrolled!("#{ctx.base}/computers/#{computer}/enrollments", %{machine_id: machine})
    |> Map.merge(%{computer: computer, machine: machine})
  end

  defp enrolled!(ctx, path, body) do
    %{"enrollment" => material} = call!(ctx.owner, :post, path, 201, body)
    %{node: register!(material).id, enrollment: material["enrollment_id"]}
  end

  defp subject!(ctx, made) do
    id = UUIDv7.generate()
    call!(ctx.owner, :put, "#{ctx.base}/subjects/#{id}", 200, made)
    id
  end

  defp let_go!(ctx, "DELETE /nodes/:node_id", made),
    do: call!(ctx.owner, :delete, "/nodes/#{made.node}", 200)

  defp let_go!(ctx, "DELETE /networks/:network_id/nodes/:node_id", made),
    do: call!(ctx.owner, :delete, "#{ctx.base}/nodes/#{made.node}", 200)

  defp let_go!(ctx, "DELETE /computers/:computer_id/nodes", made),
    do: call!(ctx.owner, :delete, "#{ctx.base}/computers/#{made.computer}/nodes", 200)

  defp let_go!(ctx, "DELETE /enrollments/:enrollment_id", made),
    do: call!(ctx.owner, :delete, "/enrollments/#{made.enrollment}", 200)

  # Each `nodes` event a tenant reads of what `fun` does, as the network and
  # the node, and how many of each.
  defp told(credential, fun) do
    %{"cursor" => cursor} = call!(credential, :get, "/events?limit=500", 200)
    fun.()
    %{"events" => events} = call!(credential, :get, "/events?limit=500&after=#{cursor}", 200)
    nodes = for %{"resource" => "nodes"} = e <- events, do: {e["network_id"], e["record_id"]}
    Enum.frequencies(nodes)
  end

  defp places(node),
    do: Repo.all(from(g in NodeGrant, where: g.node_id == ^node and g.status == :active))

  defp assert_read_as_revoked(ctx, node) do
    assert %{"id" => ^node, "status" => "revoked", "network_ids" => []} =
             call!(ctx.owner, :get, "/nodes/#{node}", 200)
  end

  for {call, kinds} <- @calls, kind <- kinds do
    test "#{call} tells of a #{kind}'s node that has no address, once", ctx do
      %{node: node} = made = joined!(ctx, unquote(kind))
      assert places(node) == []
      let_go = fn -> let_go!(ctx, unquote(call), made) end

      assert told(ctx.owner, let_go) == %{{ctx.network, node} => 1}
      assert_read_as_revoked(ctx, node)

      # Sent again it lets go of nothing.
      assert told(ctx.owner, let_go) == %{}
      assert_read_as_revoked(ctx, node)
    end

    test "#{call} tells of a #{kind}'s node that has an address by its place alone", ctx do
      %{node: node} = made = joined!(ctx, unquote(kind))

      if unquote(kind) == :runtime do
        actor = Actor.system(:test, network_id: ctx.network)

        {:ok, _place} =
          Grants.ensure(actor, Repo.get!(Node, node), Repo.get!(Network, ctx.network))
      end

      run_jobs()
      assert [%NodeGrant{}] = places(node)
      let_go = fn -> let_go!(ctx, unquote(call), made) end

      # The node's end, and its place's.
      assert told(ctx.owner, let_go) == %{{ctx.network, node} => 2}
      assert_read_as_revoked(ctx, node)
      assert told(ctx.owner, let_go) == %{}
    end
  end

  test "a machine's node with no address is told of once when another replaces it", ctx do
    %{node: node, machine: machine} = joined!(ctx, :machine)
    path = "#{ctx.base}/subjects/#{machine}/enrollments"
    %{node: newer, enrollment: enrollment} = enrolled!(ctx, path, %{replace: true})
    assert {places(node), places(newer)} == {[], []}
    replace = fn -> assert :ok = perform_job(ReplacementWorker, %{enrollment_id: enrollment}) end

    assert told(ctx.owner, replace) == %{{ctx.network, node} => 1}
    assert_read_as_revoked(ctx, node)
    assert %{"status" => "active"} = call!(ctx.owner, :get, "/nodes/#{newer}", 200)
    assert told(ctx.owner, replace) == %{}
  end

  test "a computer's node with no address is told of once when it is enrolled again", ctx do
    %{node: node, computer: computer, machine: machine} = joined!(ctx, :computer)
    path = "#{ctx.base}/computers/#{computer}/enrollments"
    enrol = fn -> call!(ctx.owner, :post, path, 201, %{machine_id: machine}) end

    assert told(ctx.owner, enrol) == %{{ctx.network, node} => 1}
    assert_read_as_revoked(ctx, node)
  end

  test "a person's node with no address is told of once when their last membership ends", ctx do
    %{node: node, person: person} = joined!(ctx, :person)
    assert places(node) == []
    leave = fn -> call!(ctx.owner, :delete, "#{ctx.base}/members/#{person}", 200) end

    assert told(ctx.owner, leave) == %{{ctx.network, node} => 1}
    assert_read_as_revoked(ctx, node)
  end

  test "a person's node with no address is told of once when the person is removed", ctx do
    %{node: node, person: person} = joined!(ctx, :person)
    assert places(node) == []
    remove = fn -> call!(ctx.owner, :delete, "/people/#{person}", 200) end

    assert told(ctx.owner, remove) == %{{ctx.network, node} => 1}
    assert_read_as_revoked(ctx, node)
    assert told(ctx.owner, remove) == %{}
  end

  test "a runtime's node with no address is told of once when the runtime is revoked", ctx do
    %{node: node, runtime: runtime} = joined!(ctx, :runtime)
    assert places(node) == []
    revoke = fn -> assert {:ok, _} = Overlay.revoke_runtime(Repo.get!(Subject, runtime)) end

    assert told(ctx.owner, revoke) == %{{ctx.network, node} => 1}
    assert_read_as_revoked(ctx, node)
    assert told(ctx.owner, revoke) == %{}
  end

  # It was enrolled in no network, and a person is of none.
  test "a person's node with no address and no enrolment is no event, and reads as revoked",
       ctx do
    attrs = %{user_id: member!(ctx.owner, ctx.network), name: "phone", head_node_id: "hn-phone"}
    {:ok, %{id: node}} = Overlay.enroll_node(Actor.system(:test, network_id: ctx.network), attrs)
    assert places(node) == []

    assert told(ctx.owner, fn -> let_go!(ctx, "DELETE /nodes/:node_id", %{node: node}) end) ==
             %{}

    assert_read_as_revoked(ctx, node)
  end

  # As the import leaves a runner's host: the machine was moved to the tenant's
  # network, and its enrolment is still the platform's.
  for call <- ["DELETE /nodes/:node_id", "DELETE /networks/:network_id/subjects/:subject_id"] do
    test "#{call} tells in the machine's own network, wherever its enrolment was", ctx do
      platform = Actor.system(:test, network_id: Network.platform_id())
      id = UUIDv7.generate()
      made = %Subject{id: id, kind: "machine", label: "host"}
      Repo.insert!(%{made | organization_id: Network.platform_id()})
      enrollment = enrollment_fixture(platform, %{machine_id: id, state: :issued})
      %{tenant_id: tenant} = Repo.get!(Network, ctx.network)
      moved = [organization_id: ctx.network, tenant_id: tenant]
      Repo.update_all(from(s in Subject, where: s.id == ^id), set: moved)
      attrs = %{machine_id: id, name: "host", head_node_id: "hn-h", enrollment_id: enrollment.id}
      actor = Actor.system(:test, network_id: ctx.network)
      {:ok, %{id: node}} = Overlay.enroll_node(actor, attrs)

      path =
        if unquote(call) == "DELETE /nodes/:node_id",
          do: "/nodes/#{node}",
          else: "#{ctx.base}/subjects/#{id}"

      let_go = fn -> call!(ctx.owner, :delete, path, 200) end
      assert told(ctx.owner, let_go) == %{{ctx.network, node} => 1}
      assert_read_as_revoked(ctx, node)
    end
  end

  test "a node whose only address was ended before is told of once when it is let go", ctx do
    %{node: node} = made = joined!(ctx, :person)
    run_jobs()
    body = %{enrollment_id: made.enrollment}
    call!(ctx.owner, :delete, "#{ctx.base}/nodes/#{node}/place", 200, body)
    assert places(node) == []

    assert told(ctx.owner, fn -> let_go!(ctx, "DELETE /nodes/:node_id", made) end) ==
             %{{ctx.network, node} => 1}
  end

  test "a removal tells at home once of a node whose only address is another tenant's", ctx do
    %{node: node, machine: machine} = joined!(ctx, :machine)
    stranger = credential!()
    theirs = network!(stranger)
    actor = Actor.system(:test, network_id: theirs)
    claim = %{machine_id: machine!(stranger, theirs), name: "box"}
    {:ok, claimed} = Nodes.claim(actor, Repo.get!(Node, node), claim)
    {:ok, _place} = Grants.ensure(actor, claimed, Repo.get!(Network, theirs))
    remove = fn -> call!(ctx.owner, :delete, "#{ctx.base}/subjects/#{machine}", 200) end

    assert told(ctx.owner, remove) == %{{ctx.network, node} => 1}
  end

  test "DELETE /computers/:computer_id/nodes tells of each of several", ctx do
    made = joined!(ctx, :computer)
    machine = subject!(ctx, %{kind: "machine", label: "guest", computer_id: made.computer})
    path = "#{ctx.base}/computers/#{made.computer}/enrollments"
    %{node: second} = enrolled!(ctx, path, %{machine_id: machine})

    told = told(ctx.owner, fn -> let_go!(ctx, "DELETE /computers/:computer_id/nodes", made) end)
    assert told == %{{ctx.network, made.node} => 1, {ctx.network, second} => 1}
  end

  # A device its network has taken out, and that is in another of the tenant's.
  for call <- ["DELETE /nodes/:node_id", "DELETE /enrollments/:enrollment_id"] do
    test "#{call} tells of a node that has an address elsewhere there, and not at home", ctx do
      %{node: node, person: person} = made = joined!(ctx, :person)
      other = network!(ctx.owner)
      place_gateway!(ctx.owner, other)
      call!(ctx.owner, :put, "/networks/#{other}/members/#{person}", 200)
      run_jobs()
      body = %{enrollment_id: made.enrollment}
      call!(ctx.owner, :delete, "#{ctx.base}/nodes/#{node}/place", 200, body)
      assert [%NodeGrant{organization_id: ^other}] = places(node)

      assert told(ctx.owner, fn -> let_go!(ctx, unquote(call), made) end) ==
               %{{other, node} => 2}
    end
  end

  test "a tenant is told of its own claim's end, and another that has the node is not", ctx do
    %{node: node} = made = joined!(ctx, :machine)
    stranger = credential!()
    theirs = network!(stranger)
    actor = Actor.system(:test, network_id: theirs)
    claim = %{machine_id: machine!(stranger, theirs), name: "box"}
    {:ok, claimed} = Nodes.claim(actor, Repo.get!(Node, node), claim)
    {:ok, _place} = Grants.ensure(actor, claimed, Repo.get!(Network, theirs))

    told_them =
      told(stranger, fn ->
        told = told(ctx.owner, fn -> let_go!(ctx, "DELETE /nodes/:node_id", made) end)
        assert told == %{{ctx.network, node} => 1}
      end)

    assert told_them == %{}
    assert_read_as_revoked(ctx, node)
    assert %{"status" => "active"} = call!(stranger, :get, "/nodes/#{node}", 200)
  end

  test "a node whose end cannot be told is not let go of", ctx do
    %{node: node} = made = joined!(ctx, :machine)

    Repo.query!("""
    CREATE FUNCTION refuse_telling() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN RAISE EXCEPTION 'the database is broken'; END;
    $$
    """)

    Repo.query!("""
    CREATE TRIGGER refuse_telling BEFORE INSERT ON events
    FOR EACH ROW WHEN (NEW.record_id = '#{node}') EXECUTE FUNCTION refuse_telling()
    """)

    assert_raise Postgrex.Error, ~r/the database is broken/, fn ->
      let_go!(ctx, "DELETE /nodes/:node_id", made)
    end

    Repo.query!("DROP TRIGGER refuse_telling ON events")
    assert %{"status" => "active"} = call!(ctx.owner, :get, "/nodes/#{node}", 200)

    assert told(ctx.owner, fn -> let_go!(ctx, "DELETE /nodes/:node_id", made) end) ==
             %{{ctx.network, node} => 1}
  end
end
