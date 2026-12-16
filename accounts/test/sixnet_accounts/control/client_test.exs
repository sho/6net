defmodule SixnetAccounts.Control.ClientTest do
  use SixnetAccounts.DataCase, async: false

  alias SixnetAccounts.Control.Answer
  alias SixnetAccounts.Control.Client

  @put %{method: :put, path: "/networks/n", body: %{"name" => "Zoë"}, key: "k"}

  test "a changing call cannot be made without a key" do
    ControlStub.expect_silence()
    assert_raise FunctionClauseError, fn -> apply(Client, :call, [Map.delete(@put, :key)]) end
  end

  test "the actor is named when there is one, and otherwise it is the tenant" do
    ControlStub.answer_with(fn _call -> {200, %{}} end)
    Client.call(Map.put(@put, :actor, %{"kind" => "user", "id" => "p", "display" => "Zoë"}))
    Client.call(Map.put(@put, :actor, nil))
    assert [%{actor: zoe, body: %{"name" => "Zoë"}}, %{actor: nobody}] = ControlStub.full_calls()
    assert zoe == %{kind: "user", id: "p", display: "Zoë"}
    assert nobody == %{kind: nil, id: nil, display: nil}
  end

  test "a redirect is an answer and is not followed, so the credential goes nowhere else" do
    Req.Test.stub(Client, fn conn ->
      conn
      |> Plug.Conn.put_resp_header("location", "http://elsewhere.test/")
      |> Plug.Conn.send_resp(307, "")
    end)

    assert {:ok, %Answer{status: 307, body: nil}} = Client.call(@put)
  end

  test "a call that takes too long has no answer, however the time was spent" do
    ControlStub.configure(timeout_ms: 50)

    ControlStub.answer_with(fn _call ->
      Process.sleep(5_000)
      :ok
    end)

    {microseconds, result} = :timer.tc(fn -> Client.call(@put) end)
    assert result == {:error, :no_answer}
    assert microseconds < 1_000_000
  end

  test "a server that drips its answer over a real connection is cut off too" do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)

    server =
      spawn_link(fn ->
        {:ok, socket} = :gen_tcp.accept(listener)
        :gen_tcp.send(socket, "HTTP/1.1 200 OK\r\ncontent-length: 1000\r\n\r\n")
        for _n <- 1..100, do: :gen_tcp.send(socket, "x") && Process.sleep(20)
      end)

    ControlStub.configure(base_url: "http://127.0.0.1:#{port}/", timeout_ms: 200, plug: nil)
    assert Client.call(@put) == {:error, :no_answer}
    Process.unlink(server)
    Process.exit(server, :kill)
  end

  test "nobody listening is no answer" do
    ControlStub.configure(base_url: "http://127.0.0.1:1", plug: nil)
    assert Client.call(@put) == {:error, :no_answer}
  end

  test "a mistake in a call is raised to its caller" do
    ControlStub.answer_with(fn _call -> :ok end)
    assert_raise Protocol.UndefinedError, fn -> Client.call(%{@put | body: %{"x" => self()}}) end
  end
end
