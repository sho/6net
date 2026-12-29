defmodule SixnetWeb.Api.ReopenPlacesTest do
  @moduledoc """
  A reopen gives each machine and runtime registered in the network its place,
  if it has none, and `Sixnet.Release.machines_without_a_place/1` lists those
  of the networks that are open and queues the same grants when told to. Then
  a grant that is still waiting when the device has become another machine's.
  """

  # Not async: these revoke nodes that have keys, which takes one lock for the
  # whole installation (see `SixnetWeb.Api.SharedDeviceTest`).
  use SixnetWeb.ConnCase, async: false

  import Ecto.Query
  import ExUnit.CaptureIO
  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Overlay.EnrollmentEvent
  alias Sixnet.Overlay.EnrollmentFlow
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.GrantWorker
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeGrantEvent
  alias Sixnet.Overlay.Nodes
  alias Sixnet.Overlay.Roster
  alias Sixnet.Release
  alias Sixnet.Repo
  alias Sixnet.Subjects.Subject

  setup do
    platform!()
    credential = credential!()
    network = network!(credential)
    # The network's gateway comes with its first machine.
    machine_node!(credential, network)

    %{credential: credential, network: network, base: "/networks/#{network}"}
  end

  defp close!(ctx), do: call!(ctx.credential, :put, "#{ctx.base}/closure", 200)
  defp reopen!(ctx), do: call!(ctx.credential, :delete, "#{ctx.base}/closure", 200)
  defp run_jobs, do: Oban.drain_queue(queue: :overlay, with_recursion: true, with_safety: false)
  defp actor(ctx), do: Actor.system(:test, network_id: ctx.network)

  defp registered!(preauth_key_id) do
    ordinal = System.unique_integer([:positive])

    {:ok, %{node_id: node}} =
      EnrollmentFlow.register(%{
        preauth_key_id: preauth_key_id,
        node_key: "nodekey:#{ordinal}",
        machine_key: "mkey:#{ordinal}",
        head_node_id: "hn-#{ordinal}"
      })

    node
  end

  # A machine, or a runtime, that has registered, and whose grant is queued.
  defp registered_machine!(ctx, machine \\ nil, body \\ %{}) do
    machine = machine || machine!(ctx.credential, ctx.network)
    path = "#{ctx.base}/subjects/#{machine}/enrollments"
    %{"enrollment" => material} = call!(ctx.credential, :post, path, 201, body)
    registered!(Repo.get!(Enrollment, material["enrollment_id"]).preauth_key_id)
  end

  defp registered_runtime!(ctx) do
    id = UUIDv7.generate()
    made = %{kind: "runtime", label: "sprite"}
    call!(ctx.credential, :put, "#{ctx.base}/subjects/#{id}", 200, made)
    runtime = Repo.get!(Subject, id)
    {:ok, %{enrollment: held}} = Overlay.create_enrollment_for_runtime(actor(ctx), runtime)
    registered!(Repo.reload!(held).preauth_key_id)
  end

  # Attaches the device to a new machine of this network.
  defp attach!(credential, network, node) do
    machine = machine!(credential, network)
    path = "/networks/#{network}/subjects/#{machine}/enrollments"
    %{"enrollment" => material} = call!(credential, :post, path, 201, %{})
    brought = %{enrollment_id: material["enrollment_id"], nonce: material["nonce"]}
    {:ok, _attached} = EnrollmentFlow.attach(Repo.get!(Node, node), brought)
  end

  defp place(ctx, node),
    do: Repo.get_by(NodeGrant, node_id: node, organization_id: ctx.network)

  defp grants_queued(node) do
    Repo.all(
      from(job in Oban.Job,
        where: job.worker == ^inspect(GrantWorker) and job.state == "available",
        where: fragment("?->>'node_id'", job.args) == ^node,
        select: job.args
      )
    )
  end

  defp kinds(ctx, node) do
    %NodeGrant{id: id} = place(ctx, node)

    Repo.all(
      from(e in NodeGrantEvent, where: e.node_grant_id == ^id, order_by: e.seq, select: e.kind)
    )
  end

  defp listed(ctx) do
    %{"nodes" => nodes} = call!(ctx.credential, :get, "#{ctx.base}/nodes", 200)
    Enum.map(nodes, & &1["node_id"])
  end

  # Its grant comes due while the network is closed.
  defp due_while_closed!(ctx) do
    close!(ctx)
    run_jobs()
  end

  describe "a reopen" do
    test "gives a machine and a runtime registered there their places", ctx do
      nodes = [registered_machine!(ctx), registered_runtime!(ctx)]
      due_while_closed!(ctx)
      for node <- nodes, do: refute(place(ctx, node))

      reopen!(ctx)
      run_jobs()

      for node <- nodes do
        assert %NodeGrant{status: :active} = place(ctx, node)
        assert kinds(ctx, node) == ["granted"]
        assert node in listed(ctx)
        assert Overlay.Render.Store.latest_world(node)
      end
    end

    test "gives the place as the registration's", ctx do
      machine = machine!(ctx.credential, ctx.network)
      node = registered_machine!(ctx, machine)
      due_while_closed!(ctx)
      reopen!(ctx)
      run_jobs()

      registered =
        Repo.one!(
          from(event in EnrollmentEvent,
            join: enrollment in assoc(event, :enrollment),
            where: enrollment.machine_id == ^machine and event.kind == "registered",
            select: event.id
          )
        )

      %NodeGrant{id: id} = place(ctx, node)
      granted = Repo.one!(from(e in NodeGrantEvent, where: e.node_grant_id == ^id))
      assert granted.causation_id == registered
    end

    test "queues a grant of its own beside one that is waiting, and makes one place", ctx do
      node = registered_machine!(ctx)
      close!(ctx)
      assert [_registration] = grants_queued(node)

      reopen!(ctx)
      assert [same, same] = grants_queued(node)
      run_jobs()
      assert kinds(ctx, node) == ["granted"]
    end

    test "asks again at the next one, where it closes before the grant has run", ctx do
      node = registered_machine!(ctx)

      for _ <- 1..2 do
        due_while_closed!(ctx)
        refute place(ctx, node)
        reopen!(ctx)
      end

      run_jobs()
      assert kinds(ctx, node) == ["granted"]
    end

    test "queues nothing for a machine that has its place", ctx do
      node = registered_machine!(ctx)
      run_jobs()
      close!(ctx)
      reopen!(ctx)
      assert grants_queued(node) == []
      assert kinds(ctx, node) == ["granted"]
    end

    test "leaves a place that was ended as it is", ctx do
      node = registered_machine!(ctx)
      run_jobs()
      {:ok, _ended} = Grants.deactivate(actor(ctx), place(ctx, node), "an admin's decision")
      due_while_closed!(ctx)
      reopen!(ctx)
      assert grants_queued(node) == []
      run_jobs()
      assert %NodeGrant{status: :inactive} = place(ctx, node)
    end

    test "gives nothing to a node that was revoked, and the machine's new one its place", ctx do
      machine = machine!(ctx.credential, ctx.network)
      old = registered_machine!(ctx, machine)
      {:ok, _revoked} = Nodes.revoke(actor(ctx), Repo.get!(Node, old), "replaced")
      new = registered_machine!(ctx, machine)
      due_while_closed!(ctx)

      reopen!(ctx)
      assert grants_queued(old) == []
      assert [_grant] = grants_queued(new)
      run_jobs()
      refute place(ctx, old)
      assert %NodeGrant{status: :active} = place(ctx, new)
    end

    test "gives nothing to a device the tenant has let go of", ctx do
      node = registered_machine!(ctx)
      due_while_closed!(ctx)

      # Another tenant has it too, so it stays live.
      theirs = credential!()
      attach!(theirs, network!(theirs), node)
      call!(ctx.credential, :delete, "/nodes/#{node}", 200)
      Repo.delete_all(Oban.Job)

      reopen!(ctx)
      assert %Node{status: :active} = Repo.get!(Node, node)
      assert grants_queued(node) == []
    end

    test "gives a device that another tenant has too its place here", ctx do
      theirs = credential!()
      other = network!(theirs)
      device = machine_node!(theirs, other)
      attach!(ctx.credential, ctx.network, device)
      due_while_closed!(ctx)
      refute place(ctx, device)

      reopen!(ctx)
      run_jobs()
      assert kinds(ctx, device) == ["granted"]
    end

    test "is of its own network's machines alone", ctx do
      other = network!(ctx.credential)
      machine_node!(ctx.credential, other)
      elsewhere = registered_machine!(%{ctx | network: other, base: "/networks/#{other}"})
      Repo.delete_all(Oban.Job)

      close!(ctx)
      reopen!(ctx)
      assert grants_queued(elsewhere) == []
    end

    test "leaves a person's device to the person's reconcile", ctx do
      person = member!(ctx.credential, ctx.network)
      path = "#{ctx.base}/members/#{person}/enrollments"

      %{"enrollment" => material} =
        call!(ctx.credential, :post, path, 201, %{label: "laptop"})

      node = registered!(Repo.get!(Enrollment, material["enrollment_id"]).preauth_key_id)
      refute place(ctx, node)
      assert GrantWorker.owed() == []
      due_while_closed!(ctx)

      reopen!(ctx)
      assert %NodeGrant{status: :active} = place(ctx, node)
    end

    test "leaves the network closed where a grant cannot be queued", ctx do
      registered_machine!(ctx)
      due_while_closed!(ctx)

      Repo.query!("""
      CREATE FUNCTION refuse_a_grant_job() RETURNS trigger AS $$
      BEGIN
        IF NEW.worker = '#{inspect(GrantWorker)}' THEN
          RAISE EXCEPTION 'this job is refused';
        END IF;
        RETURN NEW;
      END
      $$ LANGUAGE plpgsql
      """)

      Repo.query!("""
      CREATE TRIGGER refuse_a_grant_job BEFORE INSERT ON oban_jobs
      FOR EACH ROW EXECUTE FUNCTION refuse_a_grant_job()
      """)

      network = Repo.get!(Network, ctx.network)
      assert_raise Postgrex.Error, fn -> Roster.reopen_network(network) end
      assert %Network{closed_at: %DateTime{}} = Repo.reload!(network)
    end
  end

  describe "a grant that is waiting" do
    # The device's tenant lets it go, and has it again by a machine of this
    # network. Another tenant has it all along, so it stays live.
    defp enrolled_again!(ctx, network, node) do
      theirs = credential!()
      attach!(theirs, network!(theirs), node)
      call!(ctx.credential, :delete, "/nodes/#{node}", 200)
      attach!(ctx.credential, network, node)
    end

    test "gives no place where the device is another network's machine now", ctx do
      node = registered_machine!(ctx)
      other = network!(ctx.credential)
      enrolled_again!(ctx, other, node)
      assert GrantWorker.owed(ctx.network) == []

      run_jobs()
      refute place(ctx, node)
      assert %NodeGrant{status: :active} = place(%{ctx | network: other}, node)
    end

    test "leaves a place that has ended as it is, where the device is another network's now",
         ctx do
      node = registered_machine!(ctx)
      [args] = grants_queued(node)
      run_jobs()
      enrolled_again!(ctx, network!(ctx.credential), node)
      ended = kinds(ctx, node)

      assert :ok = GrantWorker.perform(%Oban.Job{args: args})
      assert %NodeGrant{status: :inactive} = place(ctx, node)
      assert kinds(ctx, node) == ended
    end

    test "gives the place where the device is another machine of the same network", ctx do
      node = registered_machine!(ctx)
      [args] = grants_queued(node)
      enrolled_again!(ctx, ctx.network, node)

      assert :ok = GrantWorker.perform(%Oban.Job{args: args})
      assert kinds(ctx, node) == ["granted"]
    end
  end

  test "the platform's own network is not closed" do
    platform = Repo.get!(Network, Network.platform_id())
    assert Roster.close_network(platform) == {:error, :platform_network}
    assert Repo.reload!(platform).closed_at == nil
  end

  describe "the list of machines without a place" do
    defp report(opts \\ []),
      do: capture_io(fn -> Release.machines_without_a_place(opts) end)

    test "is one line where there is none", ctx do
      registered_machine!(ctx)
      run_jobs()
      assert report() == "0 without a place, in 0 networks\n"
    end

    test "names each under its network, writes nothing, and queues their grants when told to",
         ctx do
      node = registered_machine!(ctx)
      # One the head has given another id since registers again, and is one
      # machine still.
      %{id: enrollment} = Repo.get_by!(Enrollment, node_id: node)
      Repo.delete_all(Oban.Job)

      event =
        Repo.one!(
          from(e in EnrollmentEvent,
            where: e.enrollment_id == ^enrollment,
            where: e.kind == "registered"
          )
        )

      {:ok, _again} =
        EnrollmentFlow.register(%{
          preauth_key_id: Repo.get!(Enrollment, enrollment).preauth_key_id,
          node_key: event.payload["node_key"],
          machine_key: event.payload["machine_key"],
          head_node_id: "#{event.payload["head_node_id"]}-again"
        })

      registrations = where(EnrollmentEvent, enrollment_id: ^enrollment, kind: "registered")
      assert Repo.aggregate(registrations, :count) == 2
      Repo.delete_all(Oban.Job)
      network = Repo.get!(Network, ctx.network)

      lines = """
      network #{network.id} (#{network.slug}), tenant #{network.tenant_id}
        #{Repo.get!(Node, node).name} (node #{node})
      1 without a place, in 1 networks
      """

      assert report() == lines
      assert Repo.aggregate(Oban.Job, :count) == 0

      assert report(queue: true) == lines <> "queued 1 grants\n"
      assert [%{"registered_event_id" => id}] = grants_queued(node)
      assert id == event.id
      run_jobs()
      assert %NodeGrant{status: :active} = place(ctx, node)
      assert report(queue: true) == "0 without a place, in 0 networks\nqueued 0 grants\n"
    end

    test "leaves a closed network to its reopen", ctx do
      registered_machine!(ctx)
      due_while_closed!(ctx)
      assert report() == "0 without a place, in 0 networks\n"
    end
  end
end
