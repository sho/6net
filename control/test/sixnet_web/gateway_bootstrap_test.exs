defmodule SixnetWeb.GatewayBootstrapTest do
  @moduledoc """
  A new installation given its gateway by `Sixnet.Release.bootstrap_gateway/1`
  alone: the operator runs the command, the head reports the gateway that
  joined, and a tenant then enrols over HTTP.
  """

  # Not async. A sandboxed test keeps every lock it takes until it ends, and
  # these take the platform network's before the installation's prefix lock,
  # which the tests beside them take first.
  use SixnetWeb.ConnCase, async: false
  use Oban.Testing, repo: Sixnet.Repo

  import Bitwise
  import Ecto.Query
  import ExUnit.CaptureIO
  import ExUnit.CaptureLog
  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Overlay.Grants
  alias Sixnet.Overlay.Head.Client
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.NodeGrantEvent
  alias Sixnet.Overlay.NodeService
  alias Sixnet.Overlay.NodeServiceEvent
  alias Sixnet.Overlay.Services
  alias Sixnet.Release
  alias Sixnet.Repo
  alias Sixnet.Subjects.Subject

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    platform_head!()
    %{path: Path.join(dir, "gateway.env")}
  end

  defp bootstrap(path), do: capture_io(fn -> Release.bootstrap_gateway(path) end)

  # The file as `docker run --env-file` reads it.
  defp env(path) do
    for line <- path |> File.read!() |> String.split("\n", trim: true),
        not String.starts_with?(line, "#"),
        into: %{} do
      [name, value] = String.split(line, "=", parts: 2)
      {name, value}
    end
  end

  # The gateway starts with the file and the head reports it.
  defp join!(path), do: register!(%{"preauth_key" => env(path)["OVERLAY_PREAUTH_KEY"]})

  defp enrol(credential, network) do
    machine = machine!(credential, network)
    conn = call(credential, :post, "/networks/#{network}/subjects/#{machine}/enrollments")
    {conn.status, Jason.decode!(conn.resp_body)}
  end

  # The head answers as usual, once `fun` has run while it is asked for a key.
  defp while_minting(fun) do
    test = self()

    Req.Test.stub(Client, fn
      %{request_path: "/api/v1/preauthkey"} = conn ->
        fun.()
        send(test, :minted)

        Req.Test.json(conn, %{"preAuthKey" => %{"id" => "pak-raced", "key" => "hskey-auth-raced"}})

      conn ->
        Plug.Conn.send_resp(conn, 200, "{}")
    end)
  end

  defp mode(path), do: File.lstat!(path).mode &&& 0o777

  defp run_jobs, do: Oban.drain_queue(queue: :overlay, with_recursion: true, with_safety: false)

  defp machines do
    Repo.all(
      from(s in Subject,
        where: s.kind == "machine" and s.organization_id == ^Network.platform_id()
      )
    )
  end

  defp ledgers,
    do: for(event <- [NodeGrantEvent, NodeServiceEvent], do: Repo.aggregate(event, :count))

  # Whether the jobs a registration queues have run by the time the operator
  # runs the command again is chance, so both.
  for jobs <- [:run, :still_queued] do
    test "an installation with no gateway is given one, its jobs #{jobs}", %{path: path} do
      credential = credential!()
      network = network!(credential)
      assert {409, %{"error" => "no_gateway"}} = enrol(credential, network)

      assert bootstrap(path) =~ "wrote #{path}"
      gateway = join!(path)
      if unquote(jobs) == :run, do: run_jobs()

      output = bootstrap(path)
      assert output =~ "gateway placed: node #{gateway.id}"
      {:ok, %{address: address, port: 443}} = Grants.gateway_endpoint(Network.platform_id())
      assert output =~ "address #{address}"
      run_jobs()

      assert %Node{id: id, name: "gateway"} = Overlay.platform_gateway_node()
      assert id == gateway.id

      # What the head is told of it, and what a tenant can now do.
      assert address in as_head(:get, "/world/#{gateway.head_node_id}")["addresses"]
      assert {201, %{"enrollment" => material}} = enrol(credential, network)
      assert %{"gateway_addr" => in_network, "gateway_port" => 443} = material
      assert in_network != address

      before = ledgers()
      assert bootstrap(path) =~ "gateway already in place: node #{gateway.id}, address #{address}"
      assert ledgers() == before
      assert [%Subject{label: "gateway", tenant_id: nil}] = machines()
    end
  end

  test "the key goes to a file only its owner can read, and is not printed", %{path: path} do
    logged = capture_log(fn -> send(self(), {:printed, bootstrap(path)}) end)
    assert_received {:printed, printed}

    assert %{
             "OVERLAY_ENROLLMENT_ID" => id,
             "OVERLAY_PREAUTH_KEY" => "hskey-auth-" <> _ = key,
             "OVERLAY_NONCE" => nonce
           } = env(path)

    assert mode(path) == 0o600

    assert printed =~ id
    for secret <- [key, nonce], do: refute(printed <> logged =~ secret)

    enrollment = Repo.get!(Enrollment, id)
    assert enrollment.state == :issued
    assert Base.encode16(enrollment.nonce_hash) != nonce
    assert printed =~ DateTime.to_iso8601(enrollment.preauth_expires_at)
  end

  test "a key that may be in use is never written over, or added to", %{path: path} do
    bootstrap(path)
    kept = File.read!(path)

    assert_raise RuntimeError, ~r/exists and no gateway has joined/, fn -> bootstrap(path) end
    assert File.read!(path) == kept
    assert Repo.aggregate(Enrollment, :count) == 1

    # One that expired is replaced by deleting it, on the same machine.
    File.rm!(path)
    bootstrap(path)
    assert env(path)["OVERLAY_PREAUTH_KEY"] not in [nil, kept]
    assert [_one] = machines()
    join!(path)
    assert bootstrap(path) =~ "gateway placed"
  end

  test "a file it cannot make, or one behind a link, costs no key", %{path: path, tmp_dir: dir} do
    File.ln_s!(Path.join(dir, "elsewhere"), path)

    for bad <- [path, Path.join([dir, "missing", "gateway.env"]), dir] do
      assert_raise RuntimeError, fn -> bootstrap(bad) end
    end

    refute File.exists?(Path.join(dir, "elsewhere"))
    refute Repo.exists?(Enrollment)
  end

  test "what happens at the path while the key is minted cannot open it to others", ctx do
    while_minting(fn ->
      # Everything there is removed, and nothing but an empty path is left.
      File.rm(ctx.path)
      refute File.exists?(ctx.path)
    end)

    assert bootstrap(ctx.path) =~ "wrote"
    assert_received :minted
    assert mode(ctx.path) == 0o600
    assert env(ctx.path)["OVERLAY_PREAUTH_KEY"] == "hskey-auth-raced"
    assert File.ls!(ctx.tmp_dir) == ["gateway.env"]
  end

  for racer <- [:file, :link_to_file, :dangling_link] do
    test "a #{racer} that arrives while the key is minted is kept, and the key is not", ctx do
      %{path: path, tmp_dir: dir} = ctx
      other = Path.join(dir, "other")

      while_minting(fn ->
        File.rm(path)

        case unquote(racer) do
          :file ->
            File.write!(path, "theirs")
            File.chmod!(path, 0o644)

          :link_to_file ->
            File.write!(other, "theirs")
            File.ln_s!(other, path)

          :dangling_link ->
            File.ln_s!(other, path)
        end
      end)

      logged =
        capture_log(fn ->
          assert_raise RuntimeError, ~r/exists and no gateway has joined/, fn ->
            bootstrap(path)
          end
        end)

      assert_received :minted
      refute logged =~ "hskey-auth-raced"

      case unquote(racer) do
        :file ->
          assert File.lstat!(path).type == :regular
          assert File.read!(path) == "theirs"
          assert mode(path) == 0o644
          assert File.ls!(dir) == ["gateway.env"]

        :link_to_file ->
          assert File.read_link!(path) == other
          assert File.read!(other) == "theirs"
          assert Enum.sort(File.ls!(dir)) == ["gateway.env", "other"]

        :dangling_link ->
          assert File.read_link!(path) == other
          assert File.ls!(dir) == ["gateway.env"]
      end

      # Nobody holds its key, so it is withdrawn.
      assert [%Enrollment{state: :expired}] = Repo.all(Enrollment)
    end
  end

  test "a head that gives no key leaves no file, and the command works once it does", ctx do
    Req.Test.stub(Client, &Plug.Conn.send_resp(&1, 500, "{}"))

    capture_log(fn ->
      assert_raise RuntimeError, ~r/not bootstrapped: :head_unavailable/, fn ->
        bootstrap(ctx.path)
      end
    end)

    assert File.ls!(ctx.tmp_dir) == []
    assert [%Enrollment{state: :expired}] = Repo.all(Enrollment)

    platform_head!()
    assert bootstrap(ctx.path) =~ "wrote"
    assert [_one] = machines()
  end

  test "a placement that stopped half way is finished", %{path: path} do
    bootstrap(path)
    gateway = join!(path)
    run_jobs()

    # The address was given and the listener declared, but not approved.
    actor = Actor.system(:test, network_id: Network.platform_id())
    node = Repo.get!(Node, gateway.id)
    listener = %{organization_id: Network.platform_id(), kind: :gateway, port: 443}
    {:ok, declared} = Services.declare(actor, node, Map.put(listener, :destination, nil))
    assert is_nil(Overlay.platform_gateway_node())

    assert bootstrap(path) =~ "gateway placed"
    assert [%NodeService{status: :approved, id: id}] = Repo.all(NodeService)
    assert id == declared.id
    assert [%NodeGrant{status: :active}] = Repo.all(NodeGrant)
  end

  test "no other machine is taken for the gateway", %{path: path} do
    # A tenant's own, by the same name; and the platform's, for other work.
    credential = credential!()
    network = network!(credential)
    body = %{kind: "machine", label: "gateway"}
    theirs = UUIDv7.generate()
    call!(credential, :put, "/networks/#{network}/subjects/#{theirs}", 200, body)
    node!(network, %{machine_id: theirs})

    for other <- [
          %{label: "runner"},
          %{label: "gateway", removed_at: DateTime.utc_now()},
          %{label: "gateway", computer_id: UUIDv7.generate()}
        ] do
      %{id: UUIDv7.generate(), kind: "machine", organization_id: Network.platform_id()}
      |> Map.merge(other)
      |> then(&Subject.changeset(%Subject{}, &1))
      |> Repo.insert!()
    end

    assert bootstrap(path) =~ "wrote"
    assert [%Enrollment{machine_id: machine}] = Repo.all(Enrollment)

    assert %Subject{label: "gateway", removed_at: nil, computer_id: nil, tenant_id: nil} =
             Repo.get!(Subject, machine)

    assert length(machines()) == 4
  end
end
