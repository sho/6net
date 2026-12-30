defmodule Sixnet.Overlay.ReplacementFailureTest do
  @moduledoc """
  A replacement whose second node cannot be revoked: both nodes stay on the
  network and connected. Where the revocation is the join's (`replace: true`),
  the new node stays too and the job is run again. Where it is the call's own (a
  share's, a computer's), the enrolment minted to replace them is ended.
  """

  # Not async: the trigger below locks the node events table.
  use SixnetWeb.ConnCase, async: false

  @moduletag :capture_log

  import ExUnit.CaptureLog
  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.AfterCommit
  alias Sixnet.Idempotency.Key
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Connections
  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Overlay.EnrollmentFlow
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaims
  alias Sixnet.Overlay.Nodes
  alias Sixnet.Overlay.ReplacementWorker
  alias Sixnet.Repo
  alias Sixnet.Subjects.Subject

  setup do
    platform!()
    credential = credential!()
    network = network!(credential)
    place_gateway!(credential, network)
    machine = machine!(credential, network)
    first = node!(network, %{machine_id: machine})
    second = node!(network, %{machine_id: machine})
    for node <- [first, second], do: :ok = Connections.subscribe(node)

    %{
      credential: credential,
      network: network,
      machine: machine,
      first: first,
      second: second,
      actor: Actor.system(:test, network_id: network),
      tenant_id: NodeClaims.tenant_of(network)
    }
  end

  # Goes away with the test's transaction.
  defp refuse_revoking(node, how) do
    Repo.query!("""
    CREATE FUNCTION refuse_revoking() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN #{refusal(how)} END;
    $$
    """)

    Repo.query!("""
    CREATE TRIGGER refuse_revoking BEFORE INSERT ON node_events
    FOR EACH ROW WHEN (NEW.kind = 'revoked' AND NEW.node_id = '#{node}')
    EXECUTE FUNCTION refuse_revoking()
    """)
  end

  defp refusal(:raised), do: "RAISE EXCEPTION 'the database is broken';"

  # A constraint the event's changeset knows, so it is `{:error, changeset}`.
  defp refusal(:handled) do
    "RAISE EXCEPTION USING ERRCODE = 'unique_violation', " <>
      "CONSTRAINT = 'node_events_node_id_seq_index';"
  end

  defp allow_revoking, do: Repo.query!("DROP TRIGGER refuse_revoking ON node_events")

  # Every key the head is asked to withdraw is sent to the test.
  defp watch_head do
    test = self()

    Req.Test.stub(Sixnet.Overlay.Head.Client, fn
      %{method: "DELETE"} = conn ->
        send(test, {:withdrawn, conn.query_string})
        send_resp(conn, 200, "{}")

      conn ->
        ordinal = System.unique_integer([:positive, :monotonic])
        key = %{"id" => "pak-#{ordinal}", "key" => "hskey-auth-#{ordinal}"}
        send(test, {:minted, "id=pak-#{ordinal}"})
        Req.Test.json(conn, %{"preAuthKey" => key})
    end)
  end

  defp status(node), do: Repo.get!(Node, node).status
  defp nodes(ctx), do: Enum.map([ctx.first, ctx.second], &Repo.get!(Node, &1))

  defp states(machine),
    do: Enum.sort(for e <- Repo.all(Enrollment), e.machine_id == machine, do: e.state)

  defp assert_nothing_replaced(ctx) do
    assert {status(ctx.first), status(ctx.second)} == {:active, :active}
    refute_received {:node_connection, :credential_revoked}
    assert states(ctx.machine) == [:expired]
    assert_received {:minted, key}
    assert_received {:withdrawn, ^key}
  end

  # A node that has joined by an enrolment that replaces, and the job it queued.
  defp join_replacing!(ctx) do
    path = "/networks/#{ctx.network}/subjects/#{ctx.machine}/enrollments"
    body = call!(ctx.credential, :post, path, 201, %{replace: true})
    assert %{"replaced" => [], "replaces" => replaces, "enrollment" => material} = body
    assert Enum.sort(replaces) == Enum.sort([ctx.first, ctx.second])

    node = Repo.get!(Node, register!(material).id)
    trade = %{enrollment_id: material["enrollment_id"], nonce: material["nonce"]}
    assert {:ok, _exchanged} = EnrollmentFlow.exchange(node, trade)

    [job] = for job <- Repo.all(Oban.Job), job.worker == inspect(ReplacementWorker), do: job
    {node.id, job}
  end

  test "a job that fails part way revokes neither, and run again revokes both", ctx do
    {new, job} = join_replacing!(ctx)

    refuse_revoking(ctx.second, :handled)
    assert {:error, %Ecto.Changeset{}} = ReplacementWorker.perform(job)
    assert Enum.map([ctx.first, ctx.second, new], &status/1) == [:active, :active, :active]
    refute_received {:node_connection, :credential_revoked}

    Repo.query!("DROP FUNCTION refuse_revoking() CASCADE")
    refuse_revoking(ctx.second, :raised)
    assert_raise Postgrex.Error, ~r/database is broken/, fn -> ReplacementWorker.perform(job) end
    assert Enum.map([ctx.first, ctx.second, new], &status/1) == [:active, :active, :active]
    refute_received {:node_connection, :credential_revoked}

    allow_revoking()
    assert ReplacementWorker.perform(job) == :ok
    assert Enum.map([ctx.first, ctx.second, new], &status/1) == [:revoked, :revoked, :active]
    assert_received {:node_connection, :credential_revoked}
    assert_received {:node_connection, :credential_revoked}
    refute_received {:node_connection, :credential_revoked}
  end

  test "an exception part way ends the new enrolment, and a retry leaves one open", ctx do
    subjects = "/networks/#{ctx.network}/subjects"
    [computer, machine] = [UUIDv7.generate(), UUIDv7.generate()]
    made = %{kind: "computer", label: "guest", runner: "test-runner"}
    call!(ctx.credential, :put, "#{subjects}/#{computer}", 200, made)
    made = %{kind: "machine", label: "guest", computer_id: computer}
    call!(ctx.credential, :put, "#{subjects}/#{machine}", 200, made)
    node = node!(ctx.network, %{machine_id: machine})
    :ok = Connections.subscribe(node)

    path = "/networks/#{ctx.network}/computers/#{computer}/enrollments"
    headers = %{"idempotency-key" => "replace"}
    send = fn -> call(ctx.credential, :post, path, %{machine_id: machine}, headers) end
    refuse_revoking(node, :raised)

    assert_raise Postgrex.Error, ~r/database is broken/, send
    assert status(node) == :active
    refute_received {:node_connection, :credential_revoked}
    assert states(machine) == [:expired]

    # The key stays claimed: its call was cut short, and a retry waits.
    allow_revoking()
    assert %{"error" => "idempotency_key_in_use"} = json_response(send.(), 409)

    claimed = DateTime.add(DateTime.utc_now(), -301, :second)

    Key
    |> Repo.get_by!(key: "replace")
    |> Ecto.Changeset.change(claimed_at: claimed)
    |> Repo.update!()

    assert %{"status" => "minted"} = json_response(send.(), 201)
    assert status(node) == :revoked
    assert states(machine) == [:expired, :issued]
    assert_received {:node_connection, :credential_revoked}
  end

  test "a cleanup that fails as well is logged and does not hide the first failure", ctx do
    refuse_revoking(ctx.second, :raised)

    Repo.query!("""
    CREATE FUNCTION refuse_ending() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN RAISE EXCEPTION 'the cleanup is broken'; END;
    $$
    """)

    Repo.query!("""
    CREATE TRIGGER refuse_ending BEFORE INSERT ON enrollment_events
    FOR EACH ROW WHEN (NEW.kind = 'expired') EXECUTE FUNCTION refuse_ending()
    """)

    log =
      capture_log(fn ->
        assert_raise Postgrex.Error, ~r/database is broken/, fn ->
          Overlay.enroll_for_share(
            %{ctx.actor | kind: "desk_share"},
            Repo.get!(Subject, ctx.machine)
          )
        end
      end)

    assert log =~ "left open by a failed replacement"
    assert log =~ "the cleanup is broken"
  end

  test "a share's replacement that fails ends its new enrolment too", ctx do
    actor = %{ctx.actor | kind: "desk_share"}
    machine = Repo.get!(Subject, ctx.machine)
    watch_head()
    refuse_revoking(ctx.first, :raised)

    assert_raise Postgrex.Error, ~r/database is broken/, fn ->
      Overlay.enroll_for_share(actor, machine)
    end

    assert_nothing_replaced(ctx)

    Repo.query!("DROP FUNCTION refuse_revoking() CASCADE")
    refuse_revoking(ctx.first, :handled)
    assert {:error, %Ecto.Changeset{}} = Overlay.enroll_for_share(actor, machine)
    assert states(ctx.machine) == [:expired, :expired]
  end

  describe "a node's connection is told of its revocation" do
    test "only when every node's commits", ctx do
      refuse_revoking(ctx.second, :handled)

      assert {:error, %Ecto.Changeset{}} =
               Nodes.release_together(ctx.actor, nodes(ctx), ctx.tenant_id, "test")

      assert {status(ctx.first), status(ctx.second)} == {:active, :active}
      refute_received {:node_connection, :credential_revoked}

      Repo.query!("DROP FUNCTION refuse_revoking() CASCADE")
      refuse_revoking(ctx.second, :raised)

      assert_raise Postgrex.Error, ~r/database is broken/, fn ->
        Nodes.release_together(ctx.actor, nodes(ctx), ctx.tenant_id, "test")
      end

      assert {status(ctx.first), status(ctx.second)} == {:active, :active}
      refute_received {:node_connection, :credential_revoked}

      allow_revoking()

      assert {:ok, [_first, _second]} =
               Nodes.release_together(ctx.actor, nodes(ctx), ctx.tenant_id, "test")

      assert_received {:node_connection, :credential_revoked}
      assert_received {:node_connection, :credential_revoked}
      refute_received {:node_connection, :credential_revoked}
    end

    test "only after the transaction that revokes it", ctx do
      node = Repo.get!(Node, ctx.first)
      seeded = MapSet.new(Nodes.revocation_org_ids(node.id))

      revoke = fn result ->
        AfterCommit.transact(fn ->
          {:ok, _revoked} = Nodes.revoke(ctx.actor, node, "test", seeded)
          refute_received {:node_connection, :credential_revoked}
          result
        end)
      end

      assert revoke.({:error, :changed_my_mind}) == {:error, :changed_my_mind}
      refute_received {:node_connection, :credential_revoked}

      assert revoke.({:ok, :done}) == {:ok, :done}
      assert_received {:node_connection, :credential_revoked}

      assert {:ok, _revoked} = Nodes.revoke(ctx.actor, Repo.get!(Node, ctx.second), "test")
      assert_received {:node_connection, :credential_revoked}
    end
  end
end
