defmodule SixnetAccountsWeb.PagesTest do
  use SixnetAccountsWeb.ConnCase, async: false

  import ExUnit.CaptureLog

  alias SixnetAccounts.Control
  alias SixnetAccounts.Control.State
  alias SixnetAccounts.Orgs

  describe "home" do
    setup %{conn: conn} do
      conn = sign_in(conn, "ada@example.com")
      %{conn: conn, account: account!("ada@example.com")}
    end

    test "shows the personal organisation, before it has a network", %{
      conn: conn,
      account: account
    } do
      ControlStub.expect_silence()
      page = conn |> get("/") |> html_response(200)
      assert page =~ "<h1>Ada</h1>"
      assert page =~ Orgs.personal(account).slug
      assert page =~ "Ready for your first device"
      refute page =~ "Addresses"
    end

    test "follows its network to being in force", %{conn: conn, account: account} do
      org = request_network!(account)
      assert conn |> get("/") |> html_response(200) =~ "Saved, taking effect."
      ControlStub.answer_with(fn _call -> :ok end)
      assert Control.deliver([org.id]) == :in_force
      page = conn |> get("/") |> html_response(200)
      assert page =~ "Active."
      assert page =~ ControlStub.prefix(org.id)
    end

    test "offers to copy the prefix, with a button only the page's own script shows", %{
      conn: conn,
      account: account
    } do
      org = request_network!(account)
      ControlStub.answer_with(fn _call -> :ok end)
      assert Control.deliver([org.id]) == :in_force
      prefix = ControlStub.prefix(org.id)

      page = conn |> get("/") |> html_response(200)
      assert page =~ ~s(<script src="/ui.js" defer></script>)

      assert page =~
               ~r/<button type="button" class="copy" data-copy="#{Regex.escape(prefix)}" aria-label="[^"]+" hidden>/

      script = conn |> get("/ui.js") |> response(200)
      assert script =~ "navigator.clipboard.writeText"
      assert script =~ "button.hidden = false"
      refute script =~ "innerHTML"
    end

    test "is a wide console, and says where it is in the top bar", %{conn: conn} do
      ControlStub.expect_silence()
      home = conn |> get("/") |> html_response(200)
      assert home =~ ~s(<body class="shell-console">)
      assert home =~ ~s(<a href="/" aria-current="page">Overview</a>)

      account = conn |> get("/account") |> html_response(200)
      assert account =~ ~s(<a href="/account" aria-current="page">Account</a>)
      refute account =~ ~s(<a href="/" aria-current="page">)
    end

    test "says when a change is not in effect, and works while paused", %{
      conn: conn,
      account: account
    } do
      request_network!(account)
      capture_log(fn -> State.pause("a private reason") end)
      page = conn |> get("/") |> html_response(200)
      assert page =~ "Saved, not in effect yet."
      refute page =~ "a private reason"
    end

    test "escapes what a person chose", %{account: account} do
      org = Orgs.personal(account)
      org |> Ecto.Changeset.change(name: "<b>x") |> Repo.update!()
      page = build_conn() |> sign_in("ada@example.com") |> get("/") |> html_response(200)
      assert page =~ "&lt;b&gt;x"
      refute page =~ "<b>x"
    end
  end

  describe "health" do
    test "healthz answers whoever asks", %{conn: conn} do
      assert conn |> get("/healthz") |> json_response(200) == %{"status" => "ok"}
    end

    test "readyz fails while paused, and healthz does not", %{conn: conn} do
      assert conn |> get("/readyz") |> json_response(200) == %{
               "status" => "ok",
               "oldest_removal_seconds" => nil,
               "stopped_lanes" => 0,
               "unconfirmed_device_expiries" => 0,
               "lapsed_unconfirmed_device_expiries" => 0
             }

      capture_log(fn -> State.pause("a private reason") end)
      paused = get(conn, "/readyz")
      assert %{"status" => "paused"} = json_response(paused, 503)
      refute paused.resp_body =~ "private"
      assert conn |> get("/healthz") |> json_response(200)
    end

    test "readyz says how old the oldest removal is", %{conn: conn} do
      {account, org} = networked!()
      command = remove!(org, account)
      age(command, [:inserted_at], 90)
      assert %{"oldest_removal_seconds" => seconds} = conn |> get("/readyz") |> json_response(200)
      assert seconds in 90..95
    end
  end

  test "the mark escapes the class it is given" do
    html =
      ~S|"><script>alert(1)</script>|
      |> SixnetAccountsWeb.UI.mark()
      |> Phoenix.HTML.safe_to_string()

    assert html =~ ~S|<svg class="&quot;&gt;&lt;script&gt;alert(1)&lt;/script&gt;"|
    refute html =~ "<script>"
  end

  test "the mark draws without its stylesheet" do
    html = SixnetAccountsWeb.UI.mark() |> Phoenix.HTML.safe_to_string()

    assert html =~
             ~S|12 9" stroke="currentColor" stroke-width="2.75" stroke-linecap="round" stroke-linejoin="round"/>|

    assert html =~ ~S|r="2.1" fill="#ea580c"/>|
    refute html =~ "style="
  end

  test "signing in is a focused card", %{conn: conn} do
    page = conn |> get("/login") |> html_response(200)
    assert page =~ ~s(<body class="shell-auth">)
    assert page =~ ~s(<link rel="icon" type="image/svg+xml" href="/favicon.svg?v=2">)
    assert page =~ ~s(<link rel="stylesheet" href="/app.css?v=3">)
    refute page =~ "aria-current"

    icon = get(conn, "/favicon.svg")
    assert response(icon, 200) =~ "<svg"
    assert List.first(get_resp_header(icon, "content-type")) =~ "image/svg+xml"
  end

  test "an address with nothing at it shows the error page", %{conn: conn} do
    page = conn |> get("/nothing") |> html_response(404)
    assert page =~ "There is nothing at this address."
  end
end
