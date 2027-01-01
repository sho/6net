defmodule SixnetWeb.Api.ComputerCallsTest do
  @moduledoc """
  A client's computer joining, retired and looked for, over the control API
  alone. The computer is stood in for by the head's and the node listener's own
  calls, as a real one makes them, and the jobs are run by hand.
  """

  # Not async: these revoke nodes that have keys, which takes one lock for the
  # whole installation (see `SixnetWeb.Api.SharedDeviceTest`).
  use SixnetWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import Sixnet.OverlayFixtures, only: [grant_address_string: 1]
  import SixnetWeb.ApiHelpers

  alias Sixnet.Idempotency.Key
  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Overlay.EnrollmentEvent
  alias Sixnet.Overlay.Head.Client
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaim
  alias Sixnet.Overlay.NodeClaims
  alias Sixnet.Overlay.NodeEvent
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodePresence
  alias Sixnet.Repo
  alias SixnetWeb.OverlayRouter

  setup do
    platform!()
    credential = credential!()
    network = network!(credential)
    base = "/networks/#{network}"

    Map.merge(
      %{credential: credential, network: network, base: base},
      computer!(credential, base)
    )
  end

  defp computer!(credential, base, extra \\ %{}) do
    computer = UUIDv7.generate()
    made = Map.merge(%{kind: "computer", label: "guest", runner: "test-runner"}, extra)
    call!(credential, :put, "#{base}/subjects/#{computer}", 200, made)
    %{computer: computer, machine: machine_for!(credential, base, computer)}
  end

  defp machine_for!(credential, base, computer) do
    machine = UUIDv7.generate()
    made = %{kind: "machine", label: "guest", computer_id: computer}
    call!(credential, :put, "#{base}/subjects/#{machine}", 200, made)
    machine
  end

  defp enrollments(ctx), do: "#{ctx.base}/computers/#{ctx.computer}/enrollments"
  defp nodes(ctx), do: "#{ctx.base}/computers/#{ctx.computer}/nodes"

  defp enrol(ctx, status, extra \\ %{}, headers \\ %{}) do
    body = Map.merge(%{machine_id: ctx.machine}, extra)
    call!(ctx.credential, :post, enrollments(ctx), status, body, headers)
  end

  defp run_jobs, do: Oban.drain_queue(queue: :overlay, with_recursion: true, with_safety: false)

  # The computer does its half: registers with the head, is given an address
  # and trades its nonce.
  defp join!(%{"enrollment" => material}) do
    node = register!(material)
    run_jobs()

    grant = Repo.get_by!(NodeGrant, node_id: node.id) |> Repo.preload(:organization)
    trade = Jason.encode!(Map.take(material, ~w(enrollment_id nonce)))

    conn =
      Plug.Test.conn(:post, "/overlay/enroll/exchange", trade)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("x-overlay-peer", grant_address_string(grant))
      |> put_req_header("x-node-capver", "2")
      |> OverlayRouter.call(OverlayRouter.init([]))

    assert conn.status == 200
    "hskey-auth-" <> ordinal = material["preauth_key"]
    Map.put(node, :node_key, "nodekey:#{ordinal}")
  end

  defp states(machine),
    do: Enum.sort(for e <- Repo.all(Enrollment), e.machine_id == machine, do: e.state)

  defp status(node), do: Repo.get!(Node, node.id).status

  defp written,
    do: for(table <- [EnrollmentEvent, NodeEvent], do: Repo.aggregate(table, :count))

  describe "POST /networks/:id/computers/:computer_id/enrollments" do
    test "mints the machine's join material, marked as the computer's", ctx do
      %{computer: computer, machine: machine} = ctx

      assert %{
               "status" => "minted",
               "enrollment_id" => id,
               "enrollment" => %{
                 "enrollment_id" => id,
                 "preauth_key" => "hskey-auth-" <> _,
                 "nonce" => _,
                 "head_url" => _,
                 "gateway_addr" => "fd06:" <> _,
                 "gateway_port" => _,
                 "gateway_ca" => _,
                 "expires_at" => _
               }
             } = enrol(ctx, 201)

      assert %Enrollment{computer_id: ^computer, machine_id: ^machine, state: :issued} =
               Repo.get!(Enrollment, id)
    end

    test "keeps the node whose key the computer still holds, and writes nothing", ctx do
      %{id: id, node_key: node_key} = ctx |> enrol(201) |> join!()
      before = written()

      assert enrol(ctx, 200, %{node_key: node_key}) == %{"status" => "kept", "node_id" => id}
      assert written() == before

      # A node that is kept needs no gateway placed, nor the head.
      Req.Test.stub(Client, &send_resp(&1, 500, "{}"))
      assert %{"status" => "kept"} = enrol(ctx, 200, %{node_key: node_key})
    end

    test "replaces the node of one that holds no key, or another", ctx do
      first = ctx |> enrol(201) |> join!()
      second = ctx |> enrol(201, %{node_key: "nodekey:other", reason: "reimaged"}) |> join!()
      assert {status(first), status(second)} == {:revoked, :active}

      assert Enum.any?(
               Repo.all_by(NodeEvent, node_id: first.id),
               &(&1.kind == "revoked" and &1.payload["reason"] == "reimaged")
             )

      for body <- [%{}, %{node_key: nil}, %{node_key: ""}, %{node_key: first.node_key}] do
        assert %{"status" => "minted"} = enrol(ctx, 201, body)
      end

      assert status(second) == :revoked
      # However many times it asks, one enrolment works.
      assert Enum.count(states(ctx.machine), &(&1 == :issued)) == 1
    end

    test "an empty reason is none given", ctx do
      node = ctx |> enrol(201) |> join!()
      enrol(ctx, 201, %{reason: ""})

      assert [%{payload: %{"reason" => "replaced at the computer's join trade"}}] =
               for(e <- Repo.all_by(NodeEvent, node_id: node.id), e.kind == "revoked", do: e)
    end

    test "does not keep a node that has registered and not exchanged", ctx do
      material = enrol(ctx, 201)["enrollment"]
      "hskey-auth-" <> ordinal = material["preauth_key"]
      node = register!(material)
      run_jobs()

      assert %{"status" => "minted"} = enrol(ctx, 201, %{node_key: "nodekey:#{ordinal}"})
      assert status(node) == :revoked
    end

    # A computer can register with the head again, under a new node key, before
    # it trades. The enrolment goes on naming the key it was registered under,
    # and that is the key a kept node is known by.
    test "replaces a node that was given a new key before it traded", ctx do
      material = enrol(ctx, 201)["enrollment"]
      "hskey-auth-" <> ordinal = material["preauth_key"]
      %{head_node_id: head_node_id} = register!(material)
      held = "nodekey:second-#{ordinal}"

      assert :ok =
               Sixnet.Overlay.EnrollmentFlow.rotate(%{
                 head_node_id: head_node_id,
                 old_key: "nodekey:#{ordinal}",
                 new_key: held
               })

      # It trades as any node does.
      node = join!(%{"enrollment" => material})
      assert status(node) == :active
      assert Repo.get!(Enrollment, material["enrollment_id"]).state == :exchanged

      # The key it was registered under is the one that says kept.
      assert %{"status" => "kept"} = enrol(ctx, 200, %{node_key: "nodekey:#{ordinal}"})

      # With the key it was given since, the node is replaced.
      assert %{"status" => "minted"} = enrol(ctx, 201, %{node_key: held})
      assert status(node) == :revoked
    end

    test "under a key mints once, and a kept answer is replayed too", ctx do
      key = &%{"idempotency-key" => &1}
      body = %{machine_id: ctx.machine}
      first = call(ctx.credential, :post, enrollments(ctx), body, key.("boot-1"))
      assert %{"status" => "minted"} = minted = json_response(first, 201)
      before = written()

      again = call(ctx.credential, :post, enrollments(ctx), body, key.("boot-1"))
      assert get_resp_header(again, "idempotency-replayed") == ["true"]
      assert {again.status, again.resp_body} == {first.status, first.resp_body}
      assert written() == before

      body = Map.put(body, :node_key, join!(minted).node_key)

      for replayed <- [[], ["true"]] do
        conn = call(ctx.credential, :post, enrollments(ctx), body, key.("boot-2"))
        assert %{"status" => "kept"} = json_response(conn, 200)
        assert get_resp_header(conn, "idempotency-replayed") == replayed
      end
    end

    test "a head that refuses leaves nothing open and the key free", ctx do
      key = %{"idempotency-key" => "boot"}
      Req.Test.stub(Client, &send_resp(&1, 500, "{}"))

      for _attempt <- 1..2 do
        assert enrol(ctx, 503, %{}, key) == %{"error" => "head_unavailable"}
        refute Repo.get_by(Key, key: "boot")
      end

      assert states(ctx.machine) == [:expired, :expired]

      platform_head!()
      assert %{"status" => "minted"} = enrol(ctx, 201, %{}, key)
      assert states(ctx.machine) == [:expired, :expired, :issued]
    end

    test "is refused for what is not this computer's, or is gone", ctx do
      other = computer!(ctx.credential, ctx.base)
      plain = machine!(ctx.credential, ctx.network)
      not_found = %{"error" => "not_found"}

      for machine <- [other.machine, plain, ctx.computer, UUIDv7.generate(), "x", nil, 7],
          do: assert(enrol(ctx, 404, %{machine_id: machine}) == not_found)

      # Nor may a machine stand where the computer does.
      assert enrol(%{ctx | computer: ctx.machine}, 404) == not_found
      assert enrol(ctx, 422, %{node_key: 7}) == %{"error" => "invalid"}

      call!(ctx.credential, :delete, "#{ctx.base}/subjects/#{other.machine}", 200)
      assert enrol(Map.merge(ctx, other), 404) == not_found

      call!(ctx.credential, :delete, "#{ctx.base}/subjects/#{ctx.computer}", 200)
      assert enrol(ctx, 404) == not_found
      assert Repo.aggregate(Enrollment, :count) == platform_enrollments()
    end

    test "is refused while the network is closed, and leaves the node be", ctx do
      node = ctx |> enrol(201) |> join!()
      call!(ctx.credential, :put, "#{ctx.base}/closure", 200)
      assert enrol(ctx, 409) == %{"error" => "network_closed"}
      assert enrol(ctx, 409, %{node_key: node.node_key}) == %{"error" => "network_closed"}
      assert status(node) == :active
    end

    test "the ordinary enrolment still refuses a computer's machine", ctx do
      path = "#{ctx.base}/subjects/#{ctx.machine}/enrollments"
      assert call!(ctx.credential, :post, path, 404) == %{"error" => "not_found"}
    end
  end

  # The gateway's own, which the fixtures may make.
  defp platform_enrollments do
    platform = Sixnet.Overlay.Network.platform_id()
    Repo.all(Enrollment) |> Enum.count(&(&1.organization_id == platform))
  end

  test "without a gateway nothing is begun", %{credential: credential} do
    # A platform whose gateway has gone.
    for node <- Repo.all(Node),
        do: node |> Ecto.Changeset.change(status: :revoked) |> Repo.update!()

    network = network!(credential)
    base = "/networks/#{network}"
    ctx = Map.merge(%{credential: credential, base: base}, computer!(credential, base))
    before = written()
    assert enrol(ctx, 409) == %{"error" => "no_gateway"}
    assert written() == before
  end

  test "a Sites computer goes from nothing to its service over the control API", ctx do
    sites = computer!(ctx.credential, ctx.base, %{purpose: "site_runtime"})
    ctx = Map.merge(ctx, sites)
    path = "#{ctx.base}/site-runtime"
    assert call!(ctx.credential, :put, path, 409) == %{"error" => "starting"}

    minted = enrol(ctx, 201)
    assert call!(ctx.credential, :put, path, 409) == %{"error" => "starting"}

    %{id: node} = join!(minted)

    assert %{"id" => id, "node_id" => ^node, "kind" => "site_runtime", "state" => "approved"} =
             call!(ctx.credential, :put, path, 200)

    assert %{"id" => ^id} = call!(ctx.credential, :get, path, 200)

    assert %{"node_service_id" => ^id} =
             call!(ctx.credential, :get, "#{ctx.base}/services/#{id}/lease-request", 200)

    # And back: retired, it carries nothing.
    assert %{"revoked" => [^node]} = call!(ctx.credential, :delete, nodes(ctx), 200)
    assert call!(ctx.credential, :get, path, 409) == %{"error" => "starting"}
  end

  describe "DELETE /networks/:id/computers/:computer_id/nodes" do
    test "revokes its nodes, ends its open enrolments and keeps the subjects", ctx do
      %{computer: computer} = ctx
      %{id: id} = node = ctx |> enrol(201) |> join!()
      # A second machine of the same computer, still joining.
      waiting = machine_for!(ctx.credential, ctx.base, computer)
      material = enrol(%{ctx | machine: waiting}, 201)["enrollment"]
      bystander = machine_node!(ctx.credential, ctx.network)

      body = %{reason: "retired"}

      assert call!(ctx.credential, :delete, nodes(ctx), 200, body) ==
               %{"computer_id" => computer, "revoked" => [node.id]}

      assert status(node) == :revoked
      assert status(%{id: bystander}) == :active
      assert Repo.get!(Enrollment, material["enrollment_id"]).state == :expired

      assert Enum.any?(
               Repo.all_by(NodeEvent, node_id: node.id),
               &(&1.payload["reason"] == "retired")
             )

      for id <- [computer, ctx.machine, waiting],
          do: assert(Repo.get!(Sixnet.Subjects.Subject, id).removed_at == nil)

      # Nothing is left to do, and the computer may join again.
      assert %{"revoked" => [^id]} = call!(ctx.credential, :delete, nodes(ctx), 200)
      assert %{"status" => "minted"} = enrol(ctx, 201)
    end

    test "answers every node let go, whichever call did it, and the same again", ctx do
      %{computer: computer, network: network} = ctx
      assert %{"revoked" => []} = call!(ctx.credential, :delete, nodes(ctx), 200)

      other = machine_for!(ctx.credential, ctx.base, computer)
      # In the order they were claimed, and not by machine.
      [first, second, third] =
        for machine <- [other, ctx.machine, other],
            do: computer_node!(network, machine, computer).node.id

      call!(ctx.credential, :delete, "/nodes/#{second}", 200)

      for _ <- 1..2 do
        assert %{"revoked" => [^first, ^second, ^third]} =
                 call!(ctx.credential, :delete, nodes(ctx), 200)
      end

      # And so once the computer is removed, which lets go of the one it has now.
      last = computer_node!(network, ctx.machine, computer).node.id
      call!(ctx.credential, :delete, "#{ctx.base}/subjects/#{computer}", 200)

      for _ <- 1..2 do
        assert %{"revoked" => [^first, ^second, ^third, ^last]} =
                 call!(ctx.credential, :delete, nodes(ctx), 200)
      end
    end

    test "answers in the order the nodes were claimed, and by id those claimed at once", ctx do
      %{network: network, computer: computer} = ctx
      made = for _ <- 1..4, do: computer_node!(network, ctx.machine, computer).node.id
      assert %{"revoked" => ^made} = call!(ctx.credential, :delete, nodes(ctx), 200)

      # The ids are in the order they were made in, and now the claims are not.
      # Letting a node go writes its claim anew, so this comes after.
      [first, second, third, fourth] = made
      at = ~U[2026-01-01 00:00:00.000000Z]

      for {node, after_s} <- Enum.zip(made, [30, 20, 20, 10]) do
        NodeClaim
        |> Repo.get_by!(node_id: node)
        |> Ecto.Changeset.change(claimed_at: DateTime.add(at, after_s))
        |> Repo.update!()
      end

      assert %{"revoked" => [^fourth, ^second, ^third, ^first]} =
               call!(ctx.credential, :delete, nodes(ctx), 200)
    end

    test "answers no node of another computer, network or tenant", ctx do
      # A machine elsewhere may name this computer, and is not one of its.
      for credential <- [ctx.credential, credential!()] do
        network = network!(credential)
        machine = machine_for!(credential, "/networks/#{network}", ctx.computer)
        %{node: node} = computer_node!(network, machine, ctx.computer)
        call!(credential, :delete, "/nodes/#{node.id}", 200)
      end

      beside = site_computer!(ctx.credential, ctx.network, purpose: nil)
      call!(ctx.credential, :delete, "/nodes/#{beside.node.id}", 200)
      assert %{"revoked" => []} = call!(ctx.credential, :delete, nodes(ctx), 200)
    end

    # What one tenant's claims say of a node, and another's.
    test "answers a node that nothing gives the tenant again", ctx do
      %{network: network, computer: computer} = ctx
      material = enrol(ctx, 201)["enrollment"]
      %{id: id} = join!(%{"enrollment" => material})
      assert %{"revoked" => [^id]} = call!(ctx.credential, :delete, nodes(ctx), 200)

      let_go = fn ->
        assert NodeClaims.live(id) == []
        assert status(%{id: id}) == :revoked
        assert %{"revoked" => [^id | later]} = call!(ctx.credential, :delete, nodes(ctx), 200)
        later
      end

      # The head presents the same key and the same device again.
      "hskey-auth-" <> ordinal = material["preauth_key"]

      registration = %{
        preauth_key_id: "pak-" <> ordinal,
        node_key: "nodekey:#{ordinal}",
        machine_key: "mkey:#{ordinal}",
        head_node_id: "hn-#{ordinal}"
      }

      assert Sixnet.Overlay.EnrollmentFlow.register(registration) == {:error, :refused}
      assert let_go.() == []

      # A claim is made on it for a machine, this one or another, or a person.
      actor = Sixnet.Actor.system(:test, network_id: network)
      node = Repo.get!(Node, id)
      plain = machine!(ctx.credential, network)
      person = member!(ctx.credential, network)

      for owner <- [%{machine_id: ctx.machine}, %{machine_id: plain}, %{user_id: person}] do
        attrs = Map.put(owner, :name, "again")
        assert Sixnet.Overlay.Nodes.claim(actor, node, attrs) == {:error, :node_not_active}
        assert let_go.() == []
      end

      # It is given an address.
      place = Repo.get!(Sixnet.Overlay.Network, network)
      assert {:error, _not_active} = Sixnet.Overlay.grant_address(actor, node, place)
      assert let_go.() == []

      # The computer joins again. Its old key is refused, and with a new one the
      # same device is another node.
      %{"preauth_key" => "hskey-auth-" <> newer} = enrol(ctx, 201)["enrollment"]
      again = %{registration | preauth_key_id: "pak-" <> newer, head_node_id: "hn-" <> newer}
      assert {:error, %Ecto.Changeset{}} = Sixnet.Overlay.EnrollmentFlow.register(again)
      again = %{again | node_key: "nodekey:" <> newer}
      assert {:ok, %{node_id: another}} = Sixnet.Overlay.EnrollmentFlow.register(again)
      assert another != id
      assert let_go(computer, Repo.get!(Sixnet.Overlay.Network, network).tenant_id) == [id]
      assert let_go.() == [another]
    end

    test "answers by the tenant's own claims, and never a node it has, whatever was before",
         ctx do
      %{network: network, computer: computer} = ctx
      tenant = Repo.get!(Sixnet.Overlay.Network, network).tenant_id
      %{node: node} = computer_node!(network, ctx.machine, computer)
      stranger = credential!()
      abroad = network!(stranger)
      their_machine = machine!(stranger, abroad)
      their_tenant = Repo.get!(Sixnet.Overlay.Network, abroad).tenant_id

      claim!(node, their_tenant, their_machine)
      assert let_go(computer, tenant) == []

      # Theirs ended is not ours let go.
      end_claims!(node, their_tenant)
      for id <- [tenant, their_tenant], do: assert(let_go(computer, id) == [])

      # Ours ended is, whatever they have.
      end_claims!(node, tenant)
      claim!(node, their_tenant, their_machine)
      assert let_go(computer, tenant) == [node.id]
      assert let_go(computer, their_tenant) == []

      # Until the tenant has it again, by this machine or by another of its.
      for machine <- [ctx.machine, machine!(ctx.credential, network)] do
        claim!(node, tenant, machine)
        assert let_go(computer, tenant) == []
        end_claims!(node, tenant)
        assert let_go(computer, tenant) == [node.id]
      end
    end

    defp let_go(computer, tenant) do
      Sixnet.Subjects.Subject
      |> Repo.get!(computer)
      |> Sixnet.Subjects.machines_of()
      |> NodeClaims.let_go(tenant)
    end

    defp claim!(node, tenant, machine) do
      Repo.insert!(%NodeClaim{
        id: UUIDv7.generate(),
        node_id: node.id,
        tenant_id: tenant,
        machine_id: machine,
        name: "guest",
        claimed_at: DateTime.utc_now(:microsecond)
      })
    end

    defp end_claims!(node, tenant) do
      from(c in NodeClaim,
        where: c.node_id == ^node.id and c.tenant_id == ^tenant and is_nil(c.ended_at)
      )
      |> Repo.update_all(set: [ended_at: DateTime.utc_now(:microsecond)])
    end

    test "works on a removed computer and in a closed network", ctx do
      node = ctx |> enrol(201) |> join!()
      # Marked and no more: removing either lets its nodes go.
      for id <- [ctx.computer, ctx.machine], do: mark_removed!(id)
      call!(ctx.credential, :put, "#{ctx.base}/closure", 200)
      assert status(node) == :active

      assert %{"revoked" => [id]} = call!(ctx.credential, :delete, nodes(ctx), 200)
      assert id == node.id
      assert status(node) == :revoked
    end

    test "under a key is done once", ctx do
      node = ctx |> enrol(201) |> join!()
      key = %{"idempotency-key" => "retire"}
      first = call(ctx.credential, :delete, nodes(ctx), %{}, key)
      assert json_response(first, 200)["revoked"] == [node.id]
      again = call(ctx.credential, :delete, nodes(ctx), %{}, key)
      assert get_resp_header(again, "idempotency-replayed") == ["true"]
      assert again.resp_body == first.resp_body
    end

    test "finds only a computer", ctx do
      # One that a machine names, and that there is not, among them.
      absent = UUIDv7.generate()
      machine = machine_for!(ctx.credential, ctx.base, absent)
      computer_node!(ctx.network, machine, absent)

      for id <- [ctx.machine, absent, "x"] do
        assert %{"error" => "not_found"} =
                 call!(ctx.credential, :delete, nodes(%{ctx | computer: id}), 404)
      end
    end
  end

  describe "GET /networks/:id/subjects/:subject_id/presence" do
    defp presence(ctx, subject, since \\ nil, status \\ 200) do
      query = if since, do: "?" <> URI.encode_query(since: since), else: ""
      call!(ctx.credential, :get, "#{ctx.base}/subjects/#{subject}/presence#{query}", status)
    end

    defp seen!(node, at) do
      Repo.insert!(%NodePresence{node_id: node.id, last_seen_at: at},
        on_conflict: {:replace, [:last_seen_at]},
        conflict_target: :node_id
      )
    end

    test "says when a machine's, or its computer's, live node was heard from", ctx do
      unseen = %{"seen_since" => false, "last_seen_at" => nil}
      for id <- [ctx.machine, ctx.computer], do: assert(presence(ctx, id) == unseen)

      before = DateTime.utc_now()
      node = ctx |> enrol(201) |> join!()
      joined = DateTime.utc_now()

      # It has joined and sent no heartbeat yet.
      for id <- [ctx.machine, ctx.computer] do
        assert presence(ctx, id) == %{"seen_since" => true, "last_seen_at" => nil}
        assert %{"seen_since" => true} = presence(ctx, id, DateTime.to_iso8601(before))
        assert %{"seen_since" => false} = presence(ctx, id, DateTime.to_iso8601(joined))
      end

      heard = DateTime.add(joined, 60)
      seen!(node, heard)
      wanted = DateTime.to_iso8601(heard)

      for id <- [ctx.machine, ctx.computer] do
        assert %{"seen_since" => true, "last_seen_at" => ^wanted} =
                 presence(ctx, id, DateTime.to_iso8601(joined))

        assert %{"seen_since" => false, "last_seen_at" => ^wanted} = presence(ctx, id, wanted)
      end

      # A whole second, and another offset, are times too.
      second = joined |> DateTime.truncate(:second) |> DateTime.to_iso8601()
      assert %{"seen_since" => true} = presence(ctx, ctx.machine, second)
      assert %{"seen_since" => false} = presence(ctx, ctx.machine, "2999-01-01T00:00:00+07:00")

      # What it had is nobody's once the node is gone.
      call!(ctx.credential, :delete, nodes(ctx), 200)
      for id <- [ctx.machine, ctx.computer], do: assert(presence(ctx, id) == unseen)
    end

    test "refuses what is no time", ctx do
      for since <- ["yesterday", "", "2026-12-20", "1766188800"],
          do: assert(presence(ctx, ctx.machine, since, 422) == %{"error" => "invalid"})

      path = "#{ctx.base}/subjects/#{ctx.machine}/presence?since[]=x"
      assert call!(ctx.credential, :get, path, 422) == %{"error" => "invalid"}
    end
  end

  # `computer_id` is no reference, so another tenant may name this computer on a
  # machine of its own.
  test "another tenant's machine that names the computer is not its", ctx do
    stranger = credential!()
    network = network!(stranger)
    machine = machine_for!(stranger, "/networks/#{network}", ctx.computer)
    node = computer_node!(network, machine, ctx.computer).node
    seen!(node, DateTime.utc_now())

    assert presence(ctx, ctx.computer) == %{"seen_since" => false, "last_seen_at" => nil}
    assert %{"revoked" => []} = call!(ctx.credential, :delete, nodes(ctx), 200)
    assert status(node) == :active
    assert enrol(%{ctx | machine: machine}, 404) == %{"error" => "not_found"}

    # Nor does naming it give the stranger a way to it.
    for {verb, path} <- [
          {:post, "computers/#{ctx.computer}/enrollments"},
          {:delete, "computers/#{ctx.computer}/nodes"},
          {:get, "subjects/#{ctx.computer}/presence"}
        ],
        in_network <- [ctx.network, network] do
      body = %{machine_id: machine}

      assert %{"error" => "not_found"} =
               call!(stranger, verb, "/networks/#{in_network}/#{path}", 404, body)
    end
  end
end
