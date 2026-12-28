defmodule SixnetAccountsWeb.NodeWithdrawalTest do
  # It changes the level of every log.
  use SixnetAccountsWeb.ConnCase, async: false

  import ExUnit.CaptureLog

  alias SixnetAccounts.Control.Answer
  alias SixnetAccounts.Control.Client
  alias SixnetAccounts.Control.State
  alias SixnetAccounts.Control.Verdict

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
    assert header(conn, "x-content-type-options") == "nosniff"
    assert header(conn, "cache-control") == "no-store"

    assert_received {:passed_on, sent, body}
    assert {sent.method, sent.request_path} == {"POST", @route}
    assert sent.host == "control.test"
    assert Jason.decode!(body) == %{"node_id" => @node_id, "credential" => @credential}
    # A node's withdrawal is the node's, not this tenant's.
    assert get_req_header(sent, "authorization") == []
    assert get_req_header(sent, "idempotency-key") == []
    # An answer is asked for as it is, not packed.
    assert get_req_header(sent, "accept-encoding") == ["identity"]
    refute_received {:passed_on, _conn, _body}
  end

  test "whatever the control plane answers comes back with its status and body as they were" do
    for {status, body, type} <- [
          {401, ~s({"error":"unauthorized"}), "application/json; charset=utf-8"},
          {429, ~s({"error":"rate_limited"}), "application/json"},
          {503, ~s({"error":"revocation_unavailable"}), "Application/JSON; charset=utf-8"},
          {403, ~s({"error":"unknown_peer","detail":"said  as it was"}), "application/json"},
          {500, "", "application/json"}
        ] do
      control_says(status, body, [{"content-type", type}])
      conn = leave(from_address(build_conn(), "192.0.2.#{status - 400 + 1}"))

      assert {conn.status, conn.resp_body} == {status, body}
      # Ours, whatever it said of its own.
      assert header(conn, "content-type") == "application/json; charset=utf-8"
      assert header(conn, "x-content-type-options") == "nosniff"
    end
  end

  # This is the address people sign in at. What something at the control
  # plane's address says in another form is not served from it.
  test "an answer that is not JSON is not passed on" do
    page = ~s(<html><script>document.location="https://elsewhere.test"</script></html>)

    for {headers, body} <- [
          {[{"content-type", "text/html; charset=utf-8"}], page},
          {[{"content-type", "text/plain"}], ~s({"status":"revoked"})},
          {[{"content-type", "text/html"}, {"x-content-type-options", "nosniff"}], page},
          {[{"content-type", "application/jsonp"}], page},
          {[{"content-type", "image/svg+xml"}], page}
        ] do
      control_says(200, body, headers)
      conn = leave()

      assert json_response(conn, 503) == %{"error" => "revocation_unavailable"}
      refute conn.resp_body =~ "script"
    end

    # No content type at all.
    Req.Test.stub(Client, &Plug.Conn.send_resp(&1, 200, ~s({"status":"revoked"})))
    assert json_response(leave(), 503) == %{"error" => "revocation_unavailable"}
  end

  # Unpacked, a few bytes can be made into as many as the sender likes.
  test "an answer that comes compressed is not unpacked, and is not passed on" do
    for packed <- [
          :zlib.gzip(~s({"status":"revoked"})),
          :zlib.gzip(String.duplicate("0", 4_000_000))
        ] do
      assert byte_size(packed) < 4_096

      control_says(200, packed, [
        {"content-type", "application/json"},
        {"content-encoding", "gzip"}
      ])

      assert json_response(leave(), 503) == %{"error" => "revocation_unavailable"}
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

  # A pause says that what answers at the control plane's address is not
  # known to be the control plane as we left it. A wrong host can answer in
  # any of the ways that pause, so no pause lets a node's credential through.
  describe "while the service is paused, whatever for," do
    test "nothing is sent, and leave is told to come back" do
      {:pause, unrecognised} =
        Verdict.decide(:other, {:ok, %Answer{status: 200, body: nil}}, fn _body -> true end, %{})

      {:pause, refused} =
        Verdict.decide(:other, {:ok, %Answer{status: 401, body: %{}}}, fn _body -> true end, %{})

      reasons = [
        unrecognised,
        unrecognised <> ", for device_remove 0193a000-0000-7000-8000-0000000000bb",
        refused,
        "the credential was refused (403)",
        "the credential was refused (401) while enrolling",
        "something we know of was not found",
        "something we know of was not found, for device_remove 0193a000-0000-7000-8000-0000000000bb",
        "a network we know of was not found",
        "the events cursor is unknown (410)",
        "the last event read has changed",
        "the last event read is gone",
        "the credential names another tenant",
        "an operator is looking"
      ]

      assert unrecognised == "an answer was not recognised"
      assert refused == "the credential was refused (401)"

      for {reason, n} <- Enum.with_index(reasons, 1) do
        Repo.delete_all("control_state")
        # It would say yes, if it were asked.
        control_says(200, ~s({"status":"revoked"}))
        State.pause(reason)

        # Each from an address of its own: the count of callers is not this
        # test's subject.
        conn = leave(from_address(build_conn(), "192.0.2.#{n}"))

        assert json_response(conn, 503) == %{"error" => "revocation_unavailable"}, reason
        assert get_resp_header(conn, "retry-after") == ["300"], reason
        refute_received {:passed_on, _conn, _body}, reason
      end
    end

    test "and it is sent again once the service has been resumed" do
      control_says(200, ~s({"status":"revoked"}))
      State.pause("the credential was refused (401)")
      assert leave().status == 503
      refute_received {:passed_on, _conn, _body}

      Repo.delete_all("control_state")
      assert leave().status == 200
      assert_received {:passed_on, _conn, _body}
    end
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

      control_says(200, String.duplicate("x", 4_096))
      assert leave(from_address(build_conn(), "192.0.2.9")).status == 200
    end

    # Over a real connection, where a body arrives in pieces: the reading
    # stops at the first piece that is too many, and the rest is never taken.
    test "a body with no end is not read to its end" do
      {:ok, listening} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(listening)
      piece = String.duplicate("x", 65_536)
      pieces = 1_024

      server =
        Task.async(fn ->
          {:ok, socket} = :gen_tcp.accept(listening, 5_000)
          {:ok, _request} = :gen_tcp.recv(socket, 0, 5_000)

          :ok =
            :gen_tcp.send(
              socket,
              "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\n" <>
                "content-length: #{pieces * byte_size(piece)}\r\n\r\n"
            )

          Enum.reduce_while(1..pieces, 0, fn _n, sent ->
            case :gen_tcp.send(socket, piece) do
              :ok -> {:cont, sent + byte_size(piece)}
              {:error, _closed} -> {:halt, sent}
            end
          end)
        end)

      settings = Application.fetch_env!(:sixnet_accounts, Client)
      on_exit(fn -> Application.put_env(:sixnet_accounts, Client, settings) end)

      Application.put_env(
        :sixnet_accounts,
        Client,
        settings |> Keyword.delete(:plug) |> Keyword.put(:base_url, "http://127.0.0.1:#{port}")
      )

      {microseconds, conn} = :timer.tc(fn -> leave() end)

      assert json_response(conn, 503) == %{"error" => "revocation_unavailable"}
      # Given up at once, not when the time for an answer ran out.
      assert microseconds < 2_000_000
      # What the sender got rid of is what the connection's buffers held.
      assert Task.await(server, 10_000) < div(pieces * byte_size(piece), 4)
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
