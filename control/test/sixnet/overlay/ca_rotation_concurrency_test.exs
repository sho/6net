defmodule Sixnet.Overlay.CARotationConcurrencyTest do
  @moduledoc """
  The moves between roots, on real connections rather than sandboxed ones.

  These are check-then-act, and only show their faults when two connections
  are really racing:

    * two operators staging at once must leave one staged root, not two — a
      node is told to trust at most two roots, and the count is read before
      the mint;
    * a gateway asking for a certificate at the moment issuance moves must be
      given one, under one root or the other. It asks when it starts, and a
      refusal then stops it;
    * issuance moves to the root the operator named and to no other, whatever
      another operator did while this one waited, and two moves at once are
      one move;
    * a device that is joining while issuance moves is either counted by the
      move or made after it;
    * a node that changes what it says it trusts while issuance moves has
      either done so before the move asks, or does so after it;
    * a node that names a retired root while an operator is accepting it has
      either said so before the operator's command asks, and is not accepted,
      or says so after, and takes the acceptance back.

  A sandboxed test shares one connection, so writers serialise for free and
  none of these faults can appear. This runs unsandboxed, the way
  `Sixnet.Overlay.CAConcurrencyTest` does, and deletes what it committed.
  """

  use ExUnit.Case, async: false

  require Record

  import Ecto.Query
  import SixnetWeb.ApiHelpers

  alias Ecto.Adapters.SQL.Sandbox
  alias Sixnet.Actor
  alias Sixnet.AfterCommit
  alias Sixnet.Overlay
  alias Sixnet.Overlay.CA
  alias Sixnet.Overlay.CAAcceptance
  alias Sixnet.Overlay.CAKey
  alias Sixnet.Overlay.CARotation
  alias Sixnet.Overlay.Credentials
  alias Sixnet.Overlay.EnrollmentFlow
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaim
  alias Sixnet.Overlay.TrustReport
  alias Sixnet.Repo
  alias Sixnet.Subjects.Subject
  alias Sixnet.Tenants
  alias Sixnet.Tenants.Tenant

  Record.defrecordp(
    :otp_certificate,
    :OTPCertificate,
    Record.extract(:OTPCertificate, from_lib: "public_key/include/OTP-PUB-KEY.hrl")
  )

  Record.defrecordp(
    :tbs_certificate,
    :OTPTBSCertificate,
    Record.extract(:OTPTBSCertificate, from_lib: "public_key/include/OTP-PUB-KEY.hrl")
  )

  @writers 5

  setup do
    Sixnet.Unboxed.discard_commits_on_exit()

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn -> Repo.delete_all(CAKey) end)
    end)

    :ok
  end

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)

  defp states, do: Enum.map(unboxed(fn -> CA.roots() end), & &1.state)

  # A root in use for a day, and a second staged beside it long enough ago
  # for issuance to move to it.
  defp staged! do
    unboxed(fn ->
      {:ok, first} = CA.ensure_root()
      aged(first.id, 24 * 60)
      {:ok, %{root: second}} = CARotation.stage()
      aged(second.id, 16)
      [first, second] = CA.roots()
      %{first: first, second: second}
    end)
  end

  defp aged(id, minutes) do
    {1, _rows} =
      Repo.update_all(from(k in CAKey, where: k.id == ^id),
        set: [inserted_at: DateTime.add(DateTime.utc_now(), -minutes, :minute)]
      )
  end

  # Runs `fun` in a transaction on a connection of its own and holds it open,
  # having told the test what `fun` answered, until it is told to commit.
  defp held_open(fun) do
    test = self()

    task =
      Task.async(fn ->
        unboxed(fn ->
          AfterCommit.transact(fn ->
            send(test, {:holding, self(), fun.()})

            receive do
              :commit -> {:ok, :committed}
            after
              20_000 -> {:error, :never_told_to_commit}
            end
          end)
        end)
      end)

    pid = task.pid
    assert_receive {:holding, ^pid, answer}, 10_000
    {task, answer}
  end

  defp commit(task) do
    send(task.pid, :commit)
    assert {:ok, :committed} = Task.await(task, 20_000)
  end

  # A tenant with a network and a person in it, committed, and deleted after.
  defp tenant! do
    Req.Test.set_req_test_to_shared()
    platform_head!()

    tenant =
      unboxed(fn ->
        {:ok, tenant, credential} = Tenants.create("ca-#{System.unique_integer([:positive])}")
        network = network!(credential)

        %{
          id: tenant.id,
          person: member!(credential, network),
          actor: Actor.system(:test, network_id: network)
        }
      end)

    on_exit(fn ->
      unboxed(fn ->
        nodes =
          Repo.all(from(c in NodeClaim, where: c.tenant_id == ^tenant.id, select: c.node_id))

        Repo.delete_all(from(n in Node, where: n.id in ^nodes))
        Repo.delete_all(from(n in Network, where: n.tenant_id == ^tenant.id))
        Repo.delete_all(from(s in Subject, where: s.tenant_id == ^tenant.id))
        Repo.delete_all(from(t in Tenant, where: t.id == ^tenant.id))
      end)
    end)

    tenant
  end

  # What the head's callback carries when a device joins with a key the tenant
  # was minted.
  defp joining!(tenant) do
    n = System.unique_integer([:positive])

    unboxed(fn ->
      owner = %{user_id: tenant.person, nonce_hash: Credentials.hash("nonce-#{n}")}
      {:ok, enrollment} = Overlay.mint_enrollment(tenant.actor, owner)
      until = DateTime.add(DateTime.utc_now(), 600)
      {:ok, _issued} = Overlay.issue_enrollment(tenant.actor, enrollment, "pak-#{n}", until)
    end)

    %{
      preauth_key_id: "pak-#{n}",
      node_key: "nodekey:#{n}",
      machine_key: "mkey:#{n}",
      head_node_id: "hn-#{n}"
    }
  end

  defp issue, do: CA.issue_gateway_cert(hostname: "sixnet.internal", addresses: ["fd06:6e7::1"])

  defp issuer_name(%{certificate_pem: pem}) do
    [{:Certificate, der, :not_encrypted}] = :public_key.pem_decode(pem)

    {:rdnSequence, [[{:AttributeTypeAndValue, {2, 5, 4, 3}, {_type, name}}]]} =
      der
      |> :public_key.pkix_decode_cert(:otp)
      |> otp_certificate(:tbsCertificate)
      |> tbs_certificate(:issuer)

    to_string(name)
  end

  test "concurrent stages leave one staged root, and the rest are told why" do
    {:ok, _first} = unboxed(fn -> CA.ensure_root() end)

    results =
      1..@writers
      |> Enum.map(fn _writer -> Task.async(fn -> unboxed(fn -> CA.stage() end) end) end)
      |> Task.await_many(30_000)

    assert [{:ok, staged}] = Enum.filter(results, &match?({:ok, _root}, &1))

    assert Enum.count(results, &(&1 == {:error, :rotation_in_progress})) == @writers - 1,
           "expected every other stage to be refused, got: #{inspect(results)}"

    assert Enum.map(unboxed(fn -> CA.roots() end), & &1.state) == [:issuing, :staged]
    assert staged.state == :staged
  end

  test "a certificate asked for while issuance is moving is issued, under the root it moved to" do
    {:ok, _first} = unboxed(fn -> CA.ensure_root() end)
    {:ok, second} = unboxed(fn -> CA.stage() end)
    test = self()

    # Issuance has moved in this transaction and the transaction is still
    # open: the issuing row is held, and nobody else can see the move yet.
    mover =
      Task.async(fn ->
        unboxed(fn ->
          Repo.transaction(fn ->
            {:ok, _moved} = CA.activate(second.fingerprint, :staged)
            send(test, :moved)

            receive do
              :commit -> :ok
            after
              10_000 -> Repo.rollback(:never_told_to_commit)
            end
          end)
        end)
      end)

    assert_receive :moved, 10_000

    asker = Task.async(fn -> unboxed(fn -> issue() end) end)

    # It waits on the move rather than answering from the root that is on its
    # way out.
    assert Task.yield(asker, 300) == nil

    send(mover.pid, :commit)
    assert {:ok, :ok} = Task.await(mover, 10_000)

    assert {:ok, leaf} = Task.await(asker, 10_000)
    assert issuer_name(leaf) == second.name

    assert %DateTime{} =
             Enum.find(unboxed(fn -> CA.roots() end), &(&1.id == second.id)).last_issued_at
  end

  test "a move that waited while its root was abandoned and another staged moves nothing" do
    %{second: second} = staged!()
    test = self()

    # Another operator holds the CA's lock, and is about to abandon the staged
    # root and stage a third, which no node has been told about.
    other =
      Task.async(fn ->
        unboxed(fn ->
          Repo.transaction(fn ->
            Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended('overlay:ca', 0))")
            send(test, :locked)

            receive do
              :go -> :ok
            after
              20_000 -> Repo.rollback(:never_told_to_go)
            end

            {:ok, _abandoned} = CARotation.retire(second.fingerprint)
            {:ok, %{root: third}} = CARotation.stage()
            third
          end)
        end)
      end)

    assert_receive :locked, 10_000

    # This one read a status that named the staged root, and moves to it:
    # forced, so nothing but the root's own standing can refuse it.
    move =
      Task.async(fn ->
        unboxed(fn -> CARotation.activate(second.fingerprint, force: true) end)
      end)

    assert Task.yield(move, 300) == nil, "the move did not wait for the lock"

    send(other.pid, :go)
    assert {:ok, third} = Task.await(other, 20_000)

    assert Task.await(move, 20_000) == {:error, {:root_is, :retired}}
    assert states() == [:issuing, :retired, :staged]
    assert Enum.find(unboxed(fn -> CA.roots() end), &(&1.id == third.id)).state == :staged
  end

  test "two moves to the same root at once are one move, and neither moves it back" do
    %{second: second} = staged!()
    test = self()

    moves =
      for _operator <- 1..2 do
        Task.async(fn ->
          unboxed(fn ->
            send(test, {:ready, self()})

            receive do
              :go -> CARotation.activate(second.fingerprint, force: true)
            end
          end)
        end)
      end

    for %{pid: pid} <- moves, do: assert_receive({:ready, ^pid}, 10_000)
    for %{pid: pid} <- moves, do: send(pid, :go)
    results = Task.await_many(moves, 20_000)

    assert [{:ok, %{issuing: %{id: id}}}] = Enum.filter(results, &match?({:ok, _moved}, &1))
    assert id == second.id
    assert {:error, {:root_is, :issuing}} in results
    assert states() == [:superseded, :issuing]
  end

  test "a device that joins while issuance is about to move is counted, and holds it off" do
    %{second: second} = staged!()
    callback = joining!(tenant!())

    # The head has called back, the node is made, and nothing is committed.
    {joining, {:ok, %{node_id: node_id}}} = held_open(fn -> EnrollmentFlow.register(callback) end)

    # No other node exists, so nothing else stands in the way of the move.
    move = Task.async(fn -> unboxed(fn -> CARotation.activate(second.fingerprint) end) end)

    assert Task.yield(move, 300) == nil, "issuance moved while a node was being made"

    commit(joining)

    # The node was handed its roots before it existed here and has said
    # nothing, so it is not known to hold the staged one.
    assert {:error, {:not_converged, [waiting]}} = Task.await(move, 20_000)
    assert waiting.node_id == node_id
    assert states() == [:issuing, :staged]
  end

  test "a device that joins while issuance is moving waits until it has moved" do
    %{second: second} = staged!()
    callback = joining!(tenant!())

    {moving, {:ok, _moved}} = held_open(fn -> CARotation.activate(second.fingerprint) end)

    joining = Task.async(fn -> unboxed(fn -> EnrollmentFlow.register(callback) end) end)

    assert Task.yield(joining, 300) == nil, "a node was made while issuance was moving"

    commit(moving)

    assert {:ok, %{node_id: _node_id}} = Task.await(joining, 20_000)
    assert states() == [:superseded, :issuing]
  end

  # A node that exists, committed, and what it would say of each root.
  defp joined!(roots) do
    callback = joining!(tenant!())
    {:ok, %{node_id: node_id}} = unboxed(fn -> EnrollmentFlow.register(callback) end)

    %{
      node: %Node{id: node_id},
      says: Map.new(roots, fn {name, root} -> {name, [root.fingerprint]} end)
    }
  end

  test "a node that changes what it says while issuance is moving waits until it has moved" do
    %{second: second} = roots = staged!()
    %{node: node, says: says} = joined!(roots)

    # The move has asked its question and has not committed.
    {moving, {:ok, %{stranded: [_behind]}}} =
      held_open(fn -> CARotation.activate(second.fingerprint, force: true) end)

    saying = Task.async(fn -> unboxed(fn -> TrustReport.record(node, says.second) end) end)

    assert Task.yield(saying, 300) == nil,
           "what a node says changed between the question and the move"

    commit(moving)

    assert Task.await(saying, 20_000) == :ok
    assert states() == [:superseded, :issuing]
  end

  test "a move asks after a node that was changing what it says has finished" do
    %{second: second} = roots = staged!()
    %{node: node, says: says} = joined!(roots)

    # The node's poll is taking back what it said, and has not committed.
    unboxed(fn -> TrustReport.record(node, says.second) end)
    {unsaying, :ok} = held_open(fn -> TrustReport.record(node, says.first) end)

    move =
      Task.async(fn ->
        unboxed(fn -> CARotation.activate(second.fingerprint, force: true) end)
      end)

    assert Task.yield(move, 300) == nil, "issuance moved while a node was changing what it says"

    commit(unsaying)

    # Forced, so that what the question found can be read: it found what the
    # node said last, not what it had said when the move began to wait.
    assert {:ok, %{stranded: [found]}} = Task.await(move, 20_000)
    assert found.node_id == node.id
    assert found.reported == says.first
  end

  # A node that joined while the first root was trusted, the first root
  # retired since, and the node silent: it is not known to have dropped it.
  defp retired_and_silent! do
    %{first: first, second: second} = roots = staged!()
    %{node: node} = joined!(roots)

    unboxed(fn ->
      {:ok, _moved} = CARotation.activate(second.fingerprint, force: true)
      {:ok, _leaf} = issue()
      {:ok, _retired} = CARotation.retire(first.fingerprint)
    end)

    %{node: node, retired: first, both: Enum.sort([first.fingerprint, second.fingerprint])}
  end

  # Where the node stands with the retired root, and whether an acceptance of
  # it is kept.
  defp standing(node, root) do
    unboxed(fn ->
      %{retired: [retired]} = CARotation.status()

      place =
        Enum.find_value([:trusted_by, :unknown, :accepted], fn list ->
          if Enum.any?(Map.fetch!(retired, list), &(&1.node_id == node.id)), do: list
        end)

      {place,
       Repo.exists?(
         from(a in CAAcceptance, where: a.node_id == ^node.id and a.root == ^root.fingerprint)
       )}
    end)
  end

  describe "a node names a retired root while an operator is accepting it" do
    test "its word, not yet committed when the operator asks, is waited for and refuses it" do
      %{node: node, retired: retired, both: both} = retired_and_silent!()

      # The node's poll names the retired root, and has not committed.
      {naming, :ok} = held_open(fn -> TrustReport.record(node, both) end)

      accepting =
        Task.async(fn ->
          unboxed(fn -> CARotation.accept(retired.fingerprint, node.id, "it was reimaged") end)
        end)

      assert Task.yield(accepting, 300) == nil,
             "a node was accepted while it was saying that it trusts the root"

      commit(naming)

      assert Task.await(accepting, 20_000) == {:error, {:node_is, :trusting}}
      assert standing(node, retired) == {:trusted_by, false}

      # It goes quiet. Nothing was accepted, so nothing comes back.
      unboxed(fn -> TrustReport.record(node, nil) end)
      assert standing(node, retired) == {:unknown, false}
    end

    test "its word, given after the operator asked and before the acceptance is kept, takes it back" do
      %{node: node, retired: retired, both: both} = retired_and_silent!()

      # The operator's command has asked, found the node silent, and written
      # the acceptance. It has not committed.
      {accepting, {:ok, _accepted}} =
        held_open(fn -> CARotation.accept(retired.fingerprint, node.id, "it was reimaged") end)

      naming = Task.async(fn -> unboxed(fn -> TrustReport.record(node, both) end) end)

      assert Task.yield(naming, 300) == nil,
             "a node said it trusts the root between an acceptance being decided and being kept"

      commit(accepting)

      assert Task.await(naming, 20_000) == :ok
      assert standing(node, retired) == {:trusted_by, false}

      # It goes quiet, on another connection. The acceptance does not come back.
      unboxed(fn -> TrustReport.record(node, nil) end)
      assert standing(node, retired) == {:unknown, false}
    end

    test "a poll that says nothing, racing the one that names the root, does not keep the acceptance" do
      %{node: node, retired: retired, both: both} = retired_and_silent!()

      {:ok, _accepted} =
        unboxed(fn -> CARotation.accept(retired.fingerprint, node.id, "it was reimaged") end)

      assert standing(node, retired) == {:accepted, true}

      # One poll names the root and has not committed. Another, from the same
      # node on another connection, says nothing.
      {naming, :ok} = held_open(fn -> TrustReport.record(node, both) end)
      silent = Task.async(fn -> unboxed(fn -> TrustReport.record(node, nil) end) end)
      assert Task.await(silent, 20_000) == :ok
      commit(naming)

      assert standing(node, retired) == {:trusted_by, false}

      unboxed(fn -> TrustReport.record(node, nil) end)
      assert standing(node, retired) == {:unknown, false}
    end
  end
end
