defmodule SixnetAccounts.MailerTest do
  use SixnetAccounts.DataCase, async: true

  alias SixnetAccounts.Accounts
  alias SixnetAccounts.Mailer
  alias SixnetAccounts.Mailer.Smtp

  test "the sign-in mail goes to the canonical address, with its token in the fragment" do
    Accounts.request_link("Ada@Example.com", "account", "x")
    assert_receive {:email, mail}
    assert mail.to == [{"", "ada@example.com"}]
    assert mail.from == {"6net", "no-reply@6net.test"}
    assert mail.html_body == nil
    assert mail.text_body =~ ~r"http://localhost\S*/login/email#t=[\w-]{43}\s"
    assert mail.text_body =~ "15 minutes"
    refute mail.text_body =~ "?"
  end

  test "SMTP always uses TLS, and checks whom it is talking to" do
    starttls = Smtp.options("smtp://user%40x:p%3Aw@mail.example.com:2525")
    assert starttls[:relay] == "mail.example.com"
    assert {starttls[:port], starttls[:ssl], starttls[:tls]} == {2525, false, :always}

    assert {starttls[:auth], starttls[:username], starttls[:password]} ==
             {:always, "user@x", "p:w"}

    assert starttls[:tls_options][:verify] == :verify_peer
    assert starttls[:tls_options][:server_name_indication] == ~c"mail.example.com"

    implicit = Smtp.options("smtps://u:p@mail.example.com")
    assert {implicit[:port], implicit[:ssl]} == {465, true}
    assert implicit[:sockopts][:verify] == :verify_peer

    assert Smtp.options("smtp://mail.example.com")[:port] == 587
    assert Smtp.options("smtp://mail.example.com")[:auth] == :never
  end

  test "a bad SMTP_URL is refused without repeating its password" do
    for url <- ["http://u:hunter2@x", "mail.example.com", "smtp://", "smtp://hunter2@x"] do
      error = assert_raise ArgumentError, fn -> Smtp.options(url) end
      refute error.message =~ "hunter2"
    end
  end

  test "a failure is logged by its kind and code, never in the server's words" do
    refused = {:permanent_failure, ~c"192.0.2.1", "550 5.1.1 <ada@example.com> unknown\r\n"}
    assert Mailer.kind({:no_more_hosts, refused}) == "permanent_failure, 550"

    assert Mailer.kind({:no_more_hosts, {:permanent_failure, ~c"h", :auth_failed}}) ==
             "permanent_failure, auth_failed"

    assert Mailer.kind({:retries_exceeded, {:network_failure, ~c"h", {:error, :timeout}}}) ==
             "network_failure, timeout"

    assert Mailer.kind({:send, {:unexpected_response, ~c"h", ["ada@example.com"]}}) ==
             "unexpected_response, no status code"

    assert Mailer.kind({:no_more_hosts, {:permanent_failure, ~c"h", "ada@example.com"}}) ==
             "permanent_failure, no status code"

    assert Mailer.kind(:no_credentials) == "no_credentials"
    assert Mailer.kind({:options, "ada@example.com"}) == "options"
    assert Mailer.kind("ada@example.com") == "unknown"
  end
end
