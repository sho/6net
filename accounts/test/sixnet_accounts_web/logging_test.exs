defmodule SixnetAccountsWeb.LoggingTest do
  # It changes the level of every log.
  use SixnetAccountsWeb.ConnCase, async: false

  import ExUnit.CaptureLog

  test "neither the token, the address nor the session is logged", %{conn: conn} do
    level = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: level) end)
    test = self()

    log =
      capture_log(fn ->
        post(conn, "/login", %{"email" => "ada.secret@example.com"})
        token = token_from_mail!()
        signed_in = post(conn, "/login/email", %{"token" => token})
        send(test, {:secrets, [token, set_cookie(signed_in, "__Host-6net_session").value]})
      end)

    assert_receive {:secrets, secrets}
    requests = for line <- String.split(log, "\n"), line =~ "Parameters", do: line
    assert length(requests) >= 2
    assert log =~ "[FILTERED]"
    for secret <- secrets, do: refute(log =~ secret)
    for line <- requests, do: refute(line =~ "ada.secret")
  end
end
