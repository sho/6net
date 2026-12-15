defmodule SixnetWeb.Api.IdempotencyTest do
  @moduledoc "`Idempotency-Key` on the control API: a retry after a lost reply."

  use SixnetWeb.ConnCase, async: true

  import SixnetWeb.ApiHelpers

  alias Sixnet.Idempotency.Key
  alias Sixnet.Overlay.Enrollment
  alias Sixnet.Overlay.NodeServiceEvent
  alias Sixnet.Overlay.ReachGrantEvent
  alias Sixnet.Repo

  setup do
    platform!()
    credential = credential!()
    network = network!(credential)
    %{credential: credential, network: network, base: "/networks/#{network}"}
  end

  defp key(key), do: %{"idempotency-key" => key}
  defp replayed?(conn), do: get_resp_header(conn, "idempotency-replayed") == ["true"]

  test "a repeat is answered with the first answer and changes nothing", ctx do
    from = machine_node!(ctx.credential, ctx.network)
    to = machine_node!(ctx.credential, ctx.network)
    service = service!(ctx.credential, ctx.network, to, 8080)
    body = %{node_id: from, service_id: service, expires_at: in_an_hour()}
    send = fn -> call(ctx.credential, :post, ctx.base <> "/reach", body, key("grant-1")) end

    first = send.()
    assert %{"id" => id, "status" => "active"} = json_response(first, 201)
    refute replayed?(first)

    # The path has since been revoked. A retry of the grant, arriving late,
    # must not open it again.
    call!(ctx.credential, :delete, "#{ctx.base}/reach/#{id}", 200)
    events = Repo.aggregate(ReachGrantEvent, :count)

    again = send.()
    assert {again.status, again.resp_body} == {first.status, first.resp_body}
    assert replayed?(again)
    assert Repo.aggregate(ReachGrantEvent, :count) == events

    assert %{"status" => "revoked"} =
             call!(ctx.credential, :get, "#{ctx.base}/reach/#{id}", 200)

    # Without the key the same call is a new decision.
    assert %{"id" => ^id, "status" => "active"} =
             call!(ctx.credential, :post, ctx.base <> "/reach", 201, body)
  end

  test "the order of a body's keys does not make it another call", ctx do
    path = "/api/v1/networks/#{id = UUIDv7.generate()}"

    send = fn body ->
      build_conn()
      |> put_req_header("authorization", "Bearer " <> ctx.credential)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("idempotency-key", "n")
      |> put(path, body)
    end

    slug = "net-#{System.unique_integer([:positive])}"
    assert %{"id" => ^id} = json_response(send.(~s({"name":"N","slug":"#{slug}"})), 201)
    # 201 again and not the 200 of a rename: it is the first answer.
    again = send.(~s({"slug":"#{slug}","name":"N"}))
    assert json_response(again, 201)
    assert replayed?(again)
  end

  test "the key with any other call is refused, and that call does nothing", ctx do
    node = machine_node!(ctx.credential, ctx.network)
    path = &"#{ctx.base}/nodes/#{node}/services/#{&1}"
    call!(ctx.credential, :put, path.(8080), 200, %{kind: "api"}, key("k"))
    events = Repo.aggregate(NodeServiceEvent, :count)

    person = member!(ctx.credential, ctx.network)

    for {method, path, body, headers} <- [
          {:put, path.(8080), %{kind: "db"}, %{}},
          {:put, path.(8081), %{kind: "api"}, %{}},
          {:put, path.(8080) <> "?x=1", %{kind: "api"}, %{}},
          {:put, path.(8080), %{kind: "api"}, acting(person)},
          {:delete, "#{ctx.base}/nodes/#{node}", %{kind: "api"}, %{}}
        ] do
      assert %{"error" => "idempotency_key_reused"} =
               call!(ctx.credential, method, path, 422, body, Map.merge(headers, key("k")))
    end

    assert Repo.aggregate(NodeServiceEvent, :count) == events
    assert %{"status" => "active"} = call!(ctx.credential, :get, "#{ctx.base}/nodes/#{node}", 200)
  end

  test "a refused call leaves its key free", ctx do
    node = machine_node!(ctx.credential, ctx.network)
    %{"id" => id} = declare = declare!(ctx, node)
    assert declare["state"] == "declared"

    exit = fn status ->
      call!(ctx.credential, :put, "#{ctx.base}/exit", status, %{service_id: id}, key("e"))
    end

    assert %{"error" => "service_not_selectable"} = exit.(409)
    call!(ctx.credential, :put, "#{ctx.base}/services/#{id}/approval", 200)
    assert %{"selected_service_id" => ^id} = exit.(200)
  end

  defp declare!(ctx, node) do
    path = "#{ctx.base}/nodes/#{node}/services/8443"
    call!(ctx.credential, :put, path, 200, %{kind: "egress"})
  end

  test "an enrolment is minted once, and its join material is not stored readable", ctx do
    machine = machine!(ctx.credential, ctx.network)
    path = "#{ctx.base}/subjects/#{machine}/enrollments"

    first = call(ctx.credential, :post, path, %{}, key("enrol"))
    assert %{"enrollment" => _material} = json_response(first, 201)
    minted = Repo.aggregate(Enrollment, :count)

    again = call(ctx.credential, :post, path, %{}, key("enrol"))
    assert replayed?(again)
    assert again.resp_body == first.resp_body
    assert Repo.aggregate(Enrollment, :count) == minted

    %{rows: [[stored]]} =
      Repo.query!("SELECT response_body FROM idempotency_keys WHERE key = 'enrol'")

    assert is_binary(stored)
    refute stored =~ "hskey-auth"
    assert first.resp_body =~ "hskey-auth"

    # With another key it is another enrolment.
    other = call(ctx.credential, :post, path, %{}, key("enrol-2"))
    assert json_response(other, 201)
    assert Repo.aggregate(Enrollment, :count) == minted + 1
  end

  test "a person's enrolment is minted once too", ctx do
    person = member!(ctx.credential, ctx.network)
    path = "#{ctx.base}/members/#{person}/enrollments"
    first = call(ctx.credential, :post, path, %{label: "laptop"}, key("p"))
    assert json_response(first, 201)
    again = call(ctx.credential, :post, path, %{label: "laptop"}, key("p"))
    assert replayed?(again)
    assert again.resp_body == first.resp_body
  end

  test "an enrolment the head refused leaves its key free", ctx do
    machine = machine!(ctx.credential, ctx.network)
    path = "#{ctx.base}/subjects/#{machine}/enrollments"

    Req.Test.stub(Sixnet.Overlay.Head.Client, &send_resp(&1, 500, "{}"))
    assert call(ctx.credential, :post, path, %{}, key("enrol")).status == 503
    refute Repo.get_by(Key, key: "enrol")
  end

  test "two tenants may use the same key", ctx do
    other = credential!()
    id = UUIDv7.generate()

    for {credential, id, label} <- [{ctx.credential, id, "A"}, {other, UUIDv7.generate(), "B"}] do
      conn = call(credential, :put, "/people/#{id}", %{label: label}, key("same"))
      assert %{"label" => ^label} = json_response(conn, 200)
      refute replayed?(conn)
    end
  end

  test "a key that is no key is refused, and a read ignores one", ctx do
    path = "/people/#{UUIDv7.generate()}"

    for key <- ["", "with space", String.duplicate("k", 256), "é"] do
      assert %{"error" => "invalid_idempotency_key"} =
               call!(ctx.credential, :put, path, 422, %{label: "P"}, key(key))
    end

    for _twice <- 1..2 do
      refute ctx.credential |> call(:get, ctx.base, %{}, key("read")) |> replayed?()
    end

    refute Repo.get_by(Key, key: "read")
  end

  # Every route that changes something, by the router: a controller that did
  # not go through `SixnetWeb.Api.Reply` would ignore the header.
  test "every changing route takes a key" do
    for %{path: "/api/v1" <> _, plug: controller, verb: verb} <- SixnetWeb.Router.__routes__(),
        verb != :get do
      assert {:action, 2} in controller.__info__(:functions)
      assert controller in [SixnetWeb.Api.RosterController, SixnetWeb.Api.PolicyController]
    end
  end
end
