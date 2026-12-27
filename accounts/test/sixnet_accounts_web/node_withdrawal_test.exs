defmodule SixnetAccountsWeb.NodeWithdrawalTest do
  # It changes the level of every log.
  use SixnetAccountsWeb.ConnCase, async: false

  import ExUnit.CaptureLog

  alias SixnetAccounts.Control.Client
  alias SixnetAccounts.Control.State

  @route "/overlay/self/revoke"
  @node_id "0193a000-0000-7000-8000-0000000000aa"
  @credential "a-node-credential-that-must-not-be-kept-1234"

  defp leave(conn \\ build_conn(), body \\ %{"node_id" => @node_id, "credential" => @credential}) do
    conn
    |> put_req_header("content-type", "application/json")
    |> post(@route, Jason.encode!(body))
  end

  # The control plane, answering with exactly these bytes.
  defp control_says(
         status,
         body,
         headers \\ [{"content-type", "application/json; charset=utf-8"}]
       ) do
    test = self()

    Req.Test.stub(Client, fn conn ->
      {:ok, sent, conn} = read_body(conn)
      send(test, {:passed_on, conn, sent})

      headers
      |> Enum.reduce(conn, fn {name, value}, conn -> put_resp_header(conn, name, value) end)
      |> send_resp(status, body)
    end)
  end

  test "the withdrawal is passed on to the control plane's own route, with nothing of ours" do
    control_says(200, ~s({"status":"revoked"}))

    conn = leave()

    assert conn.status == 200
    assert conn.resp_body == ~s({"status":"revoked"})
    assert header(conn, "content-type") == "application/json; charset=utf-8"
    assert header(conn, "cache-control") == "no-store"

    assert_received {:passed_on, sent, body}
    assert {sent.method, sent.request_path} == {"POST", @route}
    assert sent.host == "control.test"
    assert Jason.decode!(body) == %{"node_id" => @node_id, "credential" => @credential}
    # A node's withdrawal is the node's, not this tenant's.
    assert get_req_header(sent, "authorization") == []
    assert get_req_header(sent, "idempotency-key") == []
    refute_received {:passed_on, _conn, _body}
  end

  test "whatever the control plane answers comes back with its status and body as they were" do
    for {status, body} <- [
          {401, ~s({"error":"unauthorized"})},
          {429, ~s({"error":"rate_limited"})},
          {503, ~s({"error":"revocation_unavailable"})},
          {403, ~s({"error":"unknown_peer","detail":"said  as it was"})},
          {500, "not json at all"}
        ] do
      control_says(status, body, [{"content-type", "text/plain"}])
      conn = leave(from_address(build_conn(), "192.0.2.#{status - 400 + 1}"))

      assert {conn.status, conn.resp_body} == {status, body}
      assert header(conn, "content-type") == "text/plain"
    end
  end

  test "nobody is signed in, and nothing here is read or changed" do
    control_says(200, ~s({"status":"revoked"}))
    account = account!()
    before = Repo.all(from(d in "devices", select: d.node_id))

    conn = leave()

    assert conn.status == 200
    assert Repo.all(from(d in "devices", select: d.node_id)) == before
    assert Repo.reload!(account).state == :active
  end

  test "it is passed on while the service is paused: the pause holds back what this service asks" do
    control_says(200, ~s({"status":"revoked"}))
    State.pause("an operator is looking")

    assert leave().status == 200
    assert_received {:passed_on, _conn, _body}
  end

  describe "when the control plane gives no answer, leave is told so and removes nothing" do
    test "a lost connection" do
      Req.Test.stub(Client, &Req.Test.transport_error(&1, :econnrefused))
      conn = leave()

      assert {conn.status, json_response(conn, 503)} ==
               {503, %{"error" => "revocation_unavailable"}}
    end

    test "a redirect, which is not followed" do
      control_says(307, "", [{"location", "https://elsewhere.test/overlay/self/revoke"}])

      conn = leave()

      assert json_response(conn, 503) == %{"error" => "revocation_unavailable"}
      assert header(conn, "location") == nil
      assert_received {:passed_on, sent, _body}
      assert sent.host == "control.test"
      refute_received {:passed_on, _conn, _body}
    end

    test "a body longer than any answer is" do
      control_says(200, String.duplicate("x", 4_097))
      assert json_response(leave(), 503) == %{"error" => "revocation_unavailable"}
    end

    test "something that goes wrong in the request" do
      Req.Test.stub(Client, fn _conn -> raise "boom" end)
      assert capture_log(fn -> assert json_response(leave(), 503) end) =~ "could not be passed on"
    end
  end

  test "what is not a node id and a credential is refused as the control plane refuses it, unasked" do
    ControlStub.expect_silence()

    for body <- [
          %{},
          %{"node_id" => @node_id},
          %{"credential" => @credential},
          %{"node_id" => "", "credential" => @credential},
          %{"node_id" => @node_id, "credential" => ""},
          %{"node_id" => [@node_id], "credential" => @credential},
          %{"node_id" => @node_id, "credential" => %{"is" => @credential}},
          %{"node_id" => String.duplicate("a", 65), "credential" => @credential},
          %{"node_id" => @node_id, "credential" => String.duplicate("a", 513)}
        ] do
      assert json_response(leave(build_conn(), body), 401) == %{"error" => "unauthorized"}
    end

    # None of them counted against the caller.
    assert Repo.aggregate(from(h in "rate_hits"), :count) == 0
  end

  test "a body too long to be read is not read" do
    ControlStub.expect_silence()
    long = %{"node_id" => @node_id, "credential" => String.duplicate("a", 64_001)}

    assert_error_sent 413, fn -> leave(build_conn(), long) end
  end

  test "one caller is passed on ten times in ten minutes, and another caller still is" do
    control_says(401, ~s({"error":"unauthorized"}))
    caller = from_address(build_conn(), "198.51.100.7")

    for _ <- 1..10, do: assert(leave(caller).status == 401)

    refused = leave(caller)
    assert json_response(refused, 429) == %{"error" => "rate_limited"}
    assert String.to_integer(header(refused, "retry-after")) in 1..600

    passed = for {:passed_on, _conn, _body} <- messages(), do: :passed
    assert length(passed) == 10

    assert leave(from_address(build_conn(), "198.51.100.8")).status == 401
  end

  test "the credential is in no log, whatever happens to the request" do
    level = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: level) end)

    log =
      capture_log(fn ->
        control_says(200, ~s({"status":"revoked"}))
        assert leave().status == 200

        control_says(500, "broken")
        assert leave().status == 500

        Req.Test.stub(Client, &Req.Test.transport_error(&1, :timeout))
        assert leave().status == 503

        # A failure that carries what it was given.
        Req.Test.stub(Client, fn conn ->
          {:ok, sent, _conn} = read_body(conn)
          raise ArgumentError, "could not send #{sent}"
        end)

        assert leave().status == 503

        too_long = %{"node_id" => String.duplicate("n", 65), "credential" => @credential}
        assert leave(build_conn(), too_long).status == 401
      end)

    assert log =~ "could not be passed on: ArgumentError"
    refute log =~ @credential
    refute log =~ "must-not-be-kept"

    assert Phoenix.Logger.filter_values(%{"node_id" => @node_id, "credential" => @credential}) ==
             %{"node_id" => @node_id, "credential" => "[FILTERED]"}
  end

  defp messages do
    receive do
      message -> [message | messages()]
    after
      0 -> []
    end
  end
end
