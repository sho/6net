defmodule SixnetWeb.Api.ClosedNetworkEnrolmentTest do
  @moduledoc """
  A machine's enrolment for a closed network is refused, as a computer's is,
  wherever the close falls: before it is asked for, while the head is making
  its key, and before a device brings it. A person has no enrolment there
  either: the close ended their membership.
  """

  # Not async: these revoke nodes that have keys, which takes one lock for the
  # whole installation (see `SixnetWeb.Api.SharedDeviceTest`).
  use SixnetWeb.ConnCase, async: false

  import Ecto.Query
  import Sixnet.OverlayFixtures, only: [case_runtime_fixture: 2, grant_address_string: 1]
  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Overlay.EnrollmentEvent
  alias Sixnet.Overlay.EnrollmentFlow
  alias Sixnet.Overlay.Head.Client
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeEvent
  alias Sixnet.Overlay.NodeGrant
  alias Sixnet.Overlay.Roster
  alias Sixnet.Repo
  alias Sixnet.Subjects.Subject
  alias SixnetWeb.OverlayRouter

  @closed %{"error" => "network_closed"}

  setup do
    platform!()
    credential = credential!()
    network = network!(credential)

    %{
      credential: credential,
      network: network,
      base: "/networks/#{network}",
      machine: machine!(credential, network),
      server: machine_node!(credential, network)
    }
  end

  defp close!(ctx), do: call!(ctx.credential, :put, "#{ctx.base}/closure", 200)
  defp reopen!(ctx), do: call!(ctx.credential, :delete, "#{ctx.base}/closure", 200)

  defp enrol(ctx, status, machine, body \\ %{}) do
    path = "#{ctx.base}/subjects/#{machine}/enrollments"
    call!(ctx.credential, :post, path, status, body)
  end

  defp machine_of(node), do: Repo.get!(Node, node).machine_id
  defp status(node), do: Repo.get!(Node, node).status
  defp run_jobs, do: Oban.drain_queue(queue: :overlay, with_recursion: true, with_safety: false)

  defp states(machine) do
    Repo.all(from(e in Enrollment, where: e.machine_id == ^machine, order_by: e.id))
    |> Enum.map(& &1.state)
  end

  defp written do
    for table <- [Enrollment, EnrollmentEvent, NodeEvent, Subject],
        do: Repo.aggregate(table, :count)
  end

  # The head of `platform_head!/0`, which says what it was asked and does
  # `meanwhile` before it answers with a key. It runs in the caller's process.
  defp watch_head(meanwhile \\ fn -> :ok end) do
    test = self()

    Req.Test.stub(Client, fn conn ->
      send(test, {:head, conn.method, conn.request_path, conn.query_string})

      if {conn.method, conn.request_path} == {"POST", "/api/v1/preauthkey"} do
        ordinal = System.unique_integer([:positive, :monotonic])
        key = %{"id" => "pak-#{ordinal}", "key" => "hskey-auth-#{ordinal}"}
        meanwhile.()
        Req.Test.json(conn, %{"preAuthKey" => key})
      else
        send_resp(conn, 200, "{}")
      end
    end)
  end

  defp close_meanwhile(ctx) do
    watch_head(fn ->
      {:ok, _closed} = Roster.close_network(Repo.get!(Network, ctx.network))
    end)
  end

  defp exchange(address, material) do
    trade = Jason.encode!(Map.take(material, ~w(enrollment_id nonce)))

    conn =
      Plug.Test.conn(:post, "/overlay/enroll/exchange", trade)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("x-overlay-peer", address)
      |> put_req_header("x-node-capver", "2")
      |> OverlayRouter.call(OverlayRouter.init([]))

    {conn.status, Jason.decode!(conn.resp_body)}
  end

  defp address(node, network) do
    Repo.get_by!(NodeGrant, node_id: node, organization_id: network)
    |> Repo.preload(:organization)
    |> grant_address_string()
  end

  # What the head is answered when a device registers with this material.
  defp registered(%{"preauth_key" => "hskey-auth-" <> ordinal}) do
    EnrollmentFlow.register(%{
      preauth_key_id: "pak-" <> ordinal,
      node_key: "nodekey:#{ordinal}",
      machine_key: "mkey:#{ordinal}",
      head_node_id: "hn-#{ordinal}"
    })
  end

  describe "a machine's enrolment for a closed network" do
    test "is refused, with nothing written and the head not asked", ctx do
      close!(ctx)
      watch_head()
      before = written()

      assert enrol(ctx, 409, ctx.machine) == @closed
      # Closed is what it is told, with a live node or without.
      assert enrol(ctx, 409, machine_of(ctx.server)) == @closed

      assert written() == before
      refute_received {:head, _method, _path, _query}
    end

    test "is refused with `replace` too, and revokes nothing", ctx do
      close!(ctx)
      watch_head()
      before = written()

      assert enrol(ctx, 409, machine_of(ctx.server), %{replace: true}) == @closed

      assert written() == before
      assert status(ctx.server) == :active
      refute_received {:head, _method, _path, _query}

      reopen!(ctx)

      assert %{"replaced" => [], "replaces" => [replaces]} =
               enrol(ctx, 201, machine_of(ctx.server), %{replace: true})

      assert replaces == ctx.server
    end

    test "places no gateway there, and is not found for what is no machine of it", ctx do
      network = network!(ctx.credential)
      machine = machine!(ctx.credential, network)
      ctx = %{ctx | network: network, base: "/networks/#{network}"}
      close!(ctx)

      assert enrol(ctx, 409, machine) == @closed
      assert %{"gateway" => nil} = call!(ctx.credential, :get, ctx.base, 200)
      assert enrol(ctx, 404, UUIDv7.generate()) == %{"error" => "not_found"}
    end

    test "places no gateway for a person, who is no member of it", ctx do
      network = network!(ctx.credential)
      person = member!(ctx.credential, network)
      ctx = %{ctx | network: network, base: "/networks/#{network}"}
      close!(ctx)
      watch_head()
      path = "#{ctx.base}/members/#{person}/enrollments"

      assert call!(ctx.credential, :post, path, 404, %{label: "laptop"}) ==
               %{"error" => "not_found"}

      assert %{"gateway" => nil} = call!(ctx.credential, :get, ctx.base, 200)
      refute_received {:head, _method, _path, _query}

      reopen!(ctx)
      call!(ctx.credential, :post, path, 201, %{label: "laptop"})
      assert %{"gateway" => %{}} = call!(ctx.credential, :get, ctx.base, 200)
    end

    test "is refused at the door that makes the machine, and leaves none behind", ctx do
      close!(ctx)
      actor = Actor.system(:test, network_id: ctx.network)
      before = written()

      assert Overlay.enroll_machine(actor, %{machine_id: nil, name: "runner"}) ==
               {:error, :organization_closed}

      assert written() == before
    end

    test "is refused on the authority of a share, and its node stays", ctx do
      close!(ctx)
      actor = %Actor{kind: "desk_share", network_id: ctx.network}
      before = written()

      assert Overlay.enroll_for_share(actor, Repo.get!(Subject, machine_of(ctx.server))) ==
               {:error, :organization_closed}

      assert written() == before
      assert status(ctx.server) == :active
    end
  end

  describe "a network closed while the head makes the key" do
    for replace <- [false, true] do
      test "issues nothing, ends the enrolment and takes the key back, replace: #{replace}",
           ctx do
        machine = if unquote(replace), do: machine_of(ctx.server), else: ctx.machine
        before = states(machine)
        close_meanwhile(ctx)

        assert enrol(ctx, 409, machine, %{replace: unquote(replace)}) == @closed

        assert states(machine) == before ++ [:expired]
        assert status(ctx.server) == :active
        assert_received {:head, "POST", "/api/v1/preauthkey", _query}
        assert_received {:head, "DELETE", "/api/v1/preauthkey", "id=pak-" <> _ordinal}
      end
    end

    test "issues nothing for a member's device", ctx do
      person = member!(ctx.credential, ctx.network)
      close_meanwhile(ctx)
      path = "#{ctx.base}/members/#{person}/enrollments"

      assert call!(ctx.credential, :post, path, 409, %{label: "laptop"}) == @closed

      assert [:expired] =
               Repo.all(from(e in Enrollment, where: e.user_id == ^person, select: e.state))

      # Asked for after the close, they are no member.
      assert call!(ctx.credential, :post, path, 404, %{label: "laptop"}) ==
               %{"error" => "not_found"}
    end

    test "issues nothing for a computer's machine", ctx do
      computer = UUIDv7.generate()
      machine = UUIDv7.generate()
      made = %{kind: "computer", label: "guest", runner: "test-runner"}
      call!(ctx.credential, :put, "#{ctx.base}/subjects/#{computer}", 200, made)
      made = %{kind: "machine", label: "guest", computer_id: computer}
      call!(ctx.credential, :put, "#{ctx.base}/subjects/#{machine}", 200, made)
      close_meanwhile(ctx)

      path = "#{ctx.base}/computers/#{computer}/enrollments"
      assert call!(ctx.credential, :post, path, 409, %{machine_id: machine}) == @closed
      assert states(machine) == [:expired]
    end
  end

  test "a runtime's enrolment is refused, and the one it holds is left", ctx do
    actor = Actor.system(:test, network_id: ctx.network)
    runtime = case_runtime_fixture(actor, %{})
    assert {:ok, %{enrollment: held}} = Overlay.create_enrollment_for_runtime(actor, runtime)
    close!(ctx)
    before = written()

    assert Overlay.create_enrollment_for_runtime(actor, runtime) == {:error, :organization_closed}
    assert written() == before
    assert Repo.reload!(held).state == :issued
  end

  describe "an enrolment issued before the close" do
    test "registers no device while it is closed, and does once it reopens", ctx do
      material = enrol(ctx, 201, ctx.machine)["enrollment"]
      close!(ctx)
      before = written()

      assert registered(material) == {:error, :refused}
      assert written() == before
      assert states(ctx.machine) == [:issued]

      reopen!(ctx)
      assert {:ok, %{node_id: node}} = registered(material)
      run_jobs()
      assert is_binary(address(node, ctx.network))
    end

    test "of a person registers no device: they are no member while it is closed", ctx do
      person = member!(ctx.credential, ctx.network)
      path = "#{ctx.base}/members/#{person}/enrollments"
      material = call!(ctx.credential, :post, path, 201, %{label: "laptop"})["enrollment"]
      close!(ctx)
      before = written()

      assert registered(material) == {:error, :subject_not_in_organization}
      assert written() == before

      reopen!(ctx)
      assert {:ok, %{node_id: _node}} = registered(material)
    end

    test "of a machine that registered gives no credential until it reopens", ctx do
      material = enrol(ctx, 201, ctx.machine)["enrollment"]
      %{id: id} = register!(material)
      run_jobs()

      # The device has an address in another network, which is open.
      other = network!(ctx.credential)
      place_gateway!(ctx.credential, other)
      node = Repo.get!(Node, id)

      {:ok, _place} =
        Overlay.grant_address(
          Actor.system(:test, network_id: other),
          node,
          Repo.get!(Network, other)
        )

      close!(ctx)
      before = written()

      for network <- [ctx.network, other] do
        assert exchange(address(id, network), material) ==
                 {401, %{"error" => "organization_closed"}}
      end

      assert exchange(address(id, other), %{material | "nonce" => "wrong"}) ==
               {403, %{"error" => "refused"}}

      assert written() == before

      reopen!(ctx)
      assert {200, given} = exchange(address(id, other), material)
      assert %{"node_credential" => _secret} = given

      # The same exchange again is answered with what it gave, but not while the
      # network is closed.
      close!(ctx)
      before = written()

      assert exchange(address(id, other), material) ==
               {401, %{"error" => "organization_closed"}}

      assert written() == before
      reopen!(ctx)
      assert exchange(address(id, other), material) == {200, given}
    end

    test "of a person's gives the credential their other networks are reached with", ctx do
      person = member!(ctx.credential, ctx.network)
      other = network!(ctx.credential)
      place_gateway!(ctx.credential, other)
      call!(ctx.credential, :put, "/networks/#{other}/members/#{person}", 200)
      path = "#{ctx.base}/members/#{person}/enrollments"
      material = call!(ctx.credential, :post, path, 201, %{label: "laptop"})["enrollment"]
      %{id: id} = register!(material)
      run_jobs()

      close!(ctx)
      run_jobs()
      assert {200, %{"node_credential" => _secret}} = exchange(address(id, other), material)
    end
  end
end
