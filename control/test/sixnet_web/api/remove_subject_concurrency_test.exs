defmodule SixnetWeb.Api.RemoveSubjectConcurrencyTest do
  @moduledoc """
  The removal of a computer, its machine or a runtime, beside what else is done
  with it, on connections of their own: a registration, an enrolment being
  made, a place being given, and a lock that cannot be had.

  A sandboxed test has one connection, so this runs unsandboxed and deletes
  what it committed.
  """

  use SixnetWeb.ConnCase, async: false

  import Ecto.Query
  import Sixnet.Unboxed, only: [discard_commits_on_exit: 0]
  import SixnetWeb.ApiHelpers

  alias Ecto.Adapters.SQL.Sandbox
  alias Sixnet.Actor
  alias Sixnet.AfterCommit
  alias Sixnet.Api
  alias Sixnet.Idempotency.Key
  alias Sixnet.Overlay
  alias Sixnet.Overlay.CAKey
  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Overlay.EnrollmentFlow
  alias Sixnet.Overlay.Enrollments
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Grants.Slot
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaim
  alias Sixnet.Overlay.NodeEvent
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Repo
  alias Sixnet.Subjects
  alias Sixnet.Subjects.Subject
  alias Sixnet.Tenants
  alias Sixnet.Tenants.Tenant

  # A World carries the platform's root, and the first one rendered mints it.
  @made [Node, Network, Subject, Tenant, CAKey]

  setup do
    discard_commits_on_exit()
    Req.Test.set_req_test_to_shared()

    # Nothing else commits while this runs, so what is new is this test's. The
    # platform's network is seeded and stays, so what a place there gives it is
    # put back as it was.
    platform = from(n in Network, where: n.id == ^Network.platform_id())

    {before, prefix} =
      unboxed(fn ->
        {Map.new(@made, &{&1, ids(&1)}), Repo.one(select(platform, [n], n.overlay_prefix))}
      end)

    on_exit(fn ->
      unboxed(fn ->
        for made <- @made, do: Repo.delete_all(from(r in made, where: r.id not in ^before[made]))
        Repo.delete_all(from(s in Slot, where: s.organization_id == ^Network.platform_id()))
        Repo.update_all(platform, set: [overlay_prefix: prefix])
      end)
    end)

    unboxed(fn ->
      platform!()
      owner = credential!()
      network = network!(owner)
      place_gateway!(owner, network)
      {:ok, tenant} = Tenants.authenticate(owner)

      %{
        owner: owner,
        tenant: tenant,
        network: network,
        actor: Actor.system(:test, network_id: network)
      }
    end)
  end

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)
  defp ids(schema), do: Repo.all(from(r in schema, select: r.id))

  defp subject!(ctx, made) do
    id = UUIDv7.generate()
    call!(ctx.owner, :put, "/networks/#{ctx.network}/subjects/#{id}", 200, made)
    id
  end

  defp computer!(ctx) do
    computer = subject!(ctx, %{kind: "computer", label: "guest", runner: "test-runner"})
    machine = subject!(ctx, %{kind: "machine", label: "guest", computer_id: computer})
    %{computer: computer, machine: machine}
  end

  # What is removed, and a key it has been given and not used.
  defp enrolled!(ctx, :runtime) do
    id = subject!(ctx, %{kind: "runtime", label: "run"})
    {:ok, minted} = Overlay.create_enrollment_for_runtime(ctx.actor, Repo.get!(Subject, id))
    %{id: id, enrollment: minted.enrollment.id}
  end

  defp enrolled!(ctx, kind) do
    made = computer!(ctx)
    path = "/networks/#{ctx.network}/computers/#{made.computer}/enrollments"
    minted = call!(ctx.owner, :post, path, 201, %{machine_id: made.machine})
    %{id: Map.fetch!(made, kind), enrollment: minted["enrollment_id"]}
  end

  defp register(enrollment) do
    %Enrollment{preauth_key_id: key} = Repo.get!(Enrollment, enrollment)

    EnrollmentFlow.register(%{
      preauth_key_id: key,
      node_key: "nodekey:#{key}",
      machine_key: "mkey:#{key}",
      head_node_id: "hn-#{key}"
    })
  end

  defp remove(ctx, id), do: Api.remove_subject(ctx.tenant, ctx.actor, ctx.network, id)

  defp remove_by_api(ctx, id, key) do
    headers = if key, do: %{"idempotency-key" => key}, else: %{}
    call(ctx.owner, :delete, "/networks/#{ctx.network}/subjects/#{id}", %{}, headers)
  end

  # Runs `first` in a transaction that is not committed until `second` waits
  # for a lock it holds, and answers what each came to.
  defp overlapped(first, second) do
    holder = held(first)
    waiter = waiting(second, 1)
    {let_go(holder), Task.await(waiter, 10_000)}
  end

  # Runs `fun` until it waits for a lock, `count` of them waiting by then.
  defp waiting(fun, count) do
    waiter = Task.async(fn -> unboxed(fun) end)
    assert Enum.any?(1..200, fn _ -> waiting() >= count or Process.sleep(25) != :ok end)
    assert Task.yield(waiter, 100) == nil
    waiter
  end

  defp held(fun) do
    test = self()

    holder =
      Task.async(fn ->
        unboxed(fn ->
          AfterCommit.transact(fn ->
            result = fun.()
            send(test, :held)

            receive do
              :let_go -> result
            after
              10_000 -> flunk("was not told to commit")
            end
          end)
        end)
      end)

    assert_receive :held, 10_000
    holder
  end

  defp let_go(holder) do
    send(holder.pid, :let_go)
    Task.await(holder, 10_000)
  end

  # An advisory lock or a row's.
  defp waiting do
    unboxed(fn ->
      Repo.query!("""
      SELECT count(*) FROM pg_stat_activity
      WHERE datname = current_database() AND wait_event_type = 'Lock'
      """).rows
    end)
    |> hd()
    |> hd()
  end

  for {kind, refusal} <- [
        computer: :expired,
        machine: :subject_not_in_organization,
        runtime: :subject_not_in_organization
      ] do
    test "a device that registers before its #{kind} is removed goes with it", ctx do
      made = unboxed(fn -> enrolled!(ctx, unquote(kind)) end)

      assert {{:ok, %{node_id: node}}, {:ok, %Subject{removed_at: %DateTime{}}}} =
               overlapped(fn -> register(made.enrollment) end, fn -> remove(ctx, made.id) end)

      unboxed(fn ->
        assert Repo.get!(Node, node).status == :revoked
        assert [%NodeClaim{ended_at: %DateTime{}}] = Repo.all_by(NodeClaim, node_id: node)
        assert {:error, _refused} = register(made.enrollment)
      end)
    end

    test "a device that registers once its #{kind} is removed is refused", ctx do
      made = unboxed(fn -> enrolled!(ctx, unquote(kind)) end)
      nodes = unboxed(fn -> ids(Node) end)

      assert {{:ok, %Subject{}}, {:error, unquote(refusal)}} =
               overlapped(fn -> remove(ctx, made.id) end, fn -> register(made.enrollment) end)

      unboxed(fn ->
        assert Repo.get!(Enrollment, made.enrollment).state == :expired
        assert Enum.sort(ids(Node)) == Enum.sort(nodes)
      end)
    end
  end

  for kind <- [:computer, :machine, :runtime] do
    test "a #{kind} removed twice at once keeps its first removed_at", ctx do
      made = unboxed(fn -> enrolled!(ctx, unquote(kind)) end)
      remove = fn -> remove(ctx, made.id) end

      assert {{:ok, %Subject{removed_at: %DateTime{} = first}},
              {:ok, %Subject{removed_at: second}}} =
               overlapped(remove, remove)

      assert second == first
      assert unboxed(fn -> Repo.get!(Subject, made.id).removed_at end) == first
    end

    test "an enrolment's lock that cannot be had is 503, and the #{kind} stays", ctx do
      made = unboxed(fn -> enrolled!(ctx, unquote(kind)) end)
      holder = held(fn -> lock("enrollment_events:#{made.enrollment}") end)

      unboxed(fn ->
        conn = impatiently(fn -> remove_by_api(ctx, made.id, "once") end)
        assert json_response(conn, 503) == %{"error" => "unavailable"}
        assert Repo.get!(Subject, made.id).removed_at == nil
        assert Repo.get!(Enrollment, made.enrollment).state == :issued
        refute Repo.exists?(Key)
      end)

      let_go(holder)

      unboxed(fn ->
        assert json_response(remove_by_api(ctx, made.id, "once"), 200)["removed_at"]
      end)
    end
  end

  test "a runtime's enrolment begun before it is removed is ended with it", ctx do
    runtime = unboxed(fn -> subject!(ctx, %{kind: "runtime", label: "run"}) end)
    begun = %{case_runtime_id: runtime, nonce_hash: "hash"}

    assert {{:ok, %Enrollment{id: id, state: :minting}}, {:ok, %Subject{}}} =
             overlapped(
               fn -> Enrollments.mint(ctx.actor, begun) end,
               fn -> remove(ctx, runtime) end
             )

    assert unboxed(fn -> Repo.get!(Enrollment, id).state end) == :expired
  end

  test "a node a computer's nodes cannot be rid of is 503, and not a list without it", ctx do
    made = unboxed(fn -> site_computer!(ctx.owner, ctx.network, purpose: nil) end)
    path = "/networks/#{ctx.network}/computers/#{made.computer}/nodes"
    holder = held(fn -> lock("node_events:#{made.node.id}") end)

    unboxed(fn ->
      conn = impatiently(fn -> call(ctx.owner, :delete, path) end)
      assert json_response(conn, 503) == %{"error" => "unavailable"}
    end)

    let_go(holder)
    unboxed(fn -> assert call!(ctx.owner, :delete, path, 200)["revoked"] == [made.node.id] end)
  end

  # The two calls that end a computer's enrolments and are no removal.
  test "a computer's enrolment or retirement is 503 too, where an enrolment's lock cannot be had",
       ctx do
    made = unboxed(fn -> computer!(ctx) end)
    base = "/networks/#{ctx.network}/computers/#{made.computer}"
    body = %{machine_id: made.machine}

    %{"enrollment_id" => open} =
      unboxed(fn -> call!(ctx.owner, :post, base <> "/enrollments", 201, body) end)

    holder = held(fn -> lock("enrollment_events:#{open}") end)

    unboxed(fn ->
      for {verb, path} <- [post: "/enrollments", delete: "/nodes"] do
        conn = impatiently(fn -> call(ctx.owner, verb, base <> path, body) end)
        assert json_response(conn, 503) == %{"error" => "unavailable"}
      end

      assert [%Enrollment{state: :issued}] = Repo.all_by(Enrollment, machine_id: made.machine)
    end)

    let_go(holder)
  end

  # An enrolment holds its subjects' rows, which the removal writes first.
  for what <- [:computer, :machine] do
    test "an enrolment begun before its #{what} is removed is ended with it", ctx do
      %{computer: computer} = made = unboxed(fn -> computer!(ctx) end)
      machine = unboxed(fn -> Repo.get!(Subject, made.machine) end)

      start = fn ->
        with :ok <- Subjects.hold_live([computer, machine.id]),
             do: Overlay.begin_computer_enrollment(ctx.actor, machine, computer, nil)
      end

      assert {{:ok, {:mint, begun, []} = mint}, {:ok, %Subject{}}} =
               overlapped(start, fn -> remove(ctx, Map.fetch!(made, unquote(what))) end)

      unboxed(fn ->
        assert Repo.get!(Enrollment, begun.enrollment.id).state == :expired
        network = Repo.get!(Network, ctx.network)

        # Its key was not made yet, and nobody is given one.
        assert {:error, :not_minting} =
                 Overlay.finish_computer_enrollment(ctx.actor, network, mint)
      end)
    end
  end

  # The removal is stopped half-way, where it waits for the lock of a node.
  for what <- [:computer, :machine] do
    test "an enrolment asked for while its #{what} is being removed is refused", ctx do
      made = unboxed(fn -> site_computer!(ctx.owner, ctx.network, purpose: nil) end)
      path = "/networks/#{ctx.network}/computers/#{made.computer}/enrollments"
      enrollments = unboxed(fn -> ids(Enrollment) end)

      holder = held(fn -> lock("node_events:#{made.node.id}") end)
      removal = waiting(fn -> remove(ctx, Map.fetch!(made, unquote(what))) end, 1)
      enrolment = waiting(fn -> call(ctx.owner, :post, path, %{machine_id: made.machine}) end, 2)
      let_go(holder)

      assert {:ok, %Subject{removed_at: %DateTime{}}} = Task.await(removal, 10_000)
      assert json_response(Task.await(enrolment, 10_000), 404) == %{"error" => "not_found"}

      unboxed(fn ->
        assert Repo.get!(Node, made.node.id).status == :revoked
        assert Enum.sort(ids(Enrollment)) == Enum.sort(enrollments)
      end)
    end
  end

  describe "a node given a place in another network meanwhile" do
    setup ctx do
      unboxed(fn ->
        made = site_computer!(ctx.owner, ctx.network, purpose: nil)
        %{computer: made.computer, node: made.node, other: network!(ctx.owner)}
      end)
    end

    defp placed(ctx),
      do: fn -> Grants.ensure(ctx.actor, ctx.node, Repo.get!(Network, ctx.other)) end

    defp assert_gone(ctx) do
      assert Repo.get!(Node, ctx.node.id).status == :revoked
      grants = Repo.all_by(NodeGrant, node_id: ctx.node.id)
      assert length(grants) == 2
      for grant <- grants, do: assert(grant.status == :inactive)
    end

    test "is let go of there too: the removal starts again", ctx do
      {{:ok, _place}, conn} =
        overlapped(placed(ctx), fn -> remove_by_api(ctx, ctx.computer, nil) end)

      assert json_response(conn, 200)["removed_at"]
      unboxed(fn -> assert_gone(ctx) end)
    end

    test "is 503 retry under a key, which is not spent, with everything as it was", ctx do
      {{:ok, _place}, conn} =
        overlapped(placed(ctx), fn -> remove_by_api(ctx, ctx.computer, "once") end)

      assert json_response(conn, 503) == %{"error" => "retry"}

      unboxed(fn ->
        assert Repo.get!(Subject, ctx.computer).removed_at == nil
        assert Repo.get!(Node, ctx.node.id).status == :active
        refute Repo.exists?(Key)

        conn = remove_by_api(ctx, ctx.computer, "once")
        assert json_response(conn, 200)["removed_at"]
        assert get_resp_header(conn, "idempotency-replayed") == []
        assert_gone(ctx)
      end)
    end
  end

  # By the time the last node's lock is asked for, the subject is marked, the
  # enrolment ended and the first node locked.
  for key <- [nil, "once"] do
    keyed = if key, do: ", and its key is not spent", else: ""

    test "a lock that cannot be had is 503, with everything as it was#{keyed}", ctx do
      {computer, open, [first, last]} =
        unboxed(fn ->
          made = site_computer!(ctx.owner, ctx.network, purpose: nil)
          %{node: second} = computer_node!(ctx.network, made.machine, made.computer)
          waiting = %{kind: "machine", label: "guest", computer_id: made.computer}
          path = "/networks/#{ctx.network}/computers/#{made.computer}/enrollments"
          body = %{machine_id: subject!(ctx, waiting)}
          %{"enrollment_id" => open} = call!(ctx.owner, :post, path, 201, body)
          {made.computer, open, Enum.sort([made.node.id, second.id])}
        end)

      as_it_is = fn ->
        {Repo.get!(Subject, computer).removed_at, Repo.get!(Enrollment, open).state,
         for(node <- [first, last], do: Repo.get!(Node, node).status),
         Repo.aggregate(NodeEvent, :count)}
      end

      before = unboxed(as_it_is)
      assert {nil, :issued, [:active, :active], _events} = before

      holder = held(fn -> lock("node_events:#{last}") end)

      unboxed(fn ->
        conn = impatiently(fn -> remove_by_api(ctx, computer, unquote(key)) end)
        assert json_response(conn, 503) == %{"error" => "unavailable"}
        assert as_it_is.() == before
        refute Repo.exists?(Key)
      end)

      let_go(holder)

      unboxed(fn ->
        assert json_response(remove_by_api(ctx, computer, unquote(key)), 200)["removed_at"]
        assert {%DateTime{}, :expired, [:revoked, :revoked], _events} = as_it_is.()
      end)
    end
  end

  # Waits no longer than this for any lock.
  defp impatiently(call) do
    Repo.query!("SET lock_timeout = '200ms'")
    conn = call.()
    Repo.query!("RESET lock_timeout")
    conn
  end

  defp lock(key) do
    Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1::text, 0))", [key])
    {:ok, key}
  end
end
