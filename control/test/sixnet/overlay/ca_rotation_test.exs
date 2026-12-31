defmodule Sixnet.Overlay.CARotationTest do
  @moduledoc """
  Replacing the internal CA's root while nodes go on reaching the gateway.

  The claim under test is the one the procedure in `README.md` rests on: at
  every step, the certificate the gateway could be presenting verifies against
  what every node that has polled verifies with. So each step here is checked
  three ways — what the rows say, what a node's client holds, and a real TLS
  handshake between a listener holding a leaf this CA signed and a client
  trusting exactly the certificates in that node's pool.

  A node "polls" the way the connector does: it names the revision it holds
  and the roots in its pool, is given the document if there is a newer one,
  puts that document's roots in its pool, and names those next time. A node
  that is switched off simply does not, and a client from before clients said
  what they trust says nothing and keeps the pool it started with.
  """

  # Writes the application env, and locks the CA's table in one test.
  use Sixnet.DataCase, async: false
  use Oban.Testing, repo: Sixnet.Repo

  import Ecto.Query
  import ExUnit.CaptureIO
  import Plug.Conn
  import Plug.Test
  import Sixnet.AccountsFixtures
  import Sixnet.ActorHelpers
  import Sixnet.OverlayFixtures

  require Record

  alias Sixnet.Ledger
  alias Sixnet.Overlay
  alias Sixnet.Overlay.CA
  alias Sixnet.Overlay.CAAcceptance
  alias Sixnet.Overlay.CAKey
  alias Sixnet.Overlay.CARotation
  alias Sixnet.Overlay.ConfigFloor
  alias Sixnet.Overlay.Ingress
  alias Sixnet.Overlay.InternalToken
  alias Sixnet.Overlay.NodeClaim
  alias Sixnet.Overlay.NodeConfigRevision
  alias Sixnet.Overlay.Nodes
  alias Sixnet.Overlay.ReconcileWorker
  alias Sixnet.Overlay.Renders
  alias Sixnet.Overlay.Render.Store
  alias Sixnet.Overlay.RenderWorker
  alias Sixnet.Overlay.TrustReport
  alias Sixnet.Release
  alias SixnetWeb.OverlayRouter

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

  Record.defrecordp(
    :extension,
    :Extension,
    Record.extract(:Extension, from_lib: "public_key/include/OTP-PUB-KEY.hrl")
  )

  @hostname "sixnet.internal"
  @address "fd06:6e7::1"

  setup do
    login_origin = Application.get_env(:sixnet, :login_origin)
    Application.put_env(:sixnet, :login_origin, "https://login.example")

    on_exit(fn ->
      if login_origin,
        do: Application.put_env(:sixnet, :login_origin, login_origin),
        else: Application.delete_env(:sixnet, :login_origin)
    end)

    stub_head!()

    scope = overlay_scope_fixture()
    gateway = gateway_fixture(scope)
    {laptop, _grant} = user_node_fixture(scope)
    {server, _grant} = machine_node_fixture(scope)
    nodes = [gateway.node, laptop, server]
    fleet = [laptop, server]

    # The root has been there a while. A root is older than whatever is staged
    # beside it, which is what orders the two in a bundle.
    {:ok, %{id: id}} = CA.ensure_root()
    aged(id, 24 * 60)
    [first] = CA.roots()

    Enum.each(nodes, &render/1)
    Enum.each(fleet, &joined(&1, first.certificate_pem))
    Enum.each(fleet, &poll/1)
    Repo.delete_all(Oban.Job)

    %{
      scope: scope,
      gateway: gateway.node,
      gateway_grant: gateway.grant,
      laptop: laptop,
      server: server,
      nodes: nodes,
      fleet: fleet,
      first: first
    }
  end

  # ── What a node and a gateway do ──────────────────────────────────────────

  defp render(node), do: perform_job(RenderWorker, %{"node_id" => node.id})

  defp queued,
    do: all_enqueued(worker: RenderWorker) |> Enum.map(& &1.args["node_id"]) |> Enum.sort()

  defp run_queued do
    for job <- all_enqueued(worker: RenderWorker), do: perform_job(RenderWorker, job.args)
    Repo.delete_all(Oban.Job)
  end

  # A node's client: the certificates in the pool it verifies the gateway with,
  # the revision it has applied, and the revision it installed that pool from.
  # It joins holding what it was handed, which is from no document.
  defp joined(node, pem),
    do: Process.put({:client, node.id}, %{pool: pem, revision: nil, from: nil})

  defp client(node), do: Process.get({:client, node.id})

  # The certificates the node verifies the gateway with.
  defp trusted(node), do: client(node).pool

  # The node's client is started again on `pem`, which is from no document.
  # It keeps the revision it had applied, unless it is told it has none.
  defp restarted(node, pem), do: restarted(node, pem, client(node).revision)

  defp restarted(node, pem, revision),
    do: Process.put({:client, node.id}, %{pool: pem, revision: revision, from: nil})

  defp newest(node) do
    Repo.one(
      from(r in NodeConfigRevision,
        where: r.node_id == ^node.id,
        order_by: [desc: r.revision],
        limit: 1
      )
    )
  end

  # A document is written for the node, one past its newest, that it has not
  # been handed: the same one again, or `rendered`.
  defp rendered_again(node, rendered \\ nil) do
    %{revision: revision, renderer_version: version, rendered: same} = newest(node)

    Repo.insert!(%NodeConfigRevision{
      node_id: node.id,
      revision: revision + 1,
      renderer_version: version,
      rendered: Map.put(rendered || same, "revision", revision + 1)
    })
  end

  # Later than any document written so far.
  defp soon, do: DateTime.add(DateTime.utc_now(), 60, :second)

  # What a client says it trusts: the SHA-256 of each certificate in its pool.
  defp fingerprints(pem) do
    pem
    |> ders()
    |> Enum.map(&Base.encode16(:crypto.hash(:sha256, &1), case: :lower))
    |> Enum.sort()
    |> Enum.join(",")
  end

  # One turn of the config loop of a client that takes on what it is given,
  # and a second if the first brought a document: it names the revision it
  # holds, the roots in its pool and the document they are from, puts the
  # document's roots in its pool, and says so.
  defp poll(node) do
    case hears(node) do
      :unchanged ->
        :unchanged

      document ->
        :unchanged = hears(node)
        document
    end
  end

  # The first half of that turn alone: the client says what it has, takes on
  # what it is answered with, and is gone before it can say that it did.
  defp hears(node) do
    %{pool: pool, revision: revision, from: from} = client(node)

    case Overlay.await_node_config(node, revision, 0, fingerprints(pool), from && "#{from}") do
      {:ok, %{"revision" => revision, "gateway" => %{"ca_pem" => pem}} = document} ->
        Process.put({:client, node.id}, %{pool: pem, revision: revision, from: revision})
        document

      :unchanged ->
        :unchanged
    end
  end

  # The same turn by a client from before clients said what they trust, in a
  # mode that keeps the pool it started with: it takes the document, names its
  # revision from then on, and verifies with what it had.
  defp poll_keeping_its_pool(node) do
    %{revision: revision} = held = client(node)

    case Overlay.await_node_config(node, revision, 0) do
      {:ok, %{"revision" => revision} = document} ->
        Process.put({:client, node.id}, %{held | revision: revision})
        :unchanged = Overlay.await_node_config(node, revision, 0)
        document

      :unchanged ->
        :unchanged
    end
  end

  # Makes a root `minutes` old. Issuance is not moved to a root staged in the
  # last quarter of an hour, and a test cannot wait that long.
  defp aged(%{id: id}, minutes), do: aged(id, minutes)

  defp aged(id, minutes) when is_binary(id) do
    {1, _rows} =
      Repo.update_all(from(k in CAKey, where: k.id == ^id),
        set: [inserted_at: DateTime.add(DateTime.utc_now(), -minutes, :minute)]
      )

    :ok
  end

  # A staged root every node of the fleet holds, staged long enough ago.
  defp staged_and_held(ctx) do
    {:ok, %{root: second}} = CARotation.stage()
    aged(second, 16)
    run_queued()
    Enum.each(ctx.fleet, &poll/1)
    second
  end

  defp newest_revision(node) do
    Repo.one(from(r in NodeConfigRevision, where: r.node_id == ^node.id, select: max(r.revision)))
  end

  # What the gateway does when it starts and when it renews: it asks.
  defp issue do
    {:ok, leaf} = CA.issue_gateway_cert(hostname: @hostname, addresses: [@address])
    leaf
  end

  defp ders(pem),
    do: for({:Certificate, der, :not_encrypted} <- :public_key.pem_decode(pem), do: der)

  defp decode(pem), do: pem |> ders() |> hd() |> :public_key.pkix_decode_cert(:otp)

  defp common_name({:rdnSequence, names}) do
    [{:AttributeTypeAndValue, {2, 5, 4, 3}, {_type, name}}] = List.flatten(names)
    to_string(name)
  end

  defp issuer_name(%{certificate_pem: pem}),
    do:
      pem
      |> decode()
      |> otp_certificate(:tbsCertificate)
      |> tbs_certificate(:issuer)
      |> common_name()

  defp authority_key_id(%{certificate_pem: pem}) do
    tbs_certificate(extensions: extensions) = pem |> decode() |> otp_certificate(:tbsCertificate)

    {:AuthorityKeyIdentifier, key_id, _issuer, _serial} =
      extensions
      |> Enum.find(&(extension(&1, :extnID) == {2, 5, 29, 35}))
      |> extension(:extnValue)

    Base.encode16(key_id, case: :lower)
  end

  # A listener holding `leaf` and its key, and a client that trusts `trust_pem`
  # and nothing else and checks the name it dialled — the way a node verifies
  # the gateway. `:ok` when the handshake completes and bytes cross it.
  defp handshake(leaf, trust_pem) do
    [key_entry] = :public_key.pem_decode(leaf.private_key_pem)
    key = :public_key.pem_entry_decode(key_entry)

    {:ok, listener} =
      :ssl.listen(0,
        binary: true,
        active: false,
        reuseaddr: true,
        cert: hd(ders(leaf.certificate_pem)),
        key: {:ECPrivateKey, :public_key.der_encode(:ECPrivateKey, key)}
      )

    {:ok, {_address, port}} = :ssl.sockname(listener)

    server =
      Task.async(fn ->
        with {:ok, socket} <- :ssl.transport_accept(listener, 5_000),
             {:ok, handshaken} <- :ssl.handshake(socket, 5_000) do
          :ssl.send(handshaken, "over the overlay")
        end
      end)

    result =
      case :ssl.connect(
             ~c"127.0.0.1",
             port,
             [
               binary: true,
               active: false,
               verify: :verify_peer,
               cacerts: ders(trust_pem),
               server_name_indication: String.to_charlist(@hostname),
               customize_hostname_check: [
                 match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
               ]
             ],
             5_000
           ) do
        {:ok, client} ->
          received = :ssl.recv(client, 0, 5_000)
          :ssl.close(client)
          if received == {:ok, "over the overlay"}, do: :ok, else: {:error, received}

        {:error, reason} ->
          {:error, reason}
      end

    Task.await(server)
    :ssl.close(listener)
    result
  end

  defp states, do: Enum.map(CA.roots(), & &1.state)

  defp behind(root_state) do
    %{live: live} = CARotation.status()
    %{behind: behind} = Enum.find(live, &(&1.root.state == root_state))
    Map.new(behind, &{&1.node_id, &1.reason})
  end

  defp still_trusting(root) do
    %{retired: retired} = CARotation.status()
    %{trusted_by: nodes} = Enum.find(retired, &(&1.root.id == root.id))
    Map.new(nodes, &{&1.node_id, &1.reason})
  end

  # Where each node stands with a retired root: the ones that still trust it,
  # the ones that do not say, and the ones an operator accepted.
  defp retirement(root) do
    %{retired: retired} = CARotation.status()
    found = Enum.find(retired, &(&1.root.id == root.id))

    %{
      trusting: Map.new(found.trusted_by, &{&1.node_id, &1.reason}),
      unknown: Enum.map(found.unknown, & &1.node_id),
      accepted: Map.new(found.accepted, &{&1.node_id, &1.reason})
    }
  end

  # A rotation as far as the retirement, with the server on a client from
  # before clients said what they trust: it was handed both roots, holds both,
  # and says nothing. Every render has run and both nodes have polled.
  defp retired_with_a_silent_server(ctx) do
    second = staged_and_held(ctx)
    {:ok, _moved} = CARotation.activate(second.fingerprint)
    issue()

    :unchanged = poll_keeping_its_pool(ctx.server)
    {:ok, _retired} = CARotation.retire(ctx.first.fingerprint)
    run_queued()
    poll(ctx.laptop)
    poll_keeping_its_pool(ctx.server)

    second
  end

  # ── The whole sequence ────────────────────────────────────────────────────

  test "a root is replaced, and at every step each node's trust covers the gateway", ctx do
    %{laptop: laptop, server: server, nodes: nodes, fleet: fleet, first: first} = ctx

    # Before: one root, every node verifies with exactly its certificate, and
    # the gateway is serving a leaf it signed.
    assert states() == [:issuing]
    assert Enum.all?(fleet, &(trusted(&1) == first.certificate_pem))
    served = issue()
    assert served.ca_pem == first.certificate_pem
    assert handshake(served, trusted(laptop)) == :ok

    # ── Stage: a second root is trusted and signs nothing ──
    assert {:ok, %{root: second, queued: 3}} = CARotation.stage()
    assert states() == [:issuing, :staged]
    assert second.name != first.name
    assert queued() == nodes |> Enum.map(& &1.id) |> Enum.sort()

    bundle = CA.trust_pem()
    assert ders(bundle) == ders(first.certificate_pem) ++ ders(second.certificate_pem)
    assert bundle == first.certificate_pem <> second.certificate_pem

    # Nothing has been rendered, so no node holds it, and issuance will not move.
    assert {:error, {:not_converged, waiting}} = CARotation.activate(second.fingerprint)
    assert Enum.map(waiting, & &1.reason) == [:not_rendered, :not_rendered]
    assert states() == [:issuing, :staged]

    # Rendered, and still not held: a document on the shelf is not a root in a
    # node's pool.
    run_queued()
    assert {:error, {:not_converged, waiting}} = CARotation.activate(second.fingerprint)
    assert Enum.map(waiting, & &1.reason) == [:not_installed, :not_installed]

    # The laptop polls. The server is switched off.
    assert %{"gateway" => %{"ca_pem" => ^bundle}} = poll(laptop)
    assert trusted(laptop) == bundle
    assert trusted(server) == first.certificate_pem

    assert {:error, {:not_converged, [stranded]}} = CARotation.activate(second.fingerprint)
    assert stranded.node_id == server.id
    assert stranded.reason == :not_installed
    assert stranded.reported == [first.fingerprint]
    assert behind(:staged) == %{server.id => :not_installed}
    assert behind(:issuing) == %{}

    # A gateway that restarts or renews now is still given a leaf the first
    # root signed: staging moved nothing. Every node accepts it, whichever
    # roots it holds.
    during_stage = issue()
    assert issuer_name(during_stage) == first.name
    assert during_stage.ca_pem == bundle
    assert handshake(during_stage, trusted(laptop)) == :ok
    assert handshake(during_stage, trusted(server)) == :ok

    # ── Activate: the server comes back, and issuance moves ──
    assert %{"gateway" => %{"ca_pem" => ^bundle}} = poll(server)
    revisions = Enum.map(nodes, &newest_revision/1)

    # Every node holds it, and it was staged a moment ago: a device may still
    # be joining with material that carries the first root alone.
    assert {:error, {:staged_recently, %DateTime{}}} = CARotation.activate(second.fingerprint)
    aged(second, 16)

    assert {:ok, %{issuing: issuing, superseded: superseded, stranded: []}} =
             CARotation.activate(second.fingerprint)

    assert issuing.id == second.id
    assert superseded.id == first.id
    assert states() == [:superseded, :issuing]

    # Moving issuance changes no document and owes no render.
    assert queued() == []
    assert CA.trust_pem() == bundle
    assert Enum.map(nodes, &newest_revision/1) == revisions

    # The gateway has not restarted. It goes on serving the leaf it had, which
    # the superseded root signed, and every node still accepts it.
    assert Enum.all?(fleet, &(handshake(during_stage, trusted(&1)) == :ok))

    # The first root cannot be retired while that is the leaf being served.
    assert CARotation.retire(first.fingerprint) == {:error, :gateway_not_reissued}
    assert states() == [:superseded, :issuing]

    # The gateway restarts, or reaches two thirds of its leaf's life, and asks.
    reissued = issue()
    assert issuer_name(reissued) == second.name
    assert authority_key_id(reissued) == second.key_id
    assert reissued.ca_pem == bundle
    assert Enum.all?(fleet, &(handshake(reissued, trusted(&1)) == :ok))

    # And it verifies against the second root alone, which is what an operator
    # checks before retiring the first.
    assert handshake(reissued, second.certificate_pem) == :ok
    assert {:error, _unknown_ca} = handshake(during_stage, second.certificate_pem)

    # ── Retire: the first root leaves every document, and its key is gone ──
    assert {:ok, %{root: retired, queued: 3}} = CARotation.retire(first.fingerprint)
    assert retired.id == first.id
    assert retired.state == :retired
    assert %DateTime{} = retired.retired_at
    assert states() == [:retired, :issuing]

    assert Repo.all(
             from(k in "overlay_ca_keys",
               where: k.state == "retired",
               select: k.encrypted_private_key
             )
           ) ==
             [nil]

    assert CA.trust_pem() == second.certificate_pem

    # It is not finished: every node still trusts the retired root, and says so.
    assert still_trusting(first) == %{laptop.id => :reports_it, server.id => :reports_it}

    # A node that has not polled since holds both and still reaches the gateway.
    assert trusted(server) == bundle
    assert handshake(reissued, trusted(server)) == :ok

    run_queued()
    poll(laptop)
    assert still_trusting(first) == %{server.id => :reports_it}

    poll(server)
    assert still_trusting(first) == %{}
    assert Enum.all?(fleet, &(trusted(&1) == second.certificate_pem))
    assert Enum.all?(fleet, &(handshake(reissued, trusted(&1)) == :ok))

    # And a leaf the retired root signed is now refused by all of them.
    assert {:error, _unknown_ca} = handshake(during_stage, trusted(laptop))

    # What a later gateway is given is under the root that remains, alone.
    after_retire = issue()
    assert issuer_name(after_retire) == second.name
    assert after_retire.ca_pem == second.certificate_pem
    assert behind(:issuing) == %{}
  end

  # ── The gate, and forcing it ──────────────────────────────────────────────

  # The setting is the transaction's, and a test is one, so it is still there to
  # be read.
  test "the database does not compile the read of how the nodes stand" do
    Repo.query!("SET LOCAL jit = on")
    assert %{nodes: _nodes} = CARotation.status()
    assert %Postgrex.Result{rows: [["off"]]} = Repo.query!("SHOW jit")
  end

  describe "activate/2" do
    test "forced, moves issuance and names the nodes it left behind", ctx do
      {:ok, %{root: second}} = CARotation.stage()
      run_queued()
      poll(ctx.laptop)

      assert {:ok, %{issuing: issuing, stranded: [stranded], unredeemed_until: until}} =
               CARotation.activate(second.fingerprint, force: true)

      assert issuing.id == second.id
      assert stranded.node_id == ctx.server.id

      # Staged a moment ago, so material made before it can still be redeemed.
      assert DateTime.after?(until, DateTime.utc_now())

      # The server holds only the first root, and the gateway's next leaf is
      # one it cannot verify: it has to join again.
      leaf = issue()
      assert {:error, _unknown_ca} = handshake(leaf, trusted(ctx.server))
      assert handshake(leaf, trusted(ctx.laptop)) == :ok
      assert behind(:issuing) == %{ctx.server.id => :not_installed}
    end

    test "does not count a node that took the document and kept the pool it had", ctx do
      {:ok, %{root: second}} = CARotation.stage()
      aged(second, 16)
      run_queued()
      poll(ctx.laptop)

      # The server's client is from before clients said what they trust. It is
      # given the document that carries the second root, and names that
      # revision ever after.
      bundle = CA.trust_pem()
      assert %{"gateway" => %{"ca_pem" => ^bundle}} = poll_keeping_its_pool(ctx.server)
      assert client(ctx.server).revision == newest_revision(ctx.server)

      assert {:error, {:not_converged, [waiting]}} = CARotation.activate(second.fingerprint)
      assert waiting.node_id == ctx.server.id
      assert waiting.reason == :not_reported
      assert states() == [:issuing, :staged]

      # Rightly: it cannot verify a leaf the second root signed.
      {:ok, _forced} = CARotation.activate(second.fingerprint, force: true)
      assert {:error, _unknown_ca} = handshake(issue(), trusted(ctx.server))
    end

    test "a revision a node names says nothing, whenever that revision appears", ctx do
      # The server asks after a revision that does not exist yet.
      next = newest_revision(ctx.server) + 1
      assert {:ok, _current} = Overlay.await_node_config(ctx.server, next, 0)

      {:ok, %{root: second}} = CARotation.stage()
      aged(second, 16)
      run_queued()
      poll(ctx.laptop)

      # Now it exists, and carries the second root. The server has not polled.
      assert newest_revision(ctx.server) == next

      assert {:error, {:not_converged, [waiting]}} = CARotation.activate(second.fingerprint)
      assert waiting.node_id == ctx.server.id
      assert states() == [:issuing, :staged]
    end

    test "a node's word is its last poll's: one that goes quiet has unsaid it", ctx do
      second = staged_and_held(ctx)
      assert behind(:staged) == %{}

      # The server is put back on a client that says nothing.
      :unchanged = Overlay.await_node_config(ctx.server, client(ctx.server).revision, 0)

      assert behind(:staged) == %{ctx.server.id => :not_reported}
      assert {:error, {:not_converged, [_server]}} = CARotation.activate(second.fingerprint)
    end

    test "a document from past a raised floor is waited for as any other is", ctx do
      second = staged_and_held(ctx)
      assert behind(:staged) == %{}

      {:ok, {:raised, floor}} = ConfigFloor.raise_to_clock(Repo)
      Enum.each(ctx.fleet, &poll/1)
      assert behind(:staged) == %{}
      %{renderer_version: version, rendered: rendered} = newest(ctx.server)

      {:ok, %{revision: revision}} =
        Repo.transact(fn ->
          Store.lock!(Repo)
          next = Store.next_config(Repo, ctx.server.id)
          Store.put_config(Repo, ctx.server.id, version, Map.put(rendered, "revision", next))
        end)

      assert revision > floor

      # It was handed nothing from past the floor yet, so its word is about a
      # document from before it.
      assert Map.keys(behind(:staged)) == [ctx.server.id]
      assert {:error, {:not_converged, [_server]}} = CARotation.activate(second.fingerprint)

      assert %{"revision" => ^revision} = poll(ctx.server)
      assert behind(:staged) == %{}
      assert {:ok, _activated} = CARotation.activate(second.fingerprint)
    end

    test "after a floor is raised no node holds a root until it has said so again", ctx do
      second = staged_and_held(ctx)
      assert behind(:staged) == %{}

      {:ok, {:raised, _floor}} = ConfigFloor.raise_to_clock(Repo)
      waited_for = Map.new(ctx.fleet, &{&1.id, :not_confirmed})
      assert behind(:staged) == waited_for
      assert behind(:issuing) == waited_for
      assert {:error, {:not_converged, _fleet}} = CARotation.activate(second.fingerprint)

      # No document was rendered since: each is asked, and says what it said.
      assert poll(ctx.server) == :unchanged
      assert behind(:staged) == Map.delete(waited_for, ctx.server.id)
      Enum.each(ctx.fleet, &poll/1)
      assert behind(:staged) == %{}
      assert {:ok, _activated} = CARotation.activate(second.fingerprint)
    end

    test "after a floor is raised no node has dropped a root until it has said so again", ctx do
      second = staged_and_held(ctx)
      {:ok, _moved} = CARotation.activate(second.fingerprint)
      issue()
      {:ok, _retired} = CARotation.retire(ctx.first.fingerprint)
      run_queued()

      # The laptop drops the root, and the server says that it still has it.
      poll(ctx.laptop)
      hears(ctx.server)
      still = %{ctx.server.id => :reports_it}
      assert %{trusting: ^still, unknown: []} = retirement(ctx.first)

      {:ok, {:raised, _floor}} = ConfigFloor.raise_to_clock(Repo)
      laptop = ctx.laptop.id
      assert %{trusting: ^still, unknown: [^laptop]} = retirement(ctx.first)

      Enum.each(ctx.fleet, &poll/1)
      assert %{trusting: none, unknown: []} = retirement(ctx.first)
      assert none == %{}
    end

    test "moves to the root it is told to, and to no other", ctx do
      second = staged_and_held(ctx)

      # The operator's status is stale: the root they copied was abandoned and
      # another staged in its place, which no node holds yet.
      {:ok, _abandoned} = CARotation.retire(second.fingerprint)
      {:ok, %{root: third}} = CARotation.stage()

      assert CARotation.activate(second.fingerprint) == {:error, {:root_is, :retired}}

      assert CARotation.activate(second.fingerprint, force: true) ==
               {:error, {:root_is, :retired}}

      assert states() == [:issuing, :retired, :staged]

      assert CARotation.activate(ctx.first.fingerprint) == {:error, {:root_is, :issuing}}
      assert CARotation.activate(String.duplicate("0", 64)) == {:error, :unknown_root}
      assert {:error, {:not_converged, _fleet}} = CARotation.activate(third.fingerprint)
      assert states() == [:issuing, :retired, :staged]
    end

    test "a second run finds it done, and moves nothing back", ctx do
      second = staged_and_held(ctx)

      assert {:ok, _moved} = CARotation.activate(second.fingerprint)
      assert CARotation.activate(second.fingerprint) == {:error, {:root_is, :issuing}}
      assert CARotation.activate(ctx.first.fingerprint) == {:error, {:root_is, :superseded}}
      assert states() == [:superseded, :issuing]
    end

    test "takes one option, `force: true`, and refuses whatever else it is given", ctx do
      {:ok, %{root: second}} = CARotation.stage()

      for options <- [
            [force: "false"],
            [force: "true"],
            [force: false],
            [force: nil],
            [force: 1],
            [force: true, also: true],
            [forced: true],
            [:force],
            %{force: true},
            "force",
            true
          ] do
        assert CARotation.activate(second.fingerprint, options) ==
                 {:error, {:invalid_options, options}}

        assert CARotation.reverse(ctx.first.fingerprint, options) ==
                 {:error, {:invalid_options, options}}

        assert_raise RuntimeError, ~r/only option is force: true.*Nothing was changed/s, fn ->
          Release.ca_activate(second.fingerprint, options)
        end
      end

      assert states() == [:issuing, :staged]
    end

    test "with one live root there is nothing to move to", ctx do
      assert CARotation.activate(ctx.first.fingerprint) == {:error, {:root_is, :issuing}}
      assert CARotation.reverse(ctx.first.fingerprint) == {:error, {:root_is, :issuing}}
      assert CA.activate(ctx.first.fingerprint, :staged) == {:error, {:root_is, :issuing}}
    end

    test "refuses a root that is past its expiry, forced or not" do
      {:ok, %{root: second}} = CARotation.stage()

      Repo.update_all(from(k in CAKey, where: k.id == ^second.id),
        set: [not_after: DateTime.add(DateTime.utc_now(), -1, :day)]
      )

      assert CARotation.activate(second.fingerprint, force: true) == {:error, :expired}
      assert states() == [:issuing, :staged]
    end

    test "counts a node with no document, and not a revoked one or the gateway", ctx do
      {gone, _grant} = user_node_fixture(ctx.scope)
      {:ok, _revoked} = Nodes.revoke(ctx.scope, gone, "gone")

      machine = machine_fixture(%{organization: network_of(ctx.scope)})

      {:ok, placeless} =
        Overlay.enroll_node(ctx.scope, %{
          name: "placeless",
          machine_id: machine.id,
          head_node_id: "hn-placeless-#{System.unique_integer([:positive])}"
        })

      render(placeless)

      second = staged_and_held(ctx)

      # It names both roots: it joined on material made since the stage.
      TrustReport.record(placeless, TrustReport.parse(fingerprints(CA.trust_pem())))

      # The gateway's node polls as the gateway does, saying nothing: it
      # reaches this service beside the overlay and verifies with no root.
      assert %{nodes: 3} = CARotation.status()

      assert {:error, {:not_converged, [only]}} = CARotation.activate(second.fingerprint)
      assert only.node_id == placeless.id
      assert only.reason == :no_document
      assert only.render == :ungranted
      assert second.fingerprint in only.reported
    end

    test "does not count a node that names the root while its newest document lacks it", ctx do
      {:ok, %{root: second}} = CARotation.stage()
      aged(second, 16)

      # The laptop is rendered and polls. The server's render is still owed,
      # and its client has started again on material that carries both roots.
      render(ctx.gateway)
      render(ctx.laptop)
      Repo.delete_all(Oban.Job)
      poll(ctx.laptop)

      restarted(ctx.server, CA.trust_pem())
      assert poll(ctx.server) == :unchanged

      # It names the root. The document it would install next does not carry
      # it, and a client installs what its document carries.
      assert {:error, {:not_converged, [only]}} = CARotation.activate(second.fingerprint)
      assert only.node_id == ctx.server.id
      assert only.reason == :not_rendered
      assert second.fingerprint in only.reported
      assert states() == [:issuing, :staged]

      render(ctx.server)
      poll(ctx.server)

      assert {:ok, %{stranded: []}} = CARotation.activate(second.fingerprint)
    end
  end

  describe "what a node says is about the document it had" do
    # The reviewer's interleaving. A client that started again holding both
    # roots says so, is answered with a document from before the second was
    # staged, and is gone. Then the render it was owed lands. Its word names
    # the root and its newest document carries it, and it holds one root.
    test "a node answered with a document that takes the root away does not hold it", ctx do
      {:ok, %{root: second}} = CARotation.stage()
      aged(second, 16)

      render(ctx.gateway)
      render(ctx.laptop)
      Repo.delete_all(Oban.Job)
      poll(ctx.laptop)

      # The server starts again on material that carries both roots, with no
      # state: it asks for its whole document, and says what it starts with.
      restarted(ctx.server, CA.trust_pem(), nil)
      assert %{"gateway" => %{"ca_pem" => handed}} = hears(ctx.server)
      refute handed =~ second.certificate_pem
      refute trusted(ctx.server) =~ second.certificate_pem

      # The render it was owed lands, and it does not come back for it.
      render(ctx.server)
      assert newest(ctx.server).rendered["gateway"]["ca_pem"] =~ second.certificate_pem
      assert second.fingerprint in Repo.get_by!(TrustReport, node_id: ctx.server.id).roots

      assert {:error, {:not_converged, [only]}} = CARotation.activate(second.fingerprint)
      assert only.node_id == ctx.server.id
      assert only.reason == :not_confirmed
      assert only.spoken_revision == nil
      assert states() == [:issuing, :staged]

      # It comes back, is handed both, and says so of that document.
      poll(ctx.server)
      assert trusted(ctx.server) =~ second.certificate_pem
      assert {:ok, %{stranded: []}} = CARotation.activate(second.fingerprint)
    end

    test "a node that names the root of a document that does not carry it does not hold it",
         ctx do
      {:ok, %{root: second}} = CARotation.stage()
      aged(second, 16)
      before = newest(ctx.server).revision
      run_queued()
      poll(ctx.laptop)

      # The server names both, and says they are from the document it had
      # before the second root was staged.
      both = fingerprints(CA.trust_pem())

      assert {:ok, _document} =
               Overlay.await_node_config(ctx.server, before, 0, both, "#{before}")

      assert {:error, {:not_converged, [only]}} = CARotation.activate(second.fingerprint)
      assert %{reason: :not_confirmed, spoken_revision: ^before} = only
    end

    test "a document a node names before it exists is not one its word is about", ctx do
      next = newest(ctx.server).revision + 1
      both = fn pem -> fingerprints(ctx.first.certificate_pem <> pem) end

      {:ok, %{root: second}} = CARotation.stage()
      aged(second, 16)

      # The server names both roots, of a revision that has not been rendered.
      assert {:ok, _document} =
               Overlay.await_node_config(
                 ctx.server,
                 nil,
                 0,
                 both.(second.certificate_pem),
                 "#{next}"
               )

      assert Repo.get_by!(TrustReport, node_id: ctx.server.id).revision == nil

      # Now it is rendered, and carries the root. The server has not polled.
      run_queued()
      poll(ctx.laptop)
      assert newest(ctx.server).revision == next

      assert {:error, {:not_converged, [only]}} = CARotation.activate(second.fingerprint)
      assert %{reason: :not_confirmed, spoken_revision: nil} = only

      # A revision that is not a number from zero up is no revision.
      for unread <- ["-1", "1.5", "one", "", "1 ", "9999999999999999999"] do
        assert TrustReport.parse_from(unread) == nil
      end

      assert TrustReport.parse_from("0") == 0
    end

    # The reviewer's other interleaving. A node says what it trusts, is handed
    # a second root, and is gone; the second root is abandoned. What it last
    # said does not name the root, and it trusts it.
    test "a node handed a root after it last spoke is not known to have dropped it", ctx do
      {:ok, %{root: second}} = CARotation.stage()
      run_queued()
      poll(ctx.laptop)

      before = client(ctx.server).from
      assert %{"gateway" => %{"ca_pem" => handed}} = hears(ctx.server)
      assert handed =~ second.certificate_pem

      {:ok, _abandoned} = CARotation.retire(second.fingerprint)
      run_queued()
      poll(ctx.laptop)

      # Its newest document is without the root and so is its last word, which
      # was about the document before the one that carried it.
      refute newest(ctx.server).rendered["gateway"]["ca_pem"] =~ second.certificate_pem
      refute second.fingerprint in Repo.get_by!(TrustReport, node_id: ctx.server.id).roots
      assert trusted(ctx.server) =~ second.certificate_pem

      %{retired: [%{unknown: [unknown]} = retired]} = CARotation.status()
      assert retired.trusted_by == []
      assert %{reason: :handed_since, spoken_revision: ^before} = unknown
      assert unknown.node_id == ctx.server.id

      # It comes back and takes the document on.
      poll(ctx.server)
      refute trusted(ctx.server) =~ second.certificate_pem
      assert retirement(second) == %{trusting: %{}, unknown: [], accepted: %{}}
    end

    # A document that carried the root was rendered and never reached the
    # node: the answer was lost, or the node was away. It names only documents
    # it was sent, so it is not known until it speaks of one from after.
    test "a node never handed the document that carried the root is done once it has one since",
         ctx do
      {:ok, %{root: second}} = CARotation.stage()
      run_queued()
      poll(ctx.laptop)
      before = client(ctx.server).from
      assert newest(ctx.server).revision == before + 1

      {:ok, _abandoned} = CARotation.retire(second.fingerprint)
      run_queued()
      poll(ctx.laptop)
      assert newest(ctx.server).revision == before + 2

      %{retired: [%{unknown: [unknown]}]} = CARotation.status()
      assert %{reason: :handed_since, spoken_revision: ^before} = unknown

      # It is answered with its newest document, and never sees the one between.
      assert %{"revision" => handed} = poll(ctx.server)
      assert handed == before + 2
      refute trusted(ctx.server) =~ second.certificate_pem
      assert Repo.get_by!(TrustReport, node_id: ctx.server.id).revision == handed
      assert retirement(second) == %{trusting: %{}, unknown: [], accepted: %{}}
    end

    test "a node never rendered a document with the root is done on any document it has",
         _ctx do
      {:ok, %{root: second}} = CARotation.stage()
      Repo.delete_all(Oban.Job)
      {:ok, _abandoned} = CARotation.retire(second.fingerprint)
      Repo.delete_all(Oban.Job)

      # Nothing was rendered while the root was staged, so no node has a
      # document from after it either: there is nothing new to write.
      assert retirement(second) == %{trusting: %{}, unknown: [], accepted: %{}}
    end

    test "a client that does not say which document its roots are from settles nothing", ctx do
      retired_with_a_silent_server(ctx)
      %{revision: revision, pool: _both} = client(ctx.server)
      second = Enum.find(CA.roots(), &(&1.state == :issuing))

      # The client as it first shipped: what it trusts, and of no document.
      :unchanged =
        Overlay.await_node_config(ctx.server, revision, 0, fingerprints(second.certificate_pem))

      %{retired: [%{unknown: [unknown]}]} = CARotation.status()
      assert %{reason: :no_document_named, spoken_revision: nil} = unknown

      assert %{ctx.server.id => :not_confirmed} == behind(:issuing)
    end

    # A superseded document is kept thirty days. A node away for longer, whose
    # document changed meanwhile, has spoken of a document that is gone.
    test "a word about a document that is no longer kept settles nothing", ctx do
      second = staged_and_held(ctx)
      {:ok, _moved} = CARotation.activate(second.fingerprint)
      issue()
      {:ok, _retired} = CARotation.retire(ctx.first.fingerprint)
      run_queued()
      Enum.each(ctx.fleet, &poll/1)

      assert retirement(ctx.first) == %{trusting: %{}, unknown: [], accepted: %{}}
      assert behind(:issuing) == %{}

      # The server is rendered a document again and does not come for it, and
      # the one it spoke of is pruned.
      spoken = client(ctx.server).from
      rendered_again(ctx.server)
      {:ok, %{node_config_revisions: pruned}} = Store.prune_revisions(Repo, soon())
      assert pruned > 0
      refute Repo.get_by(NodeConfigRevision, node_id: ctx.server.id, revision: spoken)

      %{retired: [%{unknown: [unknown]} = retired]} = CARotation.status()
      assert retired.trusted_by == []
      assert %{reason: :not_kept, spoken_revision: ^spoken} = unknown
      assert unknown.node_id == ctx.server.id
      assert behind(:issuing) == %{ctx.server.id => :not_kept}

      poll(ctx.server)
      assert retirement(ctx.first) == %{trusting: %{}, unknown: [], accepted: %{}}
      assert behind(:issuing) == %{}
    end

    # The same, with the document a node spoke of still there and one since
    # gone: the one that handed it the root.
    test "a document missing since the one a node spoke of settles nothing", ctx do
      {:ok, %{root: second}} = CARotation.stage()
      run_queued()
      poll(ctx.laptop)

      before = client(ctx.server).from
      assert %{"revision" => carrying, "gateway" => %{"ca_pem" => handed}} = hears(ctx.server)
      assert handed =~ second.certificate_pem

      {:ok, _abandoned} = CARotation.retire(second.fingerprint)
      run_queued()
      poll(ctx.laptop)

      {1, _rows} =
        Repo.delete_all(
          from(r in NodeConfigRevision,
            where: r.node_id == ^ctx.server.id and r.revision == ^carrying
          )
        )

      assert Repo.get_by(NodeConfigRevision, node_id: ctx.server.id, revision: before)
      assert trusted(ctx.server) =~ second.certificate_pem

      %{retired: [%{unknown: [unknown]}]} = CARotation.status()
      assert %{reason: :not_kept, spoken_revision: ^before} = unknown
    end

    test "a node that names the root does not hold it past a document since that lacks it",
         ctx do
      second = staged_and_held(ctx)
      assert behind(:staged) == %{}

      # A document from before the root was staged is written after the one
      # the server spoke of, and a newer one carries the root again.
      spoken = client(ctx.server).from

      without =
        put_in(newest(ctx.server).rendered, ["gateway", "ca_pem"], ctx.first.certificate_pem)

      rendered_again(ctx.server, without)

      rendered_again(
        ctx.server,
        Repo.get_by!(NodeConfigRevision, node_id: ctx.server.id, revision: spoken).rendered
      )

      assert newest(ctx.server).rendered["gateway"]["ca_pem"] =~ second.certificate_pem
      assert {:error, {:not_converged, [only]}} = CARotation.activate(second.fingerprint)
      assert %{reason: :not_confirmed, spoken_revision: ^spoken} = only
      assert only.node_id == ctx.server.id
    end
  end

  describe "reverse/2" do
    test "moves issuance back, for as long as neither root is retired", ctx do
      second = staged_and_held(ctx)
      first = ctx.first

      assert {:ok, %{issuing: %{id: id}}} = CARotation.activate(second.fingerprint)
      assert id == second.id
      under_second = issue()

      assert {:ok, %{issuing: back, superseded: set_aside, stranded: []}} =
               CARotation.reverse(first.fingerprint)

      assert back.id == first.id
      assert set_aside.id == second.id
      assert states() == [:issuing, :superseded]

      # The gateway may be serving a leaf the second root signed, so that root
      # stays until the first has signed one since issuance came back to it.
      assert CARotation.retire(second.fingerprint) == {:error, :gateway_not_reissued}
      under_first = issue()
      assert issuer_name(under_first) == back.name
      assert handshake(under_second, trusted(ctx.laptop)) == :ok
      assert handshake(under_first, trusted(ctx.laptop)) == :ok

      assert {:ok, %{root: %{id: retired}}} = CARotation.retire(second.fingerprint)
      assert retired == second.id
      assert CA.trust_pem() == first.certificate_pem
    end

    test "is not how issuance first moves, and asks what activate asks", ctx do
      {:ok, %{root: second}} = CARotation.stage()

      assert CARotation.reverse(second.fingerprint, force: true) == {:error, {:root_is, :staged}}
      assert states() == [:issuing, :staged]

      {:ok, _forced} = CARotation.activate(second.fingerprint, force: true)

      # A node whose client verifies with the second root alone, and says so.
      {newcomer, _grant} = user_node_fixture(ctx.scope)
      render(newcomer)
      assert {:ok, _document} = Overlay.await_node_config(newcomer, nil, 0, second.fingerprint)

      assert {:error, {:not_converged, [waiting]}} = CARotation.reverse(ctx.first.fingerprint)
      assert waiting.node_id == newcomer.id
      assert states() == [:superseded, :issuing]
    end
  end

  # ── Staging and retiring ──────────────────────────────────────────────────

  describe "stage/0" do
    test "is refused while two roots are live, and queues nothing" do
      {:ok, _staged} = CARotation.stage()
      Repo.delete_all(Oban.Job)

      assert CARotation.stage() == {:error, :rotation_in_progress}
      assert queued() == []
      assert states() == [:issuing, :staged]
    end

    test "a node that joins meanwhile is handed both roots", ctx do
      {:ok, %{root: second}} = CARotation.stage()

      assert Overlay.gateway_ca_pem() == ctx.first.certificate_pem <> second.certificate_pem
    end

    test "gives each root a name of its own, which is the issuer on its leaves", ctx do
      {:ok, %{root: second}} = CARotation.stage()
      [first, _second] = CA.roots()

      assert second.name == "Sixnet Overlay Root CA " <> binary_part(second.key_id, 0, 8)
      assert first.name == "Sixnet Overlay Root CA " <> binary_part(first.key_id, 0, 8)
      assert first.id == ctx.first.id
      assert issuer_name(issue()) == first.name
    end

    test "names each root by the SHA-256 of its certificate", ctx do
      {:ok, %{root: second}} = CARotation.stage()

      assert ctx.first.fingerprint == fingerprints(ctx.first.certificate_pem)
      assert second.fingerprint == fingerprints(second.certificate_pem)
      assert second.fingerprint =~ ~r/\A[0-9a-f]{64}\z/
    end

    test "nothing it answers carries a key" do
      {:ok, staged} = CARotation.stage()

      refute inspect({staged, CA.roots(), CARotation.status()}, limit: :infinity) =~ "PRIVATE KEY"
      refute Enum.any?(CA.roots(), &Map.has_key?(&1, :encrypted_private_key))
    end
  end

  describe "retire/1" do
    test "before activate, abandons the staged root and leaves trust as it was", ctx do
      second = staged_and_held(ctx)

      assert {:ok, %{root: retired, queued: 3}} = CARotation.retire(second.fingerprint)
      assert retired.id == second.id
      assert states() == [:issuing, :retired]
      assert CA.trust_pem() == ctx.first.certificate_pem

      run_queued()
      Enum.each(ctx.fleet, &poll/1)
      assert Enum.all?(ctx.fleet, &(trusted(&1) == ctx.first.certificate_pem))
      assert still_trusting(second) == %{}

      # And another rotation can begin.
      assert {:ok, _third} = CARotation.stage()
      assert states() == [:issuing, :retired, :staged]
    end

    test "retires the root it is told to, and never the one that issues", ctx do
      second = staged_and_held(ctx)

      assert CARotation.retire(ctx.first.fingerprint) == {:error, {:root_is, :issuing}}
      assert CARotation.retire(String.duplicate("f", 64)) == {:error, :unknown_root}
      assert queued() == []
      assert states() == [:issuing, :staged]

      {:ok, _moved} = CARotation.activate(second.fingerprint)
      assert CARotation.retire(second.fingerprint) == {:error, {:root_is, :issuing}}

      issue()
      {:ok, _retired} = CARotation.retire(ctx.first.fingerprint)
      Repo.delete_all(Oban.Job)

      assert CARotation.retire(ctx.first.fingerprint) == {:error, {:root_is, :retired}}
      assert queued() == []
    end

    test "a root from before `last_issued_at` existed is still the one the gateway serves", ctx do
      # After the migration the root that has issued all along has no
      # `last_issued_at`. That is not a root that never signed anything.
      assert [%{state: :issuing, last_issued_at: nil}] = CA.roots()

      second = staged_and_held(ctx)
      {:ok, _moved} = CARotation.activate(second.fingerprint)

      assert CARotation.retire(ctx.first.fingerprint) == {:error, :gateway_not_reissued}
      assert states() == [:superseded, :issuing]
    end

    test "a root issuance was moved to and straight back from waits for the gateway too", ctx do
      second = staged_and_held(ctx)
      {:ok, _moved} = CARotation.activate(second.fingerprint)
      {:ok, _back} = CARotation.reverse(ctx.first.fingerprint)

      # Nothing was asked for in between, but nothing here can know that the
      # gateway did not restart in that moment.
      assert CARotation.retire(second.fingerprint) == {:error, :gateway_not_reissued}
      issue()
      assert {:ok, %{root: %{id: retired}}} = CARotation.retire(second.fingerprint)
      assert retired == second.id
    end

    test "shows a node still told to trust the root when its render was lost", ctx do
      second = staged_and_held(ctx)
      {:ok, _moved} = CARotation.activate(second.fingerprint)
      issue()

      # The server's client says nothing, so all there is to go on is what it
      # was last rendered.
      :unchanged = poll_keeping_its_pool(ctx.server)

      {:ok, _retired} = CARotation.retire(ctx.first.fingerprint)
      Repo.delete_all(Oban.Job)

      assert retirement(ctx.first) == %{
               trusting: %{ctx.laptop.id => :reports_it, ctx.server.id => :rendered_with_it},
               unknown: [],
               accepted: %{}
             }

      {:ok, %{queued: 3}} = CARotation.rerender()
      run_queued()
      poll(ctx.laptop)

      assert retirement(ctx.first).trusting == %{}
    end

    test "a node that says nothing is not known to have dropped it, though its render succeeded",
         ctx do
      retired_with_a_silent_server(ctx)

      # The server took a document without the root, and verifies with the
      # pool it started with. Nothing it sent says which.
      assert trusted(ctx.server) =~ ctx.first.certificate_pem

      newest =
        Repo.one(
          from(r in NodeConfigRevision,
            where: r.node_id == ^ctx.server.id,
            order_by: [desc: r.revision],
            limit: 1
          )
        )

      refute newest.rendered["gateway"]["ca_pem"] =~ ctx.first.certificate_pem
      assert client(ctx.server).revision == newest.revision

      assert retirement(ctx.first) == %{trusting: %{}, unknown: [ctx.server.id], accepted: %{}}
    end

    test "a node that joined after the last material carrying the root is asked only if it names it",
         ctx do
      second = retired_with_a_silent_server(ctx)

      retired_ago = fn minutes ->
        Repo.update_all(from(k in CAKey, where: k.id == ^ctx.first.id),
          set: [retired_at: DateTime.add(DateTime.utc_now(), -minutes, :minute)]
        )
      end

      {late, _grant} = user_node_fixture(ctx.scope)
      render(late)

      # Ten minutes after: material made before the retirement could still
      # have been redeemed, so it may have been handed the root.
      retired_ago.(10)
      assert retirement(ctx.first).unknown == Enum.sort([ctx.server.id, late.id])

      # Sixteen: it could not.
      retired_ago.(16)
      assert retirement(ctx.first).unknown == []

      assert {:error, :unknown_node} =
               CARotation.accept(ctx.first.fingerprint, late.id, "joined later")

      # But it was enrolled with a certificate file kept from before, which
      # carries the root, and it says so. That counts whenever it joined.
      joined(late, ctx.first.certificate_pem <> second.certificate_pem)
      late_revision = newest(late).revision

      assert {:ok, _document} =
               Overlay.await_node_config(late, nil, 0, fingerprints(trusted(late)))

      assert retirement(ctx.first).trusting == %{late.id => :reports_it}

      # Until it takes its document on, which has never carried the root.
      :unchanged =
        Overlay.await_node_config(
          late,
          late_revision,
          0,
          fingerprints(second.certificate_pem),
          "#{late_revision}"
        )

      assert retirement(ctx.first) == %{trusting: %{}, unknown: [], accepted: %{}}
    end
  end

  describe "accept/3" do
    test "settles a node that says nothing, by name and with a reason", ctx do
      retired_with_a_silent_server(ctx)
      root = ctx.first.fingerprint

      assert {:error, :reason_required} = CARotation.accept(root, ctx.server.id, " \n ")
      assert retirement(ctx.first).unknown == [ctx.server.id]

      assert {:ok, accepted} = CARotation.accept(root, ctx.server.id, " reimaged on Tuesday ")
      assert accepted.node_id == ctx.server.id
      assert accepted.reason == "reimaged on Tuesday"

      assert retirement(ctx.first) == %{
               trusting: %{},
               unknown: [],
               accepted: %{ctx.server.id => "reimaged on Tuesday"}
             }

      # Given again, the reason is replaced.
      assert {:ok, _again} = CARotation.accept(root, ctx.server.id, "decommissioned")
      assert retirement(ctx.first).accepted == %{ctx.server.id => "decommissioned"}
    end

    test "settles silence and nothing else: what a node says is what counts", ctx do
      second = retired_with_a_silent_server(ctx)
      root = ctx.first.fingerprint
      revision = client(ctx.server).revision

      # The laptop says it does not trust the root. There is nothing to accept.
      assert {:error, {:node_is, :done}} = CARotation.accept(root, ctx.laptop.id, "why not")

      {:ok, _accepted} = CARotation.accept(root, ctx.server.id, "reimaged on Tuesday")

      # The server's client is replaced with one that says what it trusts, and
      # it still holds both.
      both = fingerprints(ctx.first.certificate_pem <> second.certificate_pem)
      :unchanged = Overlay.await_node_config(ctx.server, revision, 0, both)

      assert retirement(ctx.first) == %{
               trusting: %{ctx.server.id => :reports_it},
               unknown: [],
               accepted: %{}
             }

      assert {:error, {:node_is, :trusting}} = CARotation.accept(root, ctx.server.id, "again")

      # Naming the root took the acceptance back, for good: the client going
      # quiet again does not bring it back.
      :unchanged = Overlay.await_node_config(ctx.server, revision, 0)

      assert retirement(ctx.first) == %{trusting: %{}, unknown: [ctx.server.id], accepted: %{}}
      assert Repo.aggregate(CAAcceptance, :count) == 0

      # And once it has dropped the root, it is done on its own word, about
      # the document it has.
      alone = fingerprints(second.certificate_pem)
      :unchanged = Overlay.await_node_config(ctx.server, revision, 0, alone, "#{revision}")

      assert retirement(ctx.first) == %{trusting: %{}, unknown: [], accepted: %{}}
    end

    test "settles a node whose word is about no document, until it names the root", ctx do
      second = retired_with_a_silent_server(ctx)
      root = ctx.first.fingerprint
      revision = client(ctx.server).revision
      alone = fingerprints(second.certificate_pem)

      :unchanged = Overlay.await_node_config(ctx.server, revision, 0, alone)
      assert retirement(ctx.first).unknown == [ctx.server.id]

      {:ok, _accepted} = CARotation.accept(root, ctx.server.id, "says so, of no document")
      assert retirement(ctx.first).accepted == %{ctx.server.id => "says so, of no document"}

      # Saying the same again changes nothing.
      :unchanged = Overlay.await_node_config(ctx.server, revision, 0, alone)
      assert retirement(ctx.first).accepted == %{ctx.server.id => "says so, of no document"}
    end

    test "is for a retired root, and a node that is asked about it", ctx do
      second = retired_with_a_silent_server(ctx)

      assert {:error, {:root_is, :issuing}} =
               CARotation.accept(second.fingerprint, ctx.server.id, "reason")

      assert {:error, :unknown_root} =
               CARotation.accept(String.duplicate("0", 64), ctx.server.id, "reason")

      # The gateway's own node verifies nothing with these roots.
      assert {:error, :unknown_node} =
               CARotation.accept(ctx.first.fingerprint, ctx.gateway.id, "reason")

      assert {:error, :unknown_node} =
               CARotation.accept(ctx.first.fingerprint, Ecto.UUID.generate(), "reason")

      {:ok, _revoked} = Nodes.revoke(ctx.scope, ctx.server, "gone")
      assert retirement(ctx.first).unknown == []
    end
  end

  describe "a render that was queued and came to nothing" do
    # Displaced by a job whose transaction rolled back, or discarded after
    # five failures: either way no job is left, and no ledger moved.
    test "is found by the reconciler after a root is staged, and shows until then", ctx do
      everyone = ctx.nodes |> Enum.map(& &1.id) |> Enum.sort()
      assert Renders.stale_node_ids(slack_seconds: 0) == []

      {:ok, %{queued: 3}} = CARotation.stage()
      Repo.delete_all(Oban.Job)

      assert behind(:staged) == %{
               ctx.laptop.id => :not_rendered,
               ctx.server.id => :not_rendered
             }

      assert Enum.sort(Renders.stale_node_ids(slack_seconds: 0)) == everyone

      assert :ok = perform_job(ReconcileWorker, %{})
      assert queued() == everyone

      run_queued()
      assert Renders.stale_node_ids(slack_seconds: 0) == []

      assert behind(:staged) == %{
               ctx.laptop.id => :not_installed,
               ctx.server.id => :not_installed
             }
    end

    test "is found by the reconciler after a root is retired", ctx do
      second = staged_and_held(ctx)
      {:ok, _moved} = CARotation.activate(second.fingerprint)
      issue()
      assert Renders.stale_node_ids(slack_seconds: 0) == []

      {:ok, %{queued: 3}} = CARotation.retire(ctx.first.fingerprint)
      Repo.delete_all(Oban.Job)

      everyone = ctx.nodes |> Enum.map(& &1.id) |> Enum.sort()
      assert Enum.sort(Renders.stale_node_ids(slack_seconds: 0)) == everyone

      assert :ok = perform_job(ReconcileWorker, %{})
      assert queued() == everyone

      run_queued()
      Enum.each(ctx.fleet, &poll/1)

      assert Renders.stale_node_ids(slack_seconds: 0) == []
      assert retirement(ctx.first) == %{trusting: %{}, unknown: [], accepted: %{}}
    end
  end

  describe "a pass of the reconciler with room for fewer nodes than look owed" do
    # Staging a root moves every node's document, and for five minutes after
    # its render a node still looks owed one. A node whose render was lost
    # must not wait behind those.
    test "takes the node whose render was lost before the ones just rendered", ctx do
      [first, second, lost] = Enum.sort_by(ctx.nodes, & &1.id)

      {:ok, %{queued: 3}} = CARotation.stage()
      Repo.delete_all(Oban.Job)
      render(first)
      render(second)
      Repo.delete_all(Oban.Job)

      everyone = Enum.map([first, second, lost], & &1.id)
      assert Renders.stale_node_ids(slack_seconds: 300) == [lost.id, first.id, second.id]
      assert Enum.sort(Renders.stale_node_ids(slack_seconds: 300)) == everyone

      assert Renders.stale_node_ids(slack_seconds: 300, limit: 2) == [lost.id, first.id]
      assert Renders.stale_node_ids(slack_seconds: 300, limit: 1) == [lost.id]
      assert Renders.stale_node_ids(slack_seconds: 0) == [lost.id]
    end
  end

  describe "rerender/0" do
    test "queues every active node, and writes nothing for one that is current", ctx do
      revisions = Enum.map(ctx.nodes, &newest_revision/1)

      assert CARotation.rerender() == {:ok, %{queued: 3}}
      run_queued()

      assert Enum.map(ctx.nodes, &newest_revision/1) == revisions
    end
  end

  # ── What crosses to the gateway and the connector ─────────────────────────

  # The certificate endpoint's answer, as the bytes the gateway reads.
  defp answer(address) do
    conn =
      conn(:post, "/internal/gateway/cert", Jason.encode!(%{addresses: [address]}))
      |> put_req_header("content-type", "application/json")
      |> put_req_header("authorization", "Bearer " <> InternalToken.mint())
      |> OverlayRouter.call(OverlayRouter.init([]))

    assert conn.status == 200
    conn.resp_body
  end

  test "at each step the gateway is handed the roots a node is told to trust", ctx do
    configured = Application.get_env(:sixnet, Ingress, [])
    on_exit(fn -> Application.put_env(:sixnet, Ingress, configured) end)
    Application.put_env(:sixnet, Ingress, Keyword.put(configured, :ingress_secret, "a secret"))

    address = grant_address_string(ctx.gateway_grant)

    # What the gateway reads and what a node that has polled holds, taken at
    # the same moment, with what that node then says it trusts.
    # `client/cmd/6net-gateway/rotation_test.go` replays these through the
    # gateway and the connector.
    step = fn name ->
      certificate = answer(address)
      trust = trusted(ctx.laptop)
      assert Jason.decode!(certificate)["ca_pem"] == trust
      %{step: name, trust: trust, says: fingerprints(trust), certificate: certificate}
    end

    one = step.("one root")

    second = staged_and_held(ctx)
    staged = step.("staged")

    {:ok, _moved} = CARotation.activate(second.fingerprint)
    activated = step.("activated")

    {:ok, _retired} = CARotation.retire(ctx.first.fingerprint)
    run_queued()
    Enum.each(ctx.fleet, &poll/1)
    retired = step.("retired")

    assert Enum.map([one, staged, activated, retired], &length(ders(&1.trust))) == [1, 2, 2, 1]
    assert staged.trust == activated.trust
    assert one.trust <> retired.trust == staged.trust
    assert one.says == ctx.first.fingerprint
    assert retired.says == second.fingerprint
    assert staged.says == Enum.join(Enum.sort([ctx.first.fingerprint, second.fingerprint]), ",")

    # Another installation: a root this one has never had.
    Repo.delete_all(CAKey)
    foreign = answer(address)
    refute Jason.decode!(foreign)["ca_pem"] in [one.trust, retired.trust]

    case System.get_env("SIXNET_CA_ROTATION_FIXTURE") do
      nil ->
        :ok

      path ->
        File.write!(
          path,
          Jason.encode!(%{
            address: address,
            steps: [one, staged, activated, retired],
            foreign: foreign
          })
        )
    end
  end

  # ── Not a ledger ──────────────────────────────────────────────────────────

  test "a rebuild of every ledger leaves the roots, and what nodes said, as they were", ctx do
    second = staged_and_held(ctx)
    {:ok, _moved} = CARotation.activate(second.fingerprint)
    issue()

    roots = Repo.all(from(k in "overlay_ca_keys", order_by: k.id, select: map(k, ^raw_columns())))
    reports = Repo.all(from(r in TrustReport, order_by: r.node_id))
    assert length(reports) == 2
    bundle = CA.trust_pem()

    tables = for {_key, _owner, spec} <- Ledger.Registry.all(), do: Ledger.Spec.table(spec)
    refute "overlay_ca_keys" in tables
    refute "node_trust_reports" in tables

    organization = network_of(ctx.scope)

    for key <- Ledger.Registry.keys() do
      Ledger.Rebuild.run(ledger: key, org: organization.id, puts: fn _line -> :ok end)
    end

    assert Repo.all(from(k in "overlay_ca_keys", order_by: k.id, select: map(k, ^raw_columns()))) ==
             roots

    assert Repo.all(from(r in TrustReport, order_by: r.node_id)) == reports
    assert CA.trust_pem() == bundle
    assert states() == [:superseded, :issuing]

    # And what the rebuild leaves stale is rendered with the same roots.
    Enum.each(ctx.nodes, &render/1)
    Enum.each(ctx.fleet, &poll/1)
    assert Enum.all?(ctx.fleet, &(trusted(&1) == bundle))
  end

  defp raw_columns do
    ~w(id label state certificate_pem encrypted_private_key not_before not_after
       activated_at last_issued_at retired_at inserted_at updated_at)a
  end

  # ── The operator's commands ───────────────────────────────────────────────

  describe "the operator's commands" do
    test "walk the rotation, and say at each step what a person needs to know", ctx do
      first = ctx.first
      printed = capture_io(fn -> Release.ca_status() end)

      assert printed =~ ~s|issuing     "#{first.name}"  sha256 #{first.fingerprint}|
      assert printed =~ "active nodes that verify the gateway: 2"
      assert printed =~ ~s|"#{first.name}" (issuing): held by 2 of 2|

      printed = capture_io(fn -> Release.ca_stage() end)
      [_first, second] = CA.roots()
      assert printed =~ ~s|staged "#{second.name}", sha256 #{second.fingerprint}|
      assert printed =~ "queued a render of 3 active nodes"

      run_queued()
      poll(ctx.laptop)

      # The status names the node that forcing would strand.
      printed = capture_io(fn -> Release.ca_status() end)
      assert printed =~ ~s|"#{second.name}" (staged): held by 1 of 2|

      assert printed =~
               "node #{ctx.server.id} (#{ctx.server.name}) does not hold it: it says it trusts " <>
                 "sha256 #{binary_part(first.fingerprint, 0, 8)}…, and revision " <>
                 "#{newest_revision(ctx.server)} carries this root"

      assert printed =~ "with force: true would strand these 1"
      refute printed =~ "node #{ctx.laptop.id}"

      # Unforced, it refuses, names the node, and changes nothing.
      refused =
        capture_io(fn ->
          assert_raise RuntimeError,
                       ~r/1 active node\(s\) do not hold.*Nothing was changed/s,
                       fn ->
                         Release.ca_activate(second.fingerprint)
                       end
        end)

      assert refused =~ "node #{ctx.server.id}"
      assert states() == [:issuing, :staged]

      # Held by every node, and staged too recently.
      poll(ctx.server)

      assert_raise RuntimeError, ~r/less than fifteen minutes ago.*Nothing was changed/s, fn ->
        Release.ca_activate(second.fingerprint)
      end

      aged(second, 16)

      # The fingerprint as `openssl x509 -fingerprint -sha256` prints it.
      as_openssl =
        second.fingerprint
        |> String.upcase()
        |> String.graphemes()
        |> Enum.chunk_every(2)
        |> Enum.map_join(":", &Enum.join/1)

      printed = capture_io(fn -> Release.ca_activate(as_openssl) end)
      assert printed =~ ~s|"#{second.name}" now issues. "#{first.name}" is still trusted.|
      assert printed =~ "Restart each gateway"

      assert_raise RuntimeError, ~r/Restart the gateway.*Nothing was changed/s, fn ->
        Release.ca_retire(first.fingerprint)
      end

      # The certificate it prints is the one a gateway's leaf verifies against
      # alone, which is what the runbook has an operator check.
      assert capture_io(fn -> Release.ca_certificate(second.fingerprint) end) ==
               second.certificate_pem

      assert handshake(issue(), second.certificate_pem) == :ok

      printed = capture_io(fn -> Release.ca_retire(first.fingerprint) end)

      assert printed =~
               ~s|retired "#{first.name}", sha256 #{first.fingerprint}; its key is erased|

      assert printed =~ "queued a render of 3 active nodes"

      # Not finished until nobody trusts it.
      printed = capture_io(fn -> Release.ca_status() end)
      assert printed =~ ~s|retired     "#{first.name}"|
      assert printed =~ ~s|issuing     "#{second.name}"|
      assert printed =~ ~s|"#{first.name}" (retired): NOT finished|
      assert printed =~ "still trusted by 2:"
      assert printed =~ "node #{ctx.server.id} (#{ctx.server.name}) said it trusts it"
      refute printed =~ "PRIVATE KEY"

      run_queued()
      Enum.each(ctx.fleet, &poll/1)

      assert capture_io(fn -> Release.ca_status() end) =~
               ~s|"#{first.name}" (retired): finished. Every node says it no longer trusts it.\n|
    end

    test "do not call a retirement finished while a node has not said, until it is accepted",
         ctx do
      retired_with_a_silent_server(ctx)
      root = ctx.first.fingerprint

      printed = capture_io(fn -> Release.ca_status() end)
      assert printed =~ ~s|"#{ctx.first.name}" (retired): NOT finished|
      assert printed =~ "not known, 1:"
      assert printed =~ "ca_accept"

      assert printed =~
               "node #{ctx.server.id} (#{ctx.server.name}) does not say what it trusts"

      refute printed =~ "finished. Every node"

      assert_raise RuntimeError, ~r/Give the reason/, fn ->
        Release.ca_accept(root, ctx.server.id, "")
      end

      assert_raise RuntimeError, ~r/says it does not trust that root/, fn ->
        Release.ca_accept(root, ctx.laptop.id, "why not")
      end

      assert_raise RuntimeError, ~r/No node with that id is asked/, fn ->
        Release.ca_accept(root, ctx.gateway.id, "why not")
      end

      printed =
        capture_io(fn -> Release.ca_accept(root, ctx.server.id, "reimaged on Tuesday") end)

      assert printed =~ "accepted node #{ctx.server.id} (#{ctx.server.name})"
      assert printed =~ ~s|"reimaged on Tuesday"|

      printed = capture_io(fn -> Release.ca_status() end)

      assert printed =~
               ~s|"#{ctx.first.name}" (retired): finished. Every node says it no longer | <>
                 "trusts it, but for 1 accepted without its word."

      assert printed =~
               "of 2 active nodes that verify the gateway: 2 asked (1 no longer trust it, " <>
                 "0 still trust it, 0 not known, 1 accepted), 0 not asked"

      assert printed =~ "accepted without its word, 1:"
      assert printed =~ ~s|node #{ctx.server.id} (#{ctx.server.name}): "reimaged on Tuesday"|
    end

    test "say how many nodes were asked, and never that every node said so when some were not",
         ctx do
      second = staged_and_held(ctx)
      {:ok, _moved} = CARotation.activate(second.fingerprint)
      issue()
      {:ok, _retired} = CARotation.retire(ctx.first.fingerprint)
      run_queued()
      Enum.each(ctx.fleet, &poll/1)

      printed = capture_io(fn -> Release.ca_status() end)

      assert printed =~
               ~s|"#{ctx.first.name}" (retired): finished. Every node says it no longer trusts it.|

      assert printed =~
               "of 2 active nodes that verify the gateway: 2 asked (2 no longer trust it, " <>
                 "0 still trust it, 0 not known, 0 accepted), 0 not asked"

      refute printed =~ "not asked,"

      # The fleet joined an hour ago, the root was retired sixteen minutes
      # ago, and a device joins now: nothing it joined with carried the root.
      ago = fn minutes -> DateTime.add(DateTime.utc_now(), -minutes, :minute) end
      ids = Enum.map(ctx.fleet, & &1.id)

      Repo.update_all(from(n in Sixnet.Overlay.Node, where: n.id in ^ids),
        set: [inserted_at: ago.(60)]
      )

      Repo.update_all(from(k in CAKey, where: k.id == ^ctx.first.id), set: [retired_at: ago.(16)])
      {late, _grant} = user_node_fixture(ctx.scope)
      render(late)

      %{retired: [counted]} = CARotation.status()
      assert %{nodes: 3, asked: 2, done: 2, not_asked: 1} = counted
      assert %{trusted_by: [], unknown: [], accepted: []} = counted

      printed = capture_io(fn -> Release.ca_status() end)
      refute printed =~ "Every node says"

      assert printed =~
               ~s|"#{ctx.first.name}" (retired): finished. Every node that was asked says | <>
                 "it no longer trusts it."

      assert printed =~
               "of 3 active nodes that verify the gateway: 2 asked (2 no longer trust it, " <>
                 "0 still trust it, 0 not known, 0 accepted), 1 not asked"

      assert printed =~ "not asked, 1: each joined after"
      assert printed =~ "does not name it"
    end

    test "say when a retirement is open only because what a node said can no longer be checked",
         ctx do
      second = staged_and_held(ctx)
      {:ok, _moved} = CARotation.activate(second.fingerprint)
      issue()
      {:ok, _retired} = CARotation.retire(ctx.first.fingerprint)
      run_queued()
      Enum.each(ctx.fleet, &poll/1)

      rendered_again(ctx.server)
      {:ok, _pruned} = Store.prune_revisions(Repo, soon())

      printed = capture_io(fn -> Release.ca_status() end)

      assert printed =~
               ~s|"#{ctx.first.name}" (retired): NOT finished, though no node is known to | <>
                 "trust it: what 1 node(s) last said can no longer be checked."

      assert printed =~ "whether this one had finished is not recorded"

      assert printed =~
               "of 2 active nodes that verify the gateway: 2 asked (1 no longer trust it, " <>
                 "0 still trust it, 1 not known, 0 accepted), 0 not asked"

      # A node that has never said is another matter, and the line says so.
      :ok = TrustReport.record(ctx.laptop, nil)
      printed = capture_io(fn -> Release.ca_status() end)
      assert printed =~ ~s|"#{ctx.first.name}" (retired): NOT finished\n|
    end

    test "name a node whose only claim has lapsed, and say that is why", ctx do
      claim = Repo.get_by!(NodeClaim, node_id: ctx.laptop.id)

      {:ok, _lapsed} =
        Overlay.set_claim_expiry(
          ctx.scope,
          ctx.laptop,
          claim.tenant_id,
          DateTime.add(DateTime.utc_now(), -60, :second),
          shorten: true
        )

      {:ok, %{root: second}} = CARotation.stage()
      aged(second, 16)
      run_queued()
      poll(ctx.server)

      # It is not rendered, so it is not told of the root, and holds the move off.
      assert {:error, {:not_converged, [only]}} = CARotation.activate(second.fingerprint)
      assert %{reason: :not_rendered, render: :closed, lapsed: true} = only
      assert only.node_id == ctx.laptop.id

      printed = capture_io(fn -> Release.ca_status() end)

      assert printed =~
               "node #{ctx.laptop.id} (#{ctx.laptop.name}) does not hold it: its newest " <>
                 "document, revision #{newest_revision(ctx.laptop)}, does not carry it, and " <>
                 "it is not being rendered because a tenant's claim on it has lapsed"

      # Forced past it, and the old root retired. It named the old root when
      # it last polled, and cannot poll to say otherwise.
      {:ok, %{stranded: [_laptop]}} = CARotation.activate(second.fingerprint, force: true)
      issue()
      {:ok, _retired} = CARotation.retire(ctx.first.fingerprint)
      run_queued()
      poll(ctx.server)

      %{retired: [%{trusted_by: [trusting]}]} = CARotation.status()
      assert %{reason: :reports_it, render: :closed, lapsed: true} = trusting
      assert trusting.node_id == ctx.laptop.id

      printed = capture_io(fn -> Release.ca_status() end)

      assert printed =~
               "node #{ctx.laptop.id} (#{ctx.laptop.name}) said it trusts it when it last " <>
                 "polled, and a tenant's claim on it has lapsed since"

      # Its last word gone, what is left is its document, which is not being
      # rendered again.
      :ok = TrustReport.record(ctx.laptop, nil)
      %{retired: [%{trusted_by: [told]}]} = CARotation.status()
      assert %{reason: :rendered_with_it, render: :closed, lapsed: true} = told

      printed = capture_io(fn -> Release.ca_status() end)

      assert printed =~
               "node #{ctx.laptop.id} (#{ctx.laptop.name}) is still told to trust it: its " <>
                 "newest document carries it, and it is not being rendered because a " <>
                 "tenant's claim on it has lapsed"
    end

    test "forced, say which nodes were left behind", ctx do
      capture_io(fn -> Release.ca_stage() end)
      [_first, second] = CA.roots()
      run_queued()

      printed = capture_io(fn -> Release.ca_activate(second.fingerprint, force: true) end)

      assert printed =~ "Forced past 2 node(s) that do not hold it:"
      assert printed =~ "node #{ctx.laptop.id}"
      assert printed =~ "node #{ctx.server.id}"
      assert printed =~ "The last such material expires at"
    end

    test "move back only when told which root to move back to", ctx do
      second = staged_and_held(ctx)
      capture_io(fn -> Release.ca_activate(second.fingerprint) end)

      assert_raise RuntimeError, ~r/has issued before.*ca_reverse/s, fn ->
        Release.ca_activate(ctx.first.fingerprint)
      end

      printed = capture_io(fn -> Release.ca_reverse(ctx.first.fingerprint) end)
      assert printed =~ ~s|"#{ctx.first.name}" now issues. "#{second.name}" is still trusted.|
      assert states() == [:issuing, :superseded]
    end

    test "refuse a root that is not named, or not by a sha256", ctx do
      capture_io(fn -> Release.ca_stage() end)

      for unnamed <- [nil, :staged, "", "staged", binary_part(ctx.first.fingerprint, 0, 8)] do
        assert_raise RuntimeError, ~r/Name the root by its sha256.*Nothing was changed/s, fn ->
          Release.ca_activate(unnamed)
        end

        assert_raise RuntimeError, ~r/Name the root by its sha256.*Nothing was changed/s, fn ->
          Release.ca_retire(unnamed)
        end
      end

      assert_raise RuntimeError, ~r/No root has that sha256/, fn ->
        Release.ca_activate(String.duplicate("a", 64))
      end

      assert_raise RuntimeError, ~r/root that issues cannot be retired/, fn ->
        Release.ca_retire(ctx.first.fingerprint)
      end

      assert_raise RuntimeError, ~r/Two roots are already live/, fn -> Release.ca_stage() end
      assert states() == [:issuing, :staged]
    end

    test "queue a render of every node when asked" do
      assert capture_io(fn -> Release.ca_rerender() end) =~ "queued a render of 3 active nodes"
    end
  end
end
