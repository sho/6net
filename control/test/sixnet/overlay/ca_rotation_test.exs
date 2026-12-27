defmodule Sixnet.Overlay.CARotationTest do
  @moduledoc """
  Replacing the internal CA's root while nodes go on reaching the gateway.

  The claim under test is the one the procedure in `README.md` rests on: at
  every step, the certificate the gateway could be presenting verifies against
  what every node that has polled is holding. So each step here is checked
  three ways — what the rows say, what a node's document says, and a real TLS
  handshake between a listener holding a leaf this CA signed and a client
  trusting exactly the certificates a node was given.

  A node "polls" the way the connector does: it names the revision it holds,
  is given the document if there is a newer one, and names that one next time.
  A node that is switched off simply does not.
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
  alias Sixnet.Overlay.CAKey
  alias Sixnet.Overlay.CARotation
  alias Sixnet.Overlay.ConfigCursor
  alias Sixnet.Overlay.Ingress
  alias Sixnet.Overlay.InternalToken
  alias Sixnet.Overlay.NodeConfigRevision
  alias Sixnet.Overlay.Nodes
  alias Sixnet.Overlay.RenderWorker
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
    Enum.each(nodes, &render/1)
    Enum.each(nodes, &poll/1)
    Repo.delete_all(Oban.Job)

    {:ok, first} = CA.ensure_root()

    %{
      scope: scope,
      gateway: gateway.node,
      gateway_grant: gateway.grant,
      laptop: laptop,
      server: server,
      nodes: nodes,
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

  defp held_revision(node) do
    Repo.one(from(c in ConfigCursor, where: c.node_id == ^node.id, select: c.revision))
  end

  # One turn of the connector's config loop, and a second if the first brought
  # a document: the node names what it holds, applies what it is given, and
  # names that.
  defp poll(node) do
    case Overlay.await_node_config(node, held_revision(node), 0) do
      {:ok, document} ->
        :unchanged = Overlay.await_node_config(node, document["revision"], 0)
        document

      :unchanged ->
        :unchanged
    end
  end

  # The certificates the node is holding: `gateway.ca_pem` of the document at
  # the revision it last named.
  defp trusted(node) do
    Repo.one!(
      from(r in NodeConfigRevision,
        where: r.node_id == ^node.id and r.revision == ^held_revision(node),
        select: fragment("?->'gateway'->>'ca_pem'", r.rendered)
      )
    )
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

  # ── The whole sequence ────────────────────────────────────────────────────

  test "a root is replaced, and at every step each node's trust covers the gateway", ctx do
    %{gateway: gateway, laptop: laptop, server: server, nodes: nodes, first: first} = ctx

    # Before: one root, every node holds exactly its certificate, and the
    # gateway is serving a leaf it signed.
    assert states() == [:issuing]
    assert Enum.all?(nodes, &(trusted(&1) == first.certificate_pem))
    served = issue()
    assert served.ca_pem == first.certificate_pem
    assert handshake(served, trusted(laptop)) == :ok

    # ── Stage: a second root is trusted and signs nothing ──
    assert {:ok, %{root: second, queued: 3}} = CARotation.stage()
    assert states() == [:issuing, :staged]
    assert second.name != hd(CA.roots()).name
    assert queued() == nodes |> Enum.map(& &1.id) |> Enum.sort()

    bundle = CA.trust_pem()
    assert ders(bundle) == ders(first.certificate_pem) ++ ders(second.certificate_pem)
    assert bundle == first.certificate_pem <> second.certificate_pem

    # Nothing has been rendered, so no node holds it, and issuance will not move.
    assert {:error, {:not_converged, waiting}} = CARotation.activate()
    assert Enum.map(waiting, & &1.reason) == [:not_rendered, :not_rendered, :not_rendered]
    assert states() == [:issuing, :staged]

    # Rendered, and still not held: a document on the shelf is not a document
    # on a node.
    run_queued()
    assert {:error, {:not_converged, waiting}} = CARotation.activate()
    assert Enum.map(waiting, & &1.reason) == [:not_fetched, :not_fetched, :not_fetched]

    # The gateway and the laptop poll. The server is switched off.
    assert %{"gateway" => %{"ca_pem" => ^bundle}} = poll(gateway)
    assert %{"gateway" => %{"ca_pem" => ^bundle}} = poll(laptop)
    assert trusted(laptop) == bundle
    assert trusted(server) == first.certificate_pem

    assert {:error, {:not_converged, [stranded]}} = CARotation.activate()
    assert stranded.node_id == server.id
    assert stranded.reason == :not_fetched
    assert behind(:staged) == %{server.id => :not_fetched}
    assert behind(:issuing) == %{}

    # A gateway that restarts or renews now is still given a leaf the first
    # root signed: staging moved nothing. Every node accepts it, whichever
    # document it holds.
    during_stage = issue()
    assert issuer_name(during_stage) == hd(CA.roots()).name
    assert during_stage.ca_pem == bundle
    assert handshake(during_stage, trusted(laptop)) == :ok
    assert handshake(during_stage, trusted(server)) == :ok

    # ── Activate: the server comes back, and issuance moves ──
    assert %{"gateway" => %{"ca_pem" => ^bundle}} = poll(server)
    revisions = Enum.map(nodes, &newest_revision/1)

    assert {:ok, %{issuing: issuing, superseded: superseded, stranded: []}} =
             CARotation.activate()

    assert issuing.id == second.id
    assert superseded.id == first.id
    assert states() == [:superseded, :issuing]

    # Moving issuance changes no document and owes no render.
    assert queued() == []
    assert CA.trust_pem() == bundle
    assert Enum.map(nodes, &newest_revision/1) == revisions

    # The gateway has not restarted. It goes on serving the leaf it had, which
    # the superseded root signed, and every node still accepts it.
    assert Enum.all?(nodes, &(handshake(during_stage, trusted(&1)) == :ok))

    # The first root cannot be retired while that is the leaf being served.
    assert CARotation.retire() == {:error, :gateway_not_reissued}
    assert states() == [:superseded, :issuing]

    # The gateway restarts, or reaches two thirds of its leaf's life, and asks.
    reissued = issue()
    assert issuer_name(reissued) == second.name
    assert authority_key_id(reissued) == second.key_id
    assert reissued.ca_pem == bundle
    assert Enum.all?(nodes, &(handshake(reissued, trusted(&1)) == :ok))

    # ── Retire: the first root leaves every document, and its key is gone ──
    assert {:ok, %{root: retired, queued: 3}} = CARotation.retire()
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

    # A node that has not polled since holds both and still reaches the gateway.
    assert trusted(server) == bundle
    assert handshake(reissued, trusted(server)) == :ok

    run_queued()
    Enum.each(nodes, &poll/1)
    assert Enum.all?(nodes, &(trusted(&1) == second.certificate_pem))
    assert Enum.all?(nodes, &(handshake(reissued, trusted(&1)) == :ok))

    # And a leaf the retired root signed is now refused by all of them.
    assert {:error, _unknown_ca} = handshake(during_stage, trusted(laptop))

    # What a later gateway is given is under the root that remains, alone.
    after_retire = issue()
    assert issuer_name(after_retire) == second.name
    assert after_retire.ca_pem == second.certificate_pem
    assert behind(:issuing) == %{}
  end

  # ── The gate, and forcing it ──────────────────────────────────────────────

  describe "activate/1" do
    test "forced, moves issuance and names the nodes it left behind", ctx do
      {:ok, %{root: second}} = CARotation.stage()
      run_queued()
      poll(ctx.gateway)
      poll(ctx.laptop)

      assert {:ok, %{issuing: issuing, stranded: [stranded]}} = CARotation.activate(force: true)
      assert issuing.id == second.id
      assert stranded.node_id == ctx.server.id

      # The server holds only the first root, and the gateway's next leaf is
      # one it cannot verify: it has to join again.
      leaf = issue()
      assert {:error, _unknown_ca} = handshake(leaf, trusted(ctx.server))
      assert handshake(leaf, trusted(ctx.laptop)) == :ok
      assert behind(:issuing) == %{ctx.server.id => :not_fetched}
    end

    test "run again, moves issuance back, for as long as neither root is retired", ctx do
      {:ok, %{root: second}} = CARotation.stage()
      run_queued()
      Enum.each(ctx.nodes, &poll/1)

      assert {:ok, %{issuing: %{id: id}}} = CARotation.activate()
      assert id == second.id
      under_second = issue()

      assert {:ok, %{issuing: back, superseded: set_aside}} = CARotation.activate()
      assert back.id == ctx.first.id
      assert set_aside.id == second.id
      assert states() == [:issuing, :superseded]

      # The gateway may be serving a leaf the second root signed, so that root
      # stays until the first has signed one since issuance came back to it.
      assert CARotation.retire() == {:error, :gateway_not_reissued}
      under_first = issue()
      assert issuer_name(under_first) == back.name
      assert handshake(under_second, trusted(ctx.laptop)) == :ok
      assert handshake(under_first, trusted(ctx.laptop)) == :ok

      assert {:ok, %{root: %{id: retired}}} = CARotation.retire()
      assert retired == second.id
      assert CA.trust_pem() == ctx.first.certificate_pem
    end

    test "with one live root there is nothing to move to" do
      assert CARotation.activate() == {:error, :nothing_to_activate}
      assert CARotation.activate(force: true) == {:error, :nothing_to_activate}
      assert CA.activate() == {:error, :nothing_to_activate}
    end

    test "refuses a root that is past its expiry, forced or not" do
      {:ok, %{root: second}} = CARotation.stage()

      Repo.update_all(from(k in CAKey, where: k.id == ^second.id),
        set: [not_after: DateTime.add(DateTime.utc_now(), -1, :day)]
      )

      assert CARotation.activate(force: true) == {:error, :expired}
      assert states() == [:issuing, :staged]
    end

    test "does not count a revoked node, and counts one with no document", ctx do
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

      {:ok, _staged} = CARotation.stage()
      run_queued()
      Enum.each(ctx.nodes, &poll/1)

      assert {:error, {:not_converged, [only]}} = CARotation.activate()
      assert only.node_id == placeless.id
      assert only.reason == :no_document
      assert only.render == :ungranted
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

    test "nothing it answers carries a key" do
      {:ok, staged} = CARotation.stage()

      refute inspect({staged, CA.roots(), CARotation.status()}, limit: :infinity) =~ "PRIVATE KEY"
      refute Enum.any?(CA.roots(), &Map.has_key?(&1, :encrypted_private_key))
    end
  end

  describe "retire/0" do
    test "before activate, abandons the staged root and leaves trust as it was", ctx do
      {:ok, %{root: second}} = CARotation.stage()
      run_queued()
      Enum.each(ctx.nodes, &poll/1)

      assert {:ok, %{root: retired, queued: 3}} = CARotation.retire()
      assert retired.id == second.id
      assert states() == [:issuing, :retired]
      assert CA.trust_pem() == ctx.first.certificate_pem

      run_queued()
      Enum.each(ctx.nodes, &poll/1)
      assert Enum.all?(ctx.nodes, &(trusted(&1) == ctx.first.certificate_pem))

      # And another rotation can begin.
      assert {:ok, _third} = CARotation.stage()
      assert states() == [:issuing, :retired, :staged]
    end

    test "a root from before `last_issued_at` existed is still the one the gateway serves", ctx do
      # After the migration the root that has issued all along has no
      # `last_issued_at`. That is not a root that never signed anything.
      assert [%{state: :issuing, last_issued_at: nil}] = CA.roots()

      {:ok, _staged} = CARotation.stage()
      run_queued()
      Enum.each(ctx.nodes, &poll/1)
      {:ok, _moved} = CARotation.activate()

      assert CARotation.retire() == {:error, :gateway_not_reissued}
      assert states() == [:superseded, :issuing]
    end

    test "a root issuance was moved to and straight back from waits for the gateway too", ctx do
      {:ok, %{root: second}} = CARotation.stage()
      run_queued()
      Enum.each(ctx.nodes, &poll/1)
      {:ok, _moved} = CARotation.activate()
      {:ok, _back} = CARotation.activate()

      # Nothing was asked for in between, but nothing here can know that the
      # gateway did not restart in that moment.
      assert CARotation.retire() == {:error, :gateway_not_reissued}
      issue()
      assert {:ok, %{root: %{id: retired}}} = CARotation.retire()
      assert retired == second.id
    end

    test "with one live root there is nothing to retire, and the issuing root stays" do
      assert CARotation.retire() == {:error, :nothing_to_retire}
      assert queued() == []
      assert states() == [:issuing]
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
    # the same moment. `client/cmd/6net-gateway/rotation_test.go` replays
    # these through the gateway and the connector as they are.
    step = fn name ->
      certificate = answer(address)
      assert Jason.decode!(certificate)["ca_pem"] == trusted(ctx.laptop)
      %{step: name, trust: trusted(ctx.laptop), certificate: certificate}
    end

    one = step.("one root")

    {:ok, _staged} = CARotation.stage()
    run_queued()
    Enum.each(ctx.nodes, &poll/1)
    staged = step.("staged")

    {:ok, _moved} = CARotation.activate()
    activated = step.("activated")

    {:ok, _retired} = CARotation.retire()
    run_queued()
    Enum.each(ctx.nodes, &poll/1)
    retired = step.("retired")

    assert Enum.map([one, staged, activated, retired], &length(ders(&1.trust))) == [1, 2, 2, 1]
    assert staged.trust == activated.trust
    assert one.trust <> retired.trust == staged.trust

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

  test "a rebuild of every ledger leaves the roots, and what nodes hold, as they were", ctx do
    {:ok, _staged} = CARotation.stage()
    run_queued()
    Enum.each(ctx.nodes, &poll/1)
    {:ok, _moved} = CARotation.activate()
    issue()

    roots = Repo.all(from(k in "overlay_ca_keys", order_by: k.id, select: map(k, ^raw_columns())))
    cursors = Repo.all(from(c in ConfigCursor, order_by: c.node_id))
    bundle = CA.trust_pem()

    tables = for {_key, _owner, spec} <- Ledger.Registry.all(), do: Ledger.Spec.table(spec)
    refute "overlay_ca_keys" in tables
    refute "node_config_cursors" in tables

    organization = network_of(ctx.scope)

    for key <- Ledger.Registry.keys() do
      Ledger.Rebuild.run(ledger: key, org: organization.id, puts: fn _line -> :ok end)
    end

    assert Repo.all(from(k in "overlay_ca_keys", order_by: k.id, select: map(k, ^raw_columns()))) ==
             roots

    assert Repo.all(from(c in ConfigCursor, order_by: c.node_id)) == cursors
    assert CA.trust_pem() == bundle
    assert states() == [:superseded, :issuing]

    # And what the rebuild leaves stale is rendered with the same roots.
    Enum.each(ctx.nodes, &render/1)
    Enum.each(ctx.nodes, &poll/1)
    assert Enum.all?(ctx.nodes, &(trusted(&1) == bundle))
  end

  defp raw_columns do
    ~w(id label state certificate_pem encrypted_private_key not_before not_after
       activated_at last_issued_at retired_at inserted_at updated_at)a
  end

  # ── The operator's commands ───────────────────────────────────────────────

  describe "the operator's commands" do
    test "walk the rotation, and say at each step what a person needs to know", ctx do
      printed = capture_io(fn -> Release.ca_status() end)
      [first] = CA.roots()

      assert printed =~ ~s|issuing     "#{first.name}"  key #{first.key_id}|
      assert printed =~ "active nodes: 3"
      assert printed =~ ~s|"#{first.name}" (issuing): held by 3 of 3 active nodes|

      printed = capture_io(fn -> Release.ca_stage() end)
      [_first, second] = CA.roots()
      assert printed =~ ~s|staged "#{second.name}", key #{second.key_id}|
      assert printed =~ "queued a render of 3 active nodes"

      run_queued()
      poll(ctx.gateway)
      poll(ctx.laptop)

      # The status names the node that forcing would strand.
      printed = capture_io(fn -> Release.ca_status() end)
      assert printed =~ ~s|"#{second.name}" (staged): held by 2 of 3 active nodes|

      assert printed =~
               "node #{ctx.server.id} (#{ctx.server.name}) does not hold it: it holds revision " <>
                 "#{held_revision(ctx.server)}, and revision #{newest_revision(ctx.server)} carries it"

      assert printed =~ "ca_activate(force: true) would strand these 1"
      refute printed =~ "node #{ctx.laptop.id}"

      # Unforced, it refuses, names the node, and changes nothing.
      refused =
        capture_io(fn ->
          assert_raise RuntimeError,
                       ~r/1 active node\(s\) do not hold.*Nothing was changed/s,
                       fn ->
                         Release.ca_activate()
                       end
        end)

      assert refused =~ "node #{ctx.server.id}"
      assert states() == [:issuing, :staged]

      poll(ctx.server)
      printed = capture_io(fn -> Release.ca_activate() end)
      assert printed =~ ~s|"#{second.name}" now issues. "#{first.name}" is still trusted.|
      assert printed =~ "Restart the gateway"

      assert_raise RuntimeError, ~r/Restart the gateway.*Nothing was changed/s, fn ->
        Release.ca_retire()
      end

      # The name the status prints is the issuer on the certificate the
      # gateway is given, which is what the runbook has an operator compare.
      assert issuer_name(issue()) == second.name

      printed = capture_io(fn -> Release.ca_retire() end)
      assert printed =~ ~s|retired "#{first.name}", key #{first.key_id}; its key is erased|
      assert printed =~ "queued a render of 3 active nodes"

      printed = capture_io(fn -> Release.ca_status() end)
      assert printed =~ ~s|retired     "#{first.name}"|
      assert printed =~ ~s|issuing     "#{second.name}"|
      refute printed =~ "PRIVATE KEY"
    end

    test "forced, say which nodes were left behind", ctx do
      capture_io(fn -> Release.ca_stage() end)
      run_queued()
      poll(ctx.gateway)

      printed = capture_io(fn -> Release.ca_activate(force: true) end)

      assert printed =~ "Forced past 2 node(s) that do not hold it:"
      assert printed =~ "node #{ctx.laptop.id}"
      assert printed =~ "node #{ctx.server.id}"
    end

    test "refuse a second stage, and a move or a retirement with one root" do
      assert_raise RuntimeError, ~r/one live root/, fn -> Release.ca_activate() end
      assert_raise RuntimeError, ~r/one live root/, fn -> Release.ca_retire() end

      capture_io(fn -> Release.ca_stage() end)
      assert_raise RuntimeError, ~r/Two roots are already live/, fn -> Release.ca_stage() end
    end

    test "queue a render of every node when asked" do
      assert capture_io(fn -> Release.ca_rerender() end) =~ "queued a render of 3 active nodes"
    end
  end
end
