defmodule SixnetWeb.Api.CancelEnrollmentTest do
  @moduledoc """
  `DELETE /enrollments/:enrollment_id`, for a client that does not know whether
  a device has joined. A device two tenants share is
  `SixnetWeb.Api.SharedDeviceTest`'s, and a device joining at the same moment
  `Sixnet.Overlay.NodeClaimsConcurrencyTest`'s.
  """

  # Not async, for the reason `Sixnet.Overlay.NodeLedgerTest` is not: these
  # revoke nodes that have keys.
  use SixnetWeb.ConnCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog
  import Sixnet.OverlayFixtures
  import SixnetWeb.ApiHelpers

  alias Sixnet.Actor
  alias Sixnet.Overlay
  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Overlay.EnrollmentEvent
  alias Sixnet.Overlay.EnrollmentFlow
  alias Sixnet.Overlay.Network
  alias Sixnet.Overlay.Node
  alias Sixnet.Overlay.NodeClaims
  alias Sixnet.Overlay.NodeEvent
  alias Sixnet.Repo

  setup do
    %{node: gateway} = platform!()
    test = self()

    # Every key the control plane withdraws is sent to the test.
    Req.Test.stub(Sixnet.Overlay.Head.Client, fn
      %{method: "DELETE"} = conn ->
        send(test, {:withdrawn, conn.request_path <> "?" <> conn.query_string})
        Plug.Conn.send_resp(conn, 200, "{}")

      %{request_path: "/api/v1/preauthkey"} = conn ->
        ordinal = System.unique_integer([:positive, :monotonic])
        key = %{"id" => "pak-#{ordinal}", "key" => "hskey-auth-#{ordinal}"}
        Req.Test.json(conn, %{"preAuthKey" => key})

      conn ->
        Plug.Conn.send_resp(conn, 200, "{}")
    end)

    owner = credential!()
    network = network!(owner)

    %{
      owner: owner,
      network: network,
      person: member!(owner, network),
      actor: Actor.system(:test, network_id: network),
      gateway: gateway
    }
  end

  defp mint!(ctx) do
    path = "/networks/#{ctx.network}/members/#{ctx.person}/enrollments"
    %{"enrollment" => material} = call!(ctx.owner, :post, path, 201, %{label: "phone"})
    material
  end

  defp cancel!(ctx, id, body \\ %{}, headers \\ %{}),
    do: call!(ctx.owner, :delete, "/enrollments/#{id}", 200, body, headers)

  defp answer(id, status, node \\ nil),
    do: %{"id" => id, "status" => status, "node_id" => node}

  defp events(id),
    do: Repo.aggregate(from(e in EnrollmentEvent, where: e.enrollment_id == ^id), :count)

  defp node_events(id),
    do: Repo.aggregate(from(e in NodeEvent, where: e.node_id == ^id), :count)

  defp withdrawals(seen \\ []) do
    receive do
      {:withdrawn, what} -> withdrawals([what | seen])
    after
      0 -> Enum.reverse(seen)
    end
  end

  describe "an enrolment no device has used" do
    test "is refused, its key withdrawn, and nothing can join by it", ctx do
      %{"enrollment_id" => id, "nonce" => nonce} = material = mint!(ctx)
      "hskey-auth-" <> ordinal = material["preauth_key"]

      assert cancel!(ctx, id, %{reason: "phone revoked"}) == answer(id, "refused")
      assert %Enrollment{state: :refused, reason: "phone revoked"} = Repo.get!(Enrollment, id)
      assert [withdrawn] = withdrawals()
      assert withdrawn =~ "pak-#{ordinal}"

      # The head still had the key, and calls back with it.
      nodes = Repo.aggregate(Node, :count)

      assert {:error, :refused} =
               Overlay.head_register(%{
                 preauth_key_id: "pak-#{ordinal}",
                 node_key: "nodekey:#{ordinal}",
                 machine_key: "mkey:#{ordinal}",
                 head_node_id: "hn-#{ordinal}"
               })

      assert Repo.aggregate(Node, :count) == nodes

      # Nor is the nonce good, from a device already on the network.
      device = Repo.get!(Node, node!(ctx.network, %{user_id: ctx.person}))
      request = %{enrollment_id: id, nonce: nonce}
      assert {:error, :refused} = EnrollmentFlow.exchange(device, request)
      assert {:error, :refused} = Overlay.attach_node(device, request)
      assert %Enrollment{state: :refused, node_id: nil} = Repo.get!(Enrollment, id)
      assert %{"status" => "refused"} = call!(ctx.owner, :get, "/enrollments/#{id}", 200)
    end

    test "is refused before its key has been minted", ctx do
      enrollment = enrollment_fixture(ctx.actor, user_id: ctx.person)
      assert enrollment.state == :minting
      assert cancel!(ctx, enrollment.id) == answer(enrollment.id, "refused")
      assert withdrawals() == []

      until = DateTime.add(DateTime.utc_now(), 600)
      Overlay.issue_enrollment(ctx.actor, enrollment, "pak-late", until)
      assert Repo.get!(Enrollment, enrollment.id).state == :refused
    end

    test "is refused though the head cannot be told", ctx do
      %{"enrollment_id" => id} = mint!(ctx)
      Req.Test.stub(Sixnet.Overlay.Head.Client, &Plug.Conn.send_resp(&1, 500, "{}"))

      assert capture_log(fn -> assert cancel!(ctx, id) == answer(id, "refused") end) =~
               "left orphaned on the head"
    end

    test "is refused in a closed network, and for a person who has left", ctx do
      [closed, left] = [mint!(ctx), mint!(ctx)]
      call!(ctx.owner, :put, "/networks/#{ctx.network}/closure", 200)
      assert %{"status" => "refused"} = cancel!(ctx, closed["enrollment_id"])
      call!(ctx.owner, :delete, "/people/#{ctx.person}", 200)
      assert %{"status" => "refused"} = cancel!(ctx, left["enrollment_id"])
    end

    test "is refused for a machine and for a runtime", ctx do
      machine = machine!(ctx.owner, ctx.network)
      runtime = UUIDv7.generate()
      path = "/networks/#{ctx.network}/subjects/#{runtime}"
      call!(ctx.owner, :put, path, 200, %{kind: "runtime", label: "run"})

      for owner <- [%{machine_id: machine}, %{case_runtime_id: runtime}] do
        enrollment = enrollment_fixture(ctx.actor, Map.put(owner, :state, :issued))
        assert cancel!(ctx, enrollment.id) == answer(enrollment.id, "refused")
      end
    end

    test "has a reason of its own where none is given", ctx do
      %{"enrollment_id" => id} = mint!(ctx)
      cancel!(ctx, id, %{reason: ""})
      assert Repo.get!(Enrollment, id).reason == "revoked through the control API"
    end
  end

  describe "an enrolment a device has used" do
    test "revokes the node, before it has exchanged and after", ctx do
      registered = mint!(ctx)
      %{id: waiting} = register!(registered)
      exchanged = enrollment_fixture(ctx.actor, user_id: ctx.person, state: :exchanged)

      for {id, node} <- [
            {registered["enrollment_id"], waiting},
            {exchanged.id, exchanged.node_id}
          ] do
        assert cancel!(ctx, id) == answer(id, "revoked", node)
        assert Repo.get!(Node, node).status == :revoked
        assert NodeClaims.live(node) == []
        before = {events(id), node_events(node)}
        assert cancel!(ctx, id) == answer(id, "revoked", node)
        assert {events(id), node_events(node)} == before
      end

      request = %{enrollment_id: registered["enrollment_id"], nonce: registered["nonce"]}
      assert {:error, :refused} = EnrollmentFlow.exchange(Repo.get!(Node, waiting), request)
    end

    test "revokes the node of a compromised one, which was still on the network", ctx do
      enrollment = enrollment_fixture(ctx.actor, user_id: ctx.person, state: :registered)
      {:ok, %{state: :compromised}} = Overlay.compromise_enrollment(ctx.actor, enrollment, "test")
      assert Repo.get!(Node, enrollment.node_id).status == :active

      assert cancel!(ctx, enrollment.id) == answer(enrollment.id, "revoked", enrollment.node_id)
      assert Repo.get!(Node, enrollment.node_id).status == :revoked
    end

    test "answers the same where the node was revoked by itself", ctx do
      %{id: id, node_id: node} =
        enrollment_fixture(ctx.actor, user_id: ctx.person, state: :exchanged)

      call!(ctx.owner, :delete, "/nodes/#{node}", 200)
      before = node_events(node)
      assert cancel!(ctx, id) == answer(id, "revoked", node)
      assert node_events(node) == before
    end
  end

  test "one that has ended is answered as it ended, and nothing is written", ctx do
    ended =
      for {finish, status} <- [
            {&Overlay.expire_enrollment/3, "expired"},
            {&Overlay.refuse_enrollment/3, "refused"},
            {&Overlay.compromise_enrollment/3, "compromised"}
          ] do
        enrollment = enrollment_fixture(ctx.actor, user_id: ctx.person, state: :issued)
        {:ok, %{id: id}} = finish.(ctx.actor, enrollment, "before")
        {id, status}
      end

    for {id, status} <- ended, _twice <- 1..2 do
      before = events(id)
      assert cancel!(ctx, id) == answer(id, status)
      assert events(id) == before
      assert Repo.get!(Enrollment, id).reason == "before"
    end

    assert withdrawals() == []
  end

  test "a key answers a repeat with the first answer", ctx do
    %{"enrollment_id" => id} = mint!(ctx)
    key = %{"idempotency-key" => "cancel"}
    path = "/enrollments/#{id}"

    for replayed <- [[], ["true"]] do
      conn = call(ctx.owner, :delete, path, %{reason: "lost"}, key)
      assert json_response(conn, 200) == answer(id, "refused")
      assert Plug.Conn.get_resp_header(conn, "idempotency-replayed") == replayed
    end

    assert [_once] = withdrawals()

    assert %{"error" => "idempotency_key_reused"} =
             call!(ctx.owner, :delete, path, 422, %{reason: "stolen"}, key)
  end

  test "another tenant's, the platform's, and no enrolment at all are not found", ctx do
    %{"enrollment_id" => id} = mint!(ctx)
    used = enrollment_fixture(ctx.actor, user_id: ctx.person, state: :exchanged)
    platform = Actor.system(:test, network_id: Network.platform_id())
    gateways = enrollment_fixture(platform, machine_id: ctx.gateway.machine_id, state: :issued)
    stranger = credential!()

    for {credential, id} <- [
          {stranger, id},
          {stranger, used.id},
          {ctx.owner, gateways.id},
          {ctx.owner, UUIDv7.generate()},
          {ctx.owner, "x"}
        ],
        verb <- [:get, :delete] do
      assert call!(credential, verb, "/enrollments/#{id}", 404) == %{"error" => "not_found"}
    end

    for id <- [id, gateways.id], do: assert(Repo.get!(Enrollment, id).state == :issued)
    assert Repo.get!(Node, used.node_id).status == :active
  end
end
