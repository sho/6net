defmodule SixnetWeb.Api.RemoveSubjectTest do
  @moduledoc """
  `DELETE /networks/:id/subjects/:subject_id`: a subject of any kind goes with
  its nodes and its open enrolments, or not at all. What a registration or a
  grant does to it meanwhile is `SixnetWeb.Api.RemoveSubjectConcurrencyTest`'s.
  """

  # Not async: these revoke nodes that have keys, which takes one lock for the
  # whole installation (see `SixnetWeb.Api.SharedDeviceTest`).
  use SixnetWeb.ConnCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog
  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.Events.Event
  alias Sixnet.Idempotency.Key
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Head.Client
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaim
  alias Sixnet.Overlay.NodeEvent
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.ReachGrant
  alias Sixnet.Repo
  alias Sixnet.Subjects.Subject

  @kinds [:machine, :computer, :computers_machine, :runtime]
  # Those that go by `Sixnet.Overlay.Roster.remove_subject/2`.
  @others @kinds -- [:machine]

  setup do
    platform!()
    owner = credential!()
    network = network!(owner)
    place_gateway!(owner, network)
    %{owner: owner, network: network, base: "/networks/#{network}"}
  end

  # A subject of this kind with a node in the network.
  defp made!(ctx, :machine) do
    machine = machine!(ctx.owner, ctx.network)
    %{id: machine, node: node!(ctx.network, %{machine_id: machine})}
  end

  defp made!(ctx, :runtime) do
    runtime = runtime!(ctx)
    %{id: runtime, node: node!(ctx.network, %{case_runtime_id: runtime})}
  end

  defp made!(ctx, kind) do
    %{node: node} = made = site_computer!(ctx.owner, ctx.network, purpose: nil)
    id = if kind == :computer, do: made.computer, else: made.machine
    %{id: id, node: node.id, computer: made.computer, machine: made.machine}
  end

  defp runtime!(ctx), do: subject!(ctx, %{kind: "runtime", label: "run"})

  defp subject!(ctx, made, credential \\ nil, network \\ nil) do
    id = UUIDv7.generate()
    path = "/networks/#{network || ctx.network}/subjects/#{id}"
    call!(credential || ctx.owner, :put, path, 200, made)
    id
  end

  defp at(ctx, id), do: "#{ctx.base}/subjects/#{id}"
  defp remove(ctx, id, key \\ nil), do: call(ctx.owner, :delete, at(ctx, id), %{}, keyed(key))

  defp keyed(nil), do: %{}
  defp keyed(key), do: %{"idempotency-key" => key}

  defp replayed?(conn), do: get_resp_header(conn, "idempotency-replayed") == ["true"]

  # As one removed with its node left: the row alone is marked.
  @long_ago ~U[2026-01-01 00:00:00.000000Z]
  defp removed_at(id), do: Repo.get!(Subject, id).removed_at
  defp status(node), do: Repo.get!(Node, node).status

  defp assert_gone(node) do
    assert status(node) == :revoked
    assert [%NodeClaim{ended_at: %DateTime{}}] = Repo.all_by(NodeClaim, node_id: node)
    for grant <- Repo.all_by(NodeGrant, node_id: node), do: assert(grant.status == :inactive)
    for at <- Repo.all_by(NodeService, node_id: node), do: assert(at.status == :removed)
  end

  # Every row a removal writes, to compare.
  defp rows do
    for table <- [Subject, Enrollment, Node, NodeClaim, NodeGrant, NodeService, NodeEvent, Event],
        do: table |> Repo.all() |> Enum.sort()
  end

  # Every key the head is asked to withdraw is sent to the test.
  defp watch_head do
    test = self()

    Req.Test.stub(Client, fn
      %{method: "DELETE"} = conn ->
        send(test, {:withdrawn, conn.query_string})
        send_resp(conn, 200, "{}")

      conn ->
        ordinal = System.unique_integer([:positive, :monotonic])
        key = %{"id" => "pak-#{ordinal}", "key" => "hskey-auth-#{ordinal}"}
        Req.Test.json(conn, %{"preAuthKey" => key})
    end)
  end

  # What the head is answered for a device that presents this key.
  defp register("hskey-auth-" <> ordinal) do
    secret = Application.get_env(:sixnet, Sixnet.Overlay)[:head_shared_secret]

    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> secret)
      |> put_req_header("content-type", "application/json")
      |> dispatch(
        @endpoint,
        :post,
        "/overlay/head/register",
        Jason.encode!(%{
          preauth_key_id: "pak-" <> ordinal,
          node_key: "nodekey:#{ordinal}",
          machine_key: "mkey:#{ordinal}",
          head_node_id: "hn-#{ordinal}"
        })
      )

    {conn.status, Jason.decode!(conn.resp_body)["error"]}
  end

  for kind <- @kinds, key <- [nil, "once"] do
    keyed = if key, do: ", under a key", else: ""

    test "lets the node of a #{kind} go#{keyed}", ctx do
      %{id: id, node: node} = made!(ctx, unquote(kind))
      service = service!(ctx.owner, ctx.network, node, 8080)
      from = machine_node!(ctx.owner, ctx.network)
      body = %{node_id: from, service_id: service, expires_at: in_an_hour()}
      %{"id" => reach} = call!(ctx.owner, :post, "#{ctx.base}/reach", 201, body)
      before = call!(ctx.owner, :put, at(ctx, id), 200, put_again(unquote(kind)))

      conn = remove(ctx, id, unquote(key))
      assert %{"removed_at" => at} = answer = json_response(conn, 200)
      assert is_binary(at)
      assert answer == %{before | "removed_at" => at}

      assert_gone(node)
      assert Repo.get!(ReachGrant, reach).status == :revoked
      assert status(from) == :active
      assert %{"seen_since" => false} = call!(ctx.owner, :get, at(ctx, id) <> "/presence", 200)

      # Sent again it is the same answer, and nothing is written.
      rows = rows()
      assert json_response(remove(ctx, id), 200) == answer
      assert rows() == rows
    end

    test "finishes a #{kind} that was removed with its node left#{keyed}", ctx do
      %{id: id, node: node} = made!(ctx, unquote(kind))
      mark_removed!(id, @long_ago)
      assert status(node) == :active

      assert json_response(remove(ctx, id, unquote(key)), 200)["removed_at"] ==
               DateTime.to_iso8601(@long_ago)

      assert_gone(node)
      assert removed_at(id) == @long_ago
    end
  end

  defp put_again(:runtime), do: %{kind: "runtime", label: "again"}
  defp put_again(:computer), do: %{kind: "computer", label: "again"}
  defp put_again(_a_machine), do: %{kind: "machine", label: "again"}

  # The order a client takes a computer down in is its own.
  for key <- [nil, "once"],
      order <- [[:machine, :computer], [:computer, :machine], [:node, :machine, :computer]] do
    keyed = if key, do: ", each under a key", else: ""

    test "takes a computer down in the order #{Enum.join(order, ", ")}#{keyed}", ctx do
      made = made!(ctx, :computer)
      [first | _rest] = order = unquote(order)

      for what <- order do
        key = unquote(key) && "#{unquote(key)}-#{what}"

        path =
          if what == :node, do: "/nodes/#{made.node}", else: at(ctx, Map.fetch!(made, what))

        assert call(ctx.owner, :delete, path, %{}, keyed(key)).status == 200
        # The first of them is enough.
        assert {first, status(made.node)} == {first, :revoked}
      end

      assert_gone(made.node)
      for id <- [made.computer, made.machine], do: assert(%DateTime{} = removed_at(id))
    end
  end

  test "writes what revoking a computer's nodes writes", ctx do
    told = fn remove ->
      made = made!(ctx, :computer)
      service!(ctx.owner, ctx.network, made.node, 8080)
      last = Repo.aggregate(Event, :max, :id)
      known = for event <- timeline(ctx), do: event["event_id"]
      remove.(made)

      events =
        Repo.all(from(e in Event, where: e.id > ^last, order_by: e.id))
        |> Enum.map(&{&1.resource, &1.record_id == made.node})

      {events,
       for(
         %{"event_id" => id} = event <- Enum.reverse(timeline(ctx)),
         id not in known,
         do: {event["subject"]["kind"], event["type"]}
       )}
    end

    revoked =
      told.(&call!(ctx.owner, :delete, "#{ctx.base}/computers/#{&1.computer}/nodes", 200))

    assert {[{"nodes", true} | _], [{"node", "revoked"}, {"node_grant", "deactivated"} | _]} =
             revoked

    assert told.(&remove(ctx, &1.computer)) == revoked
    assert told.(&remove(ctx, &1.machine)) == revoked
  end

  for {kind, reason} <- [
        machine: "machine removed",
        computers_machine: "machine removed",
        computer: "computer removed",
        runtime: "runtime removed"
      ] do
    test "the node of a #{kind} ends with its reason", ctx do
      %{id: id, node: node} = made!(ctx, unquote(kind))
      assert remove(ctx, id).status == 200
      revoked = Repo.one!(from(e in NodeEvent, where: e.node_id == ^node and e.kind == "revoked"))
      assert revoked.payload["reason"] == unquote(reason)
    end
  end

  for key <- [nil, "once"] do
    keyed = if key, do: ", under a key", else: ""

    test "a computer finishes a machine that was removed with its node left#{keyed}", ctx do
      made = made!(ctx, :computer)
      for id <- [made.machine, made.computer], do: mark_removed!(id, @long_ago)

      assert remove(ctx, made.computer, unquote(key)).status == 200
      assert_gone(made.node)
      for id <- [made.machine, made.computer], do: assert(removed_at(id) == @long_ago)
    end
  end

  # What the tenant goes by to close what it has open to a node.
  describe "a tenant that reads its events" do
    for kind <- @kinds do
      test "is told of each node a removed #{kind} had, and reads it as revoked", ctx do
        %{id: id, node: first} = made = made!(ctx, unquote(kind))
        nodes = [first, another_node!(ctx, unquote(kind), made)]
        assert told(ctx, fn -> assert remove(ctx, id).status == 200 end) == Enum.sort(nodes)

        for _ <- 1..2 do
          for node <- nodes do
            assert %{"id" => ^node, "status" => "revoked", "network_ids" => []} =
                     call!(ctx.owner, :get, "/nodes/#{node}", 200)
          end

          # And so once the removal is sent again, which is no event.
          assert told(ctx, fn -> assert remove(ctx, id).status == 200 end) == []
        end
      end

      test "is told of a node of a removed #{kind} that had no address yet", ctx do
        %{id: id} = made = made!(ctx, unquote(kind))
        attrs = Map.merge(owner(unquote(kind), made), %{name: "new", head_node_id: "hn-new"})
        actor = Actor.system(:test, network_id: ctx.network)
        {:ok, %{id: node}} = Overlay.enroll_node(actor, attrs)
        refute Repo.exists?(from(g in NodeGrant, where: g.node_id == ^node))

        assert node in told(ctx, fn -> assert remove(ctx, id).status == 200 end)
        # Once: there is no place whose end is told beside it.
        assert [%Event{}] = Repo.all_by(Event, resource: "nodes", record_id: node)
        assert %{"status" => "revoked"} = call!(ctx.owner, :get, "/nodes/#{node}", 200)
      end

      test "is told of a node of a removed #{kind} whose only address is elsewhere", ctx do
        %{id: id} = made = made!(ctx, unquote(kind))
        attrs = Map.merge(owner(unquote(kind), made), %{name: "new", head_node_id: "hn-new"})
        actor = Actor.system(:test, network_id: ctx.network)
        {:ok, node} = Overlay.enroll_node(actor, attrs)
        other = Repo.get!(Network, network!(ctx.owner))
        {:ok, _place} = Grants.ensure(actor, node, other)

        %{"cursor" => cursor} = call!(ctx.owner, :get, "/events?limit=500", 200)
        assert remove(ctx, id).status == 200
        %{"events" => events} = call!(ctx.owner, :get, "/events?limit=500&after=#{cursor}", 200)

        # Once at home, where it had none, and as any place that ends elsewhere.
        told =
          for %{"resource" => "nodes", "record_id" => record} = e <- events,
              record == node.id,
              do: e["network_id"]

        assert Enum.frequencies(told) == %{ctx.network => 1, other.id => 2}
      end

      test "is told of a #{kind} that is removed once its network is closed", ctx do
        %{id: id, node: node} = made!(ctx, unquote(kind))
        call!(ctx.owner, :put, "#{ctx.base}/closure", 200)
        assert told(ctx, fn -> assert remove(ctx, id).status == 200 end) == [node]
        assert_gone(node)
      end
    end
  end

  defp owner(:runtime, %{id: id}), do: %{case_runtime_id: id}
  defp owner(:machine, %{id: id}), do: %{machine_id: id}
  defp owner(_a_computers, %{machine: machine}), do: %{machine_id: machine}

  # Nothing writes such a claim. A 404 would say there is nothing to remove.
  for kind <- @kinds do
    test "a #{kind} whose node another tenant's claim holds is not answered as absent", ctx do
      %{id: id, node: node} = made!(ctx, unquote(kind))
      claim = Repo.get_by!(NodeClaim, node_id: node)
      Repo.update!(Ecto.Changeset.change(claim, tenant_id: nil))

      {conn, log} = with_log(fn -> remove(ctx, id) end)
      assert json_response(conn, 503) == %{"error" => "unavailable"}
      assert log =~ "[error]" and log =~ "node_id: #{node}"
      assert status(node) == :active
      assert removed_at(id) == nil
    end
  end

  # The nodes that `/events` names in the network for what `fun` does.
  defp told(ctx, fun) do
    %{"cursor" => cursor} = call!(ctx.owner, :get, "/events?limit=500", 200)
    fun.()
    %{"events" => events} = call!(ctx.owner, :get, "/events?limit=500&after=#{cursor}", 200)

    here =
      for %{"resource" => "nodes", "record_id" => id} = e <- events, do: {e["network_id"], id}

    assert Enum.all?(here, fn {network, _id} -> network == ctx.network end)
    here |> Enum.map(&elem(&1, 1)) |> Enum.uniq() |> Enum.sort()
  end

  defp timeline(ctx), do: call!(ctx.owner, :get, "#{ctx.base}/timeline?limit=200", 200)["events"]

  describe "an enrolment nobody has used" do
    setup ctx do
      watch_head()
      computer = subject!(ctx, %{kind: "computer", label: "guest", runner: "test-runner"})
      made = %{kind: "machine", label: "guest", computer_id: computer}
      %{computer: computer, machine: subject!(ctx, made)}
    end

    defp mint!(ctx) do
      path = "#{ctx.base}/computers/#{ctx.computer}/enrollments"
      call!(ctx.owner, :post, path, 201, %{machine_id: ctx.machine})["enrollment"]
    end

    # A machine that is removed itself is refused before its key is looked at.
    for {what, refused} <- [
          computer: {410, "expired"},
          machine: {409, "not_in_network"}
        ],
        key <- [nil, "once"] do
      keyed = if key, do: ", under a key", else: ""

      test "ends with the #{what} it was for#{keyed}", ctx do
        %{"enrollment_id" => id, "preauth_key" => key} = mint!(ctx)
        assert remove(ctx, ctx[unquote(what)], unquote(key)).status == 200

        assert Repo.get!(Enrollment, id).state == :expired
        "hskey-auth-" <> ordinal = key
        assert_received {:withdrawn, "id=pak-" <> ^ordinal}
        assert register(key) == unquote(Macro.escape(refused))
        assert Repo.all_by(NodeClaim, machine_id: ctx.machine) == []

        path = "#{ctx.base}/computers/#{ctx.computer}/enrollments"
        assert call(ctx.owner, :post, path, %{machine_id: ctx.machine}).status == 404
        assert %{"status" => "expired"} = call!(ctx.owner, :delete, "/enrollments/#{id}", 200)
      end
    end

    test "ends with the runtime it was for, and there is no other", ctx do
      runtime = Repo.get!(Subject, runtime!(ctx))
      actor = Actor.system(:test, network_id: ctx.network)
      assert {:ok, minted} = Overlay.create_enrollment_for_runtime(actor, runtime)

      assert remove(ctx, runtime.id).status == 200
      assert Repo.get!(Enrollment, minted.enrollment.id).state == :expired
      assert register(minted.preauth_key) == {409, "not_in_network"}

      assert Overlay.create_enrollment_for_runtime(actor, runtime) ==
               {:error, :subject_not_in_organization}
    end

    test "is ended by another removal of what was removed", ctx do
      %{"enrollment_id" => id} = mint!(ctx)
      mark_removed!(ctx.computer, @long_ago)
      assert remove(ctx, ctx.computer).status == 200
      assert Repo.get!(Enrollment, id).state == :expired
    end
  end

  # A `computer_id` is no reference: only a machine of the computer's own
  # network is its.
  test "goes no further than the computer's own network", ctx do
    made = made!(ctx, :computer)
    stranger = credential!()
    naming = %{kind: "machine", label: "elsewhere", computer_id: made.computer}

    [theirs, own] =
      for {credential, network} <- [
            {stranger, network!(stranger)},
            {ctx.owner, network!(ctx.owner)}
          ] do
        machine = subject!(ctx, naming, credential, network)
        %{network: network, machine: machine, node: node!(network, %{machine_id: machine})}
      end

    assert call(stranger, :delete, at(ctx, made.computer)).status == 404
    assert remove(ctx, made.computer).status == 200
    assert_gone(made.node)
    for other <- [theirs, own], do: assert(status(other.node) == :active)

    # It names no computer where it is, and is removed by its own id.
    path = "/networks/#{own.network}/subjects/#{own.machine}"
    call!(ctx.owner, :delete, path, 200)
    assert_gone(own.node)
    assert status(theirs.node) == :active
  end

  test "a put of a removed subject leaves it removed", ctx do
    %{id: id, node: node} = made!(ctx, :computer)
    at = json_response(remove(ctx, id), 200)["removed_at"]

    assert %{"label" => "again", "removed_at" => ^at} =
             call!(ctx.owner, :put, at(ctx, id), 200, put_again(:computer))

    assert_gone(node)
  end

  describe "a removal that fails part-way" do
    setup ctx do
      watch_head()
      made = made!(ctx, :computer)
      %{node: %{id: second}} = computer_node!(ctx.network, made.machine, made.computer)
      path = "#{ctx.base}/computers/#{made.computer}/enrollments"
      # A second machine of its, still joining.
      waiting = %{kind: "machine", label: "guest", computer_id: made.computer}
      body = %{machine_id: subject!(ctx, waiting)}
      %{"enrollment_id" => open} = call!(ctx.owner, :post, path, 201, body)
      [first, last] = Enum.sort([made.node, second])
      %{computer: made.computer, first: first, last: last, open: open}
    end

    defp assert_finished(ctx, key) do
      conn = remove(ctx, ctx.computer, key)
      assert json_response(conn, 200)["removed_at"]
      refute replayed?(conn)
      for node <- [ctx.first, ctx.last], do: assert_gone(node)
      assert Repo.get!(Enrollment, ctx.open).state == :expired
      assert_received {:withdrawn, _key}
    end

    # The first node has been let go of when the second cannot be.
    test "that raises leaves everything as it was, and its key free", ctx do
      before = rows()

      Repo.query!("""
      CREATE FUNCTION refuse_revoking() RETURNS trigger LANGUAGE plpgsql AS $$
      BEGIN RAISE EXCEPTION 'the database is broken'; END;
      $$
      """)

      Repo.query!("""
      CREATE TRIGGER refuse_revoking BEFORE INSERT ON node_events
      FOR EACH ROW WHEN (NEW.kind = 'revoked' AND NEW.node_id = '#{ctx.last}')
      EXECUTE FUNCTION refuse_revoking()
      """)

      assert_raise Postgrex.Error, ~r/the database is broken/, fn ->
        remove(ctx, ctx.computer, "once")
      end

      assert rows() == before
      refute Repo.exists?(Key)
      refute_received {:withdrawn, _key}

      Repo.query!("DROP TRIGGER refuse_revoking ON node_events")
      assert_finished(ctx, "once")
    end
  end

  for kind <- @others do
    test "a #{kind}'s removal answered from its key does nothing, and a new key finishes it",
         ctx do
      %{id: id} = made = made!(ctx, unquote(kind))
      first = remove(ctx, id, "old")
      assert json_response(first, 200)

      # Removed, answered under that key, and with a node left.
      id |> mark_removed!() |> Ecto.Changeset.change(removed_at: nil) |> Repo.update!()
      left = another_node!(ctx, unquote(kind), made)
      mark_removed!(id, @long_ago)

      replay = remove(ctx, id, "old")
      assert replayed?(replay)
      assert replay.resp_body == first.resp_body
      assert status(left) == :active

      finished = remove(ctx, id, "new")
      assert json_response(finished, 200)
      refute replayed?(finished)
      assert_gone(left)
    end
  end

  defp another_node!(ctx, :runtime, %{id: id}), do: node!(ctx.network, %{case_runtime_id: id})
  defp another_node!(ctx, :machine, %{id: id}), do: node!(ctx.network, %{machine_id: id})

  defp another_node!(ctx, _a_computers, made),
    do: computer_node!(ctx.network, made.machine, made.computer).node.id
end
