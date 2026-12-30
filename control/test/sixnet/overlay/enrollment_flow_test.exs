defmodule Sixnet.Overlay.EnrollmentFlowTest do
  @moduledoc """
  The two synchronous callbacks the head makes inside its own write
  transaction (master §2.3), and the state machine behind them.

  Everything here is about a RETRY. The head allocates its node id inside a
  gorm transaction and calls back before committing, so Sixnet sees a
  callback for every attempt the head makes — including the ones the head then
  rolled back. Telling "the same registration, again" from "somebody else
  holding this pre-auth key" is the whole job, and design §4 draws the line in
  a particular place: the node key and the machine key are the identity, the
  head node id is the head's own bookkeeping.
  """

  use Sixnet.DataCase, async: true
  use Oban.Testing, repo: Sixnet.Repo

  import Ecto.Query
  import ExUnit.CaptureLog
  import Sixnet.OverlayFixtures

  alias Sixnet.Slug
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Overlay.EnrollmentEvent
  alias Sixnet.Overlay.EnrollmentFlow
  alias Sixnet.Overlay.GrantWorker
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeKey
  alias Sixnet.Overlay.Nodes
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Overlay.WorldRevision

  setup do
    stub_head!()

    scope = overlay_scope_fixture()
    enrollment = issued(scope)

    %{scope: scope, enrollment: enrollment, callback: callback(enrollment)}
  end

  defp unique, do: System.unique_integer([:positive])

  defp issued(scope, subject \\ nil) do
    subject = subject || %{user_id: scope.id}

    {:ok, enrollment} =
      Overlay.mint_enrollment(scope, Map.put(subject, :nonce_hash, "sha256:#{unique()}"))

    {:ok, enrollment} =
      Overlay.issue_enrollment(
        scope,
        enrollment,
        "pk-#{unique()}",
        DateTime.add(DateTime.utc_now(), 600, :second)
      )

    enrollment
  end

  defp callback(%Enrollment{} = enrollment) do
    %{
      preauth_key_id: enrollment.preauth_key_id,
      node_key: "nodekey:#{unique()}",
      machine_key: "mkey:#{unique()}",
      head_node_id: "hn-#{unique()}"
    }
  end

  defp reload(%Enrollment{id: id}), do: Repo.get!(Enrollment, id)

  # The grant is deferred to `GrantWorker`, which shares the `:overlay` queue
  # with `RenderWorker` — so one recursive drain grants the node and then runs
  # the render the grant enqueues.
  defp drain_overlay,
    do: Oban.drain_queue(queue: :overlay, with_recursion: true, with_safety: false)

  defp grant_of(node_id, org_id),
    do: Repo.get_by(NodeGrant, node_id: node_id, organization_id: org_id)

  defp events(%Enrollment{id: id}) do
    Repo.all(from(e in EnrollmentEvent, where: e.enrollment_id == ^id, order_by: e.seq))
  end

  describe "register/1" do
    test "an issued enrollment cannot admit its machine after deletion", ctx do
      machine =
        Sixnet.AccountsFixtures.machine_fixture(%{organization: network_of(ctx.scope)})

      enrollment = issued(ctx.scope, %{machine_id: machine.id})
      assert {:ok, _} = Sixnet.Overlay.remove_machine(ctx.scope, machine)

      assert {:error, :subject_not_in_organization} =
               EnrollmentFlow.register(callback(enrollment))

      assert is_nil(reload(enrollment).node_id)
      refute Repo.exists?(from(n in Node, where: n.machine_id == ^machine.id))
    end

    test "binds an issued enrollment to a new node, placed in the tenant", ctx do
      assert {:ok, %{node_id: node_id, world: nil}} = EnrollmentFlow.register(ctx.callback)

      node = Repo.get!(Node, node_id)
      assert node.status == :active
      assert node.head_node_id == ctx.callback.head_node_id

      # The key the head presented is the node's first open interval.
      assert [%NodeKey{node_key: key, active_until: nil}] =
               Repo.all(from(k in NodeKey, where: k.node_id == ^node_id))

      assert key == ctx.callback.node_key

      # The grant is DEFERRED: registration binds the node but the node holds no
      # address in the tenant yet — no `NodeGrant` row until the queue drains.
      refute grant_of(node_id, ctx.scope.network_id)

      enrollment = reload(ctx.enrollment)
      assert enrollment.state == :registered
      assert enrollment.node_id == node_id
      assert enrollment.node_key == ctx.callback.node_key
      assert enrollment.machine_key == ctx.callback.machine_key
      assert enrollment.head_node_id == ctx.callback.head_node_id

      # What is queued in the same transaction is the GrantWorker, carrying the
      # node, its tenant, and the `registered` event that causes the grant — not
      # the render (the grant enqueues that when it runs).
      %EnrollmentEvent{id: registered_id, kind: "registered"} = List.last(events(ctx.enrollment))

      assert_enqueued(
        worker: GrantWorker,
        args: %{
          "node_id" => node_id,
          "organization_id" => ctx.scope.network_id,
          "registered_event_id" => registered_id
        }
      )

      # And once the queue drains, the grant lands: the node's place in the
      # tenant the enrollment was minted in.
      drain_overlay()

      assert %NodeGrant{status: :active} = grant_of(node_id, ctx.scope.network_id)
    end

    test "a person's node is granted in every organization they belong to, home first", ctx do
      second = Sixnet.AccountsFixtures.organization_fixture()
      _gateway = gateway_fixture(bound_to(ctx.scope, second))

      assert {:ok, %{node_id: node_id}} = EnrollmentFlow.register(ctx.callback)

      assert [first_job, second_job] =
               all_enqueued(worker: GrantWorker)
               |> Enum.filter(&(&1.args["node_id"] == node_id))
               |> Enum.sort_by(& &1.id)

      assert first_job.args["organization_id"] == ctx.scope.network_id
      assert second_job.args["organization_id"] == second.id

      drain_overlay()
      assert %NodeGrant{status: :active} = grant_of(node_id, ctx.scope.network_id)
      assert %NodeGrant{status: :active} = grant_of(node_id, second.id)
    end

    test "a person's organization with no gateway is not granted", ctx do
      gatewayless = Sixnet.AccountsFixtures.organization_fixture()
      _bound = bound_to(ctx.scope, gatewayless)

      assert {:ok, %{node_id: node_id}} = EnrollmentFlow.register(ctx.callback)

      assert [job] =
               Enum.filter(all_enqueued(worker: GrantWorker), &(&1.args["node_id"] == node_id))

      assert job.args["organization_id"] == ctx.scope.network_id
    end

    test "a machine's node is granted in its own organization alone", ctx do
      machine =
        Sixnet.AccountsFixtures.machine_fixture(%{organization: network_of(ctx.scope)})

      enrollment = issued(ctx.scope, %{machine_id: machine.id})

      assert {:ok, %{node_id: node_id}} = EnrollmentFlow.register(callback(enrollment))

      assert [job] =
               Enum.filter(all_enqueued(worker: GrantWorker), &(&1.args["node_id"] == node_id))

      assert job.args["organization_id"] == ctx.scope.network_id
    end

    test "the World comes back once the grant and render have run", ctx do
      _gateway = gateway_fixture(ctx.scope)

      assert {:ok, %{node_id: node_id, world: nil}} = EnrollmentFlow.register(ctx.callback)

      # Draining the `:overlay` queue runs the deferred grant and then the render
      # the grant enqueues — recursively, since both share the queue.
      drain_overlay()

      assert {:ok, %{node_id: ^node_id, world: %WorldRevision{revision: 1} = world}} =
               EnrollmentFlow.register(ctx.callback)

      assert world.rendered["head_node_id"] == ctx.callback.head_node_id
    end

    test "an exact repeat is the same answer and appends nothing", ctx do
      assert {:ok, %{node_id: node_id}} = EnrollmentFlow.register(ctx.callback)
      before = events(ctx.enrollment)

      assert {:ok, %{node_id: ^node_id}} = EnrollmentFlow.register(ctx.callback)
      assert {:ok, %{node_id: ^node_id}} = EnrollmentFlow.register(ctx.callback)

      # Idempotent BY CONTENT: three identical callbacks, one binding, one
      # node, and one `registered` event on the stream.
      assert events(ctx.enrollment) == before
      assert Repo.aggregate(from(n in Node, where: n.id == ^node_id), :count) == 1
    end

    test "a new head node id is accepted and overwritten while registered", ctx do
      assert {:ok, %{node_id: node_id}} = EnrollmentFlow.register(ctx.callback)

      retried = %{ctx.callback | head_node_id: "hn-retry-#{unique()}"}

      # The head's transaction rolled back and it came round again with a new
      # id of its own. Same machine, same keys — nothing has been compromised,
      # and no node has used the id it is replacing.
      assert {:ok, %{node_id: ^node_id}} = EnrollmentFlow.register(retried)

      assert reload(ctx.enrollment).head_node_id == retried.head_node_id

      # The node has to follow it: the World is served BY head node id, so a
      # node still carrying the old one is a node the head cannot look up.
      assert Repo.get!(Node, node_id).head_node_id == retried.head_node_id
    end

    test "a head node id another node has is answered before the node is written", ctx do
      {:ok, %{node_id: other_id}} = EnrollmentFlow.register(callback(issued(ctx.scope)))
      other = Repo.get!(Node, other_id)
      first = %{ctx.callback | head_node_id: other.head_node_id}

      # Its first registration, which would insert its node.
      {{:error, inserting}, queries} = queries(fn -> EnrollmentFlow.register(first) end)
      refute writes_node?(queries)
      assert %Enrollment{state: :issued, node_id: nil} = reload(ctx.enrollment)

      # A later one, which would move the node it has.
      assert {:ok, %{node_id: node_id}} = EnrollmentFlow.register(ctx.callback)
      node = Repo.get!(Node, node_id)
      {{:error, moving}, queries} = queries(fn -> EnrollmentFlow.register(first) end)
      refute writes_node?(queries)
      assert Repo.get!(Node, node_id) == node
      assert Repo.get!(Node, other_id) == other

      # Each is the error the index itself gives.
      taken = %{name: "n", user_id: ctx.scope.id, head_node_id: other.head_node_id}
      {:error, inserted} = %Node{} |> Node.changeset(taken) |> Repo.insert()
      {:error, moved} = node |> Node.changeset(taken) |> Repo.update()

      assert {inserting.errors, inserting.action} == {inserted.errors, inserted.action}
      assert {moving.errors, moving.action} == {moved.errors, moved.action}
      assert [head_node_id: _taken] = moving.errors
    end

    test "a node that is not valid is told that, whoever has its head node id", ctx do
      {:ok, %{node_id: other_id}} = EnrollmentFlow.register(ctx.callback)
      taken = %{user_id: ctx.scope.id, head_node_id: Repo.get!(Node, other_id).head_node_id}

      assert {:error, refused} = Overlay.enroll_node(ctx.scope, taken)
      assert [name: {_message, validation: :required}] = refused.errors
    end

    test "a head node id is looked up only where a node's changes", ctx do
      {{:ok, %{node_id: node_id}}, queries} =
        queries(fn -> EnrollmentFlow.register(ctx.callback) end)

      assert Enum.count(queries, &looks_up_head_node_id?/1) == 1

      node = Repo.get!(Node, node_id)
      {{:ok, renamed}, queries} = queries(fn -> Nodes.rename(ctx.scope, node, "renamed") end)
      assert renamed.head_node_id == node.head_node_id
      assert writes_node?(queries)
      refute Enum.any?(queries, &looks_up_head_node_id?/1)
    end

    defp writes_node?(queries), do: Enum.any?(queries, &(&1 =~ ~r/^(INSERT INTO|UPDATE) "nodes"/))

    defp looks_up_head_node_id?(query),
      do: query =~ ~r/^SELECT .* FROM "nodes" .* WHERE .*"head_node_id" = /

    test "a new head node id is refused once the enrollment is exchanged", ctx do
      assert {:ok, _answer} = EnrollmentFlow.register(ctx.callback)
      {:ok, _enrollment} = Overlay.exchange_enrollment(ctx.scope, reload(ctx.enrollment))

      retried = %{ctx.callback | head_node_id: "hn-retry-#{unique()}"}

      # Past the exchange the node has its material and is using the id it was
      # given. Moving it now would strand a node that is already on the
      # network.
      assert {:error, :refused} = EnrollmentFlow.register(retried)
      assert reload(ctx.enrollment).head_node_id == ctx.callback.head_node_id
    end

    test "an exact repeat after the exchange is still the same answer", ctx do
      assert {:ok, %{node_id: node_id}} = EnrollmentFlow.register(ctx.callback)
      {:ok, _enrollment} = Overlay.exchange_enrollment(ctx.scope, reload(ctx.enrollment))

      assert {:ok, %{node_id: ^node_id}} = EnrollmentFlow.register(ctx.callback)
      assert reload(ctx.enrollment).state == :exchanged
    end

    test "a different node key compromises the enrollment", ctx do
      assert {:ok, _answer} = EnrollmentFlow.register(ctx.callback)

      presented = "nodekey:someone-else-#{unique()}"

      assert {:error, :compromised} =
               EnrollmentFlow.register(%{ctx.callback | node_key: presented})

      enrollment = reload(ctx.enrollment)
      assert enrollment.state == :compromised

      # The binding already recorded is KEPT — the enrollment must still say
      # which node it really bound to — and what was presented instead is the
      # evidence.
      assert enrollment.node_key == ctx.callback.node_key

      assert %EnrollmentEvent{kind: "compromised", payload: payload} =
               List.last(events(ctx.enrollment))

      assert payload["presented_node_key"] == presented
    end

    test "a different machine key compromises the enrollment too", ctx do
      assert {:ok, _answer} = EnrollmentFlow.register(ctx.callback)

      presented = "mkey:someone-else-#{unique()}"

      assert {:error, :compromised} =
               EnrollmentFlow.register(%{ctx.callback | machine_key: presented})

      assert reload(ctx.enrollment).state == :compromised

      # The node key matched, so the evidence that matters is the machine key,
      # and the reason line is where it is written.
      assert %EnrollmentEvent{kind: "compromised", payload: payload} =
               List.last(events(ctx.enrollment))

      assert payload["reason"] =~ presented
    end

    test "a compromised enrollment refuses everything afterwards", ctx do
      assert {:ok, _answer} = EnrollmentFlow.register(ctx.callback)

      assert {:error, :compromised} =
               EnrollmentFlow.register(%{ctx.callback | node_key: "nodekey:other"})

      # Including the binding that was legitimate a moment ago. Nothing talks a
      # compromised enrollment back into a good state.
      assert {:error, :compromised} = EnrollmentFlow.register(ctx.callback)
    end

    @tag :capture_log
    test "an unknown pre-auth key is refused and costs no aggregate", _ctx do
      before = Repo.aggregate(EnrollmentEvent, :count)

      assert {:error, :unknown_key} =
               EnrollmentFlow.register(%{
                 preauth_key_id: "pk-nobody-minted-this",
                 node_key: "nodekey:x",
                 machine_key: "mkey:x",
                 head_node_id: "hn-x"
               })

      # There is no aggregate to append to. A refusal that MINTED one would be
      # an unauthenticated writer of the enrollment ledger.
      assert Repo.aggregate(EnrollmentEvent, :count) == before
    end

    test "an unknown pre-auth key is a log line, because nothing else will mention it" do
      # The head holds no session, no organization and no membership, so this
      # refusal appears in no audit trail and on no page. The log IS the record,
      # and it has to name what was presented — a key id somebody guessed at
      # and the head node id they were trying to bind to it.
      log =
        capture_log(fn ->
          assert {:error, :unknown_key} =
                   EnrollmentFlow.register(%{
                     preauth_key_id: "pk-nobody-minted-this",
                     node_key: "nodekey:x",
                     machine_key: "mkey:x",
                     head_node_id: "hn-knocking"
                   })
        end)

      assert log =~ "unknown pre-auth key"
      assert log =~ "pk-nobody-minted-this"
      assert log =~ "hn-knocking"
    end

    test "a pre-auth key past its expiry is refused", ctx do
      {:ok, enrollment} =
        Overlay.mint_enrollment(ctx.scope, %{
          user_id: ctx.scope.id,
          nonce_hash: "sha256:#{unique()}"
        })

      {:ok, enrollment} =
        Overlay.issue_enrollment(
          ctx.scope,
          enrollment,
          "pk-stale-#{unique()}",
          DateTime.add(DateTime.utc_now(), -60, :second)
        )

      assert {:error, :expired} = EnrollmentFlow.register(callback(enrollment))

      # Left `issued`, not ended: the sweeper that expires stale enrollments is
      # S3's, and a refusal is not the same fact as an expiry.
      assert reload(enrollment).state == :issued
    end

    test "an enrollment somebody already refused stays refused", ctx do
      {:ok, _enrollment} =
        Overlay.refuse_enrollment(ctx.scope, ctx.enrollment, "the operator said no")

      assert {:error, :refused} = EnrollmentFlow.register(ctx.callback)
    end

    test "a different key is compromising on an enrollment that has expired", ctx do
      assert {:ok, _answer} = EnrollmentFlow.register(ctx.callback)

      {:ok, _enrollment} =
        Overlay.expire_enrollment(ctx.scope, reload(ctx.enrollment), "nobody used it")

      presented = "nodekey:someone-else-#{unique()}"

      # Master §6 says "in any state", and this is the state that tests it: an
      # enrollment that lapsed an hour ago is exactly the one somebody holding
      # a stolen key would present, and answering `:expired` would leave no
      # record of the attempt at all.
      assert {:error, :compromised} =
               EnrollmentFlow.register(%{ctx.callback | node_key: presented})

      assert %EnrollmentEvent{kind: "compromised", payload: payload} =
               List.last(events(ctx.enrollment))

      assert payload["presented_node_key"] == presented

      # The event is the record. The fold absorbs a terminal state, so the row
      # still says `:expired` — the enrollment ended before this arrived, and
      # the incident is read off the stream.
      assert reload(ctx.enrollment).state == :expired
    end

    test "a different key is compromising on an enrollment somebody refused", ctx do
      assert {:ok, _answer} = EnrollmentFlow.register(ctx.callback)

      {:ok, _enrollment} =
        Overlay.refuse_enrollment(ctx.scope, reload(ctx.enrollment), "the operator said no")

      presented = "mkey:someone-else-#{unique()}"

      assert {:error, :compromised} =
               EnrollmentFlow.register(%{ctx.callback | machine_key: presented})

      assert %EnrollmentEvent{kind: "compromised", payload: payload} =
               List.last(events(ctx.enrollment))

      assert payload["reason"] =~ presented
      assert reload(ctx.enrollment).state == :refused
    end

    test "a compromised enrollment appends nothing more, however hard it is hit", ctx do
      assert {:ok, _answer} = EnrollmentFlow.register(ctx.callback)

      assert {:error, :compromised} =
               EnrollmentFlow.register(%{ctx.callback | node_key: "nodekey:other"})

      after_incident = events(ctx.enrollment)

      # The record exists and nothing is added to it. An unauthenticated caller
      # who could grow a ledger by retrying is an unauthenticated writer.
      assert {:error, :compromised} =
               EnrollmentFlow.register(%{ctx.callback | node_key: "nodekey:other-again"})

      assert events(ctx.enrollment) == after_incident
    end

    test "a registration whose node has been revoked is refused, repeat or rebind", ctx do
      assert {:ok, %{node_id: node_id}} = EnrollmentFlow.register(ctx.callback)

      # OVL-HARDEN-01 slice 3: the pending-revoke door (revoking a node before its
      # grant lands) is slice 3's. Here the node is granted first — drain the
      # `:overlay` queue — so the existing `granted_in/2`-gated revoke applies.
      drain_overlay()

      {:ok, _node} =
        Overlay.revoke_node(
          ctx.scope,
          Repo.get!(Node, node_id),
          network_of(ctx.scope),
          "the laptop was seized"
        )

      # The exact repeat — the head asking again for the binding it already
      # holds — and the rebind both stop here. Revocation is terminal, and a
      # seized machine presenting the right keys is the case this exists for.
      assert {:error, :refused} = EnrollmentFlow.register(ctx.callback)

      retried = %{ctx.callback | head_node_id: "hn-retry-#{unique()}"}
      assert {:error, :refused} = EnrollmentFlow.register(retried)

      assert reload(ctx.enrollment).head_node_id == ctx.callback.head_node_id
      assert Repo.get!(Node, node_id).head_node_id == ctx.callback.head_node_id
    end

    test "a rebind answers with no World, and keeps answering nil until it renders", ctx do
      _gateway = gateway_fixture(ctx.scope)

      assert {:ok, %{node_id: node_id, world: nil}} = EnrollmentFlow.register(ctx.callback)
      # Grant then render, both deferred to the `:overlay` queue.
      drain_overlay()
      assert {:ok, %{world: %WorldRevision{}}} = EnrollmentFlow.register(ctx.callback)

      retried = %{ctx.callback | head_node_id: "hn-retry-#{unique()}"}

      # There IS a stored World now, and it names the id the head has just
      # abandoned. Serving it would hand the head a document keyed to an id it
      # no longer has.
      assert {:ok, %{node_id: ^node_id, world: nil}} = EnrollmentFlow.register(retried)

      # And a retry of the rebind is still nil, for the same reason: the answer
      # carries a World only while that World names the id being asked about.
      assert {:ok, %{node_id: ^node_id, world: nil}} = EnrollmentFlow.register(retried)

      assert :ok = perform_job(RenderWorker, %{"node_id" => node_id})

      assert {:ok, %{world: %WorldRevision{} = world}} = EnrollmentFlow.register(retried)
      assert world.rendered["head_node_id"] == retried.head_node_id
    end

    test "a person's node is named machine-dot-person, slugged one segment at a time", ctx do
      enrollment =
        issued(ctx.scope, %{
          user_id: ctx.scope.id,
          machine_label: "Ada’s MacBook Pro.local"
        })

      assert {:ok, %{node_id: node_id}} = EnrollmentFlow.register(callback(enrollment))

      assert Repo.get!(Node, node_id).name ==
               "adas-macbook-prolocal.#{Slug.slugify(person_of(ctx.scope).label)}"
    end

    test "a person's node with no machine label keeps the old one-segment name", ctx do
      assert {:ok, %{node_id: node_id}} = EnrollmentFlow.register(ctx.callback)

      assert Repo.get!(Node, node_id).name == Slug.slugify(person_of(ctx.scope).label)
    end
  end

  describe "rotate/1" do
    setup ctx do
      {:ok, %{node_id: node_id}} = EnrollmentFlow.register(ctx.callback)

      Map.put(ctx, :node, Repo.get!(Node, node_id))
    end

    defp keys(node) do
      Repo.all(
        from(k in NodeKey, where: k.node_id == ^node.id, order_by: k.active_from, select: k)
      )
    end

    test "closes the old interval and opens the new one", ctx do
      new_key = "nodekey:rotated-#{unique()}"

      assert :ok =
               EnrollmentFlow.rotate(%{
                 head_node_id: ctx.node.head_node_id,
                 old_key: ctx.callback.node_key,
                 new_key: new_key
               })

      assert [old, new] = keys(ctx.node)
      assert old.node_key == ctx.callback.node_key
      refute is_nil(old.active_until)
      assert new.node_key == new_key
      assert is_nil(new.active_until)

      assert_enqueued(worker: RenderWorker, args: %{"node_id" => ctx.node.id})
    end

    test "is idempotent on the new key", ctx do
      new_key = "nodekey:rotated-#{unique()}"

      rotation = %{
        head_node_id: ctx.node.head_node_id,
        old_key: ctx.callback.node_key,
        new_key: new_key
      }

      assert :ok = EnrollmentFlow.rotate(rotation)
      after_first = keys(ctx.node)

      # The head did not hear the first answer and asked again. The new key is
      # already the open interval, so there is nothing to rotate and nothing to
      # append — a second `key_rotated` would close the interval it just
      # opened and open a second one for the same key.
      assert :ok = EnrollmentFlow.rotate(rotation)
      assert keys(ctx.node) == after_first
    end

    test "an old key that is not the open interval is refused", ctx do
      assert {:error, :refused} =
               EnrollmentFlow.rotate(%{
                 head_node_id: ctx.node.head_node_id,
                 old_key: "nodekey:never-held-#{unique()}",
                 new_key: "nodekey:rotated-#{unique()}"
               })

      assert [%NodeKey{active_until: nil}] = keys(ctx.node)
    end

    test "a key on record already is an invalid row, and nothing is kept of it", ctx do
      first = ctx.callback.node_key
      open = "nodekey:rotated-#{unique()}"
      rotation = %{head_node_id: ctx.node.head_node_id, old_key: first, new_key: open}
      assert :ok = EnrollmentFlow.rotate(rotation)
      held = keys(ctx.node)

      assert {:error, %Ecto.Changeset{errors: [node_key: {_message, opts}]}} =
               EnrollmentFlow.rotate(%{rotation | old_key: open, new_key: first})

      assert opts[:constraint] == :unique
      assert keys(ctx.node) == held
    end

    test "a key on record is answered alike, and with the same queries, whosever it is", ctx do
      {:ok, %{node_id: other_id}} = EnrollmentFlow.register(callback(issued(ctx.scope)))
      other = Repo.get!(Node, other_id)
      [%NodeKey{node_key: others_first}] = keys(other)
      others_open = "nodekey:other-#{unique()}"
      first = ctx.callback.node_key
      open = "nodekey:rotated-#{unique()}"

      for {node, old_key, new_key} <- [
            {other, others_first, others_open},
            {ctx.node, first, open}
          ] do
        assert :ok =
                 EnrollmentFlow.rotate(%{
                   head_node_id: node.head_node_id,
                   old_key: old_key,
                   new_key: new_key
                 })
      end

      held = {keys(ctx.node), keys(other)}

      answers =
        for new_key <- [first, others_first, others_open] do
          {{:error, changeset}, queries} =
            queries(fn ->
              EnrollmentFlow.rotate(%{
                head_node_id: ctx.node.head_node_id,
                old_key: open,
                new_key: new_key
              })
            end)

          assert {keys(ctx.node), keys(other)} == held
          {changeset.errors, changeset.action, queries}
        end

      assert [{errors, :insert, [_ | _] = queries}] = Enum.uniq(answers)

      # It is read before any key is written: none is deleted or put back.
      assert Enum.any?(queries, &(&1 =~ ~r/^SELECT .* FROM "node_keys"/))
      refute Enum.any?(queries, &(&1 =~ ~r/^(DELETE FROM|INSERT INTO) "node_keys"/))

      # And it is the error the index itself gives.
      [mine | _] = keys(ctx.node)

      assert {:error, %Ecto.Changeset{errors: ^errors}} =
               %NodeKey{}
               |> NodeKey.changeset(%{
                 node_id: other.id,
                 node_key: mine.node_key,
                 active_from: ~U[2020-01-01 00:00:00.000000Z],
                 active_until: ~U[2020-01-02 00:00:00.000000Z]
               })
               |> Repo.insert()
    end

    # What the call answers, and the queries this process made for it.
    defp queries(fun) do
      test = self()
      handler = {__MODULE__, make_ref()}

      :telemetry.attach(
        handler,
        [:sixnet, :repo, :query],
        fn _event, _measurements, %{query: query}, _config ->
          if self() == test, do: send(test, {handler, query})
        end,
        nil
      )

      answer = fun.()
      :telemetry.detach(handler)
      {answer, drained(handler)}
    end

    defp drained(handler) do
      receive do
        {^handler, query} -> [query | drained(handler)]
      after
        0 -> []
      end
    end

    test "a head node id naming no node is refused", ctx do
      assert {:error, :unknown_node} =
               EnrollmentFlow.rotate(%{
                 head_node_id: "hn-nobody-#{unique()}",
                 old_key: ctx.callback.node_key,
                 new_key: "nodekey:rotated"
               })
    end

    test "a revoked node rotates nothing", ctx do
      # OVL-HARDEN-01 slice 3: revoking a node before its grant lands is slice
      # 3's pending-revoke door. Drain the `:overlay` queue so the node is
      # granted and the existing `granted_in/2`-gated revoke applies.
      drain_overlay()

      {:ok, _node} =
        Overlay.revoke_node(ctx.scope, ctx.node, network_of(ctx.scope), "seized")

      assert {:error, :refused} =
               EnrollmentFlow.rotate(%{
                 head_node_id: ctx.node.head_node_id,
                 old_key: ctx.callback.node_key,
                 new_key: "nodekey:rotated-#{unique()}"
               })
    end

    # A device can register with the head again, under a new node key, before it
    # has exchanged its nonce. The head reports that as a rotation.
    test "a node given a new key before its exchange still exchanges", ctx do
      nonce = "nonce-#{unique()}"

      {:ok, enrollment} =
        Overlay.mint_enrollment(ctx.scope, %{
          user_id: ctx.scope.id,
          nonce_hash: EnrollmentFlow.hash(nonce)
        })

      {:ok, enrollment} =
        Overlay.issue_enrollment(
          ctx.scope,
          enrollment,
          "pk-#{unique()}",
          DateTime.add(DateTime.utc_now(), 600, :second)
        )

      first = callback(enrollment)
      {:ok, %{node_id: node_id}} = EnrollmentFlow.register(first)
      node = Repo.get!(Node, node_id)
      second_key = "nodekey:second-#{unique()}"

      assert :ok =
               EnrollmentFlow.rotate(%{
                 head_node_id: node.head_node_id,
                 old_key: first.node_key,
                 new_key: second_key
               })

      # The enrollment is not moved by a rotation: it is still waiting for its
      # exchange, and still names the key it was registered under.
      assert %Enrollment{state: :registered, node_key: registered_key} = reload(enrollment)
      assert registered_key == first.node_key

      request = %{enrollment_id: enrollment.id, nonce: nonce}

      assert {:ok, %{node_id: ^node_id, node_credential: credential}} =
               Overlay.node_exchange(Repo.get!(Node, node_id), request)

      assert is_binary(credential)
      assert reload(enrollment).state == :exchanged
      assert [%NodeKey{}, %NodeKey{node_key: ^second_key, active_until: nil}] = keys(node)

      # Asked again, it is given what it was given.
      assert {:ok, %{node_credential: ^credential}} =
               Overlay.node_exchange(Repo.get!(Node, node_id), request)

      # The head asked again for the registration itself is answered as before.
      assert {:ok, %{node_id: ^node_id}} = EnrollmentFlow.register(first)

      # Reported as a registration and not as a rotation, the second key is
      # another node key for a pre-auth key already bound.
      before = events(enrollment)

      capture_log(fn ->
        assert {:error, :compromised} =
                 EnrollmentFlow.register(%{first | node_key: second_key})
      end)

      assert [%EnrollmentEvent{kind: "compromised"}] = events(enrollment) -- before
      assert reload(enrollment).state == :exchanged
      assert Repo.get!(Node, node_id).status == :active
    end
  end
end
