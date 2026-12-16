defmodule SixnetAccountsWeb.LoginTest do
  use SixnetAccountsWeb.ConnCase, async: true

  alias SixnetAccounts.Accounts
  alias SixnetAccounts.Accounts.EmailToken
  alias SixnetAccounts.Accounts.Session

  @session "__Host-6net_session"
  @browser "__Host-6net_browser"

  describe "asking for a link" do
    test "says the same whether or not the address has an account", %{conn: conn} do
      account!("ada@example.com")
      known = conn |> post("/login", %{"email" => "ada@example.com"}) |> html_response(200)
      unknown = conn |> post("/login", %{"email" => "bob@example.com"}) |> html_response(200)
      assert known == unknown
      assert known =~ "If that address can receive mail, we sent a link."
    end

    test "with something that is not an address sends nothing", %{conn: conn} do
      for email <- ["nonsense", "", "a@example.com, b@example.com"] do
        assert conn |> post("/login", %{"email" => email}) |> html_response(422) =~
                 "not an email address"
      end

      assert conn |> post("/login", %{"email" => %{"x" => "y"}}) |> html_response(422)
      assert conn |> post("/login", %{}) |> html_response(422)
      refute_receive {:email, _mail}, 20
    end

    test "too often is 429, with when to try again", %{conn: conn} do
      for _n <- 1..5, do: post(conn, "/login", %{"email" => "ada@example.com"})
      refused = post(conn, "/login", %{"email" => "ada@example.com"})
      assert html_response(refused, 429) =~ "Too many tries"
      assert String.to_integer(header(refused, "retry-after")) in 3_500..3_600
    end

    test "is counted by the caller's address, and an IPv6 caller has one /64", %{conn: conn} do
      for n <- 1..20 do
        conn = from_address(conn, "2001:db8:1:2::#{n}")
        assert post(conn, "/login", %{"email" => unique_email()}).status == 200
      end

      ask = fn address ->
        post(from_address(conn, address), "/login", %{"email" => unique_email()}).status
      end

      assert ask.("2001:db8:1:2:aaaa::1") == 429
      assert ask.("2001:db8:1:3::1") == 200
    end
  end

  describe "opening a link" do
    test "does not use it up, however often and by whomever it is opened", %{conn: conn} do
      token = link!("ada@example.com")

      for _scanner <- 1..3 do
        page = get(conn, "/login/email")

        assert html_response(page, 200) =~
                 ~s(<form id="use-link" method="post" action="/login/email">)

        refute page.resp_cookies[@session]
        # A fragment is never sent, but some scanners rewrite links.
        assert get(conn, "/login/email?t=#{token}&token=#{token}").status == 200
        assert head(conn, "/login/email?token=#{token}").status == 200
      end

      assert [%{used_at: nil, cancelled_at: nil}] = Repo.all(EmailToken)
      assert Repo.aggregate(Session, :count) == 0

      signed_in = post(conn, "/login/email", %{"token" => token})
      assert redirected_to(signed_in) == "/"
      assert [%{used_at: used}] = Repo.all(EmailToken)
      assert used
    end

    test "works once, in one browser", %{conn: conn} do
      token = link!("ada@example.com")
      assert conn |> post("/login/email", %{"token" => token}) |> redirected_to() == "/"
      again = post(build_conn(), "/login/email", %{"token" => token})
      assert html_response(again, 422) =~ "does not work any more"
      refute again.resp_cookies[@session]
    end

    test "with nothing in the form, or nonsense, signs nobody in", %{conn: conn} do
      for params <- [%{}, %{"token" => ""}, %{"token" => ["a"]}, %{"token" => "nonsense"}] do
        assert conn |> post("/login/email", params) |> html_response(422)
      end
    end

    test "to a closed account says so", %{conn: conn} do
      state!(account!("ada@example.com"), :closed)
      refused = post(conn, "/login/email", %{"token" => link!("ada@example.com")})
      assert html_response(refused, 403) =~ "This account is closed."
      refute refused.resp_cookies[@session]
    end
  end

  describe "where to go afterwards" do
    test "is one of our pages by name", %{conn: conn} do
      assert conn |> get("/login?return_to=account") |> html_response(200) =~
               ~s(name="return_to" value="account")

      post(conn, "/login", %{"email" => "ada@example.com", "return_to" => "account"})
      signed_in = post(conn, "/login/email", %{"token" => token_from_mail!()})
      assert redirected_to(signed_in) == "/account"
    end

    test "is never anywhere else", %{conn: conn} do
      for {evil, n} <-
            Enum.with_index([
              "https://evil.example",
              "//evil.example",
              "/\\evil.example",
              "/account",
              "/account/../../evil",
              "javascript:alert(1)",
              "account ",
              "Account",
              "",
              %{"a" => "b"},
              ["account"]
            ]) do
        page = conn |> get("/login", %{"return_to" => evil}) |> html_response(200)
        assert page =~ ~s(name="return_to" value="home")
        refute page =~ "evil"

        email = "person#{n}@example.com"

        conn
        |> from_address("192.0.2.#{n + 1}")
        |> post("/login", %{"email" => email, "return_to" => evil})

        # Nor by way of the last form.
        signed_in =
          post(conn, "/login/email", %{"token" => token_from_mail!(), "return_to" => evil})

        assert redirected_to(signed_in) == "/"
      end
    end

    test "survives nothing that was put in the database by other means", %{conn: conn} do
      token = link!("ada@example.com")
      Repo.update_all(EmailToken, set: [return_to: "https://evil.example"])
      assert conn |> post("/login/email", %{"token" => token}) |> redirected_to() == "/"
    end

    test "is remembered for somebody who has to sign in first", %{conn: conn} do
      assert conn |> get("/account") |> redirected_to() == "/login?return_to=account"
      assert conn |> get("/") |> redirected_to() == "/login?return_to=home"
    end

    test "is at once for somebody who is signed in", %{conn: conn} do
      assert conn |> sign_in() |> get("/login?return_to=account") |> redirected_to() == "/account"
    end
  end

  describe "the session cookie" do
    test "can be set and read only by us, over TLS", %{conn: conn} do
      signed_in = post(conn, "/login/email", %{"token" => link!(unique_email())})
      cookie = set_cookie(signed_in, @session)
      assert %{secure: true, http_only: true, same_site: "Lax", path: "/"} = cookie
      assert cookie.max_age == 60 * 86_400
      refute Map.has_key?(cookie, :domain)

      written = signed_in |> get_resp_header("set-cookie") |> Enum.find(&(&1 =~ @session))
      assert written =~ "secure" and written =~ "HttpOnly" and written =~ "SameSite=Lax"
      refute written =~ "domain"

      browser = conn |> get("/login") |> set_cookie(@browser)
      assert %{secure: true, http_only: true, same_site: "Lax", path: "/"} = browser
    end

    test "is new with each sign-in, and the one before it in this browser ends", %{conn: conn} do
      first = sign_in(conn, "ada@example.com")
      old = fetch_cookies(first).cookies[@session]
      assert Accounts.session(old)
      second = post(first, "/login/email", %{"token" => link!("ada@example.com")})
      assert set_cookie(second, @session).value != old
      assert Accounts.session(old) == nil
    end
  end

  describe "signing out" do
    test "ends this session and no other", %{conn: conn} do
      here = sign_in(conn, "ada@example.com")
      there = sign_in(build_conn(), "ada@example.com")
      out = post(here, "/logout")
      assert redirected_to(out) == "/login"
      assert set_cookie(out, @session).max_age == 0

      # Nor does the old cookie work if it was kept.
      assert here |> get("/") |> redirected_to() =~ "/login"
      assert there |> get("/") |> html_response(200)
    end

    test "everywhere ends them all", %{conn: conn} do
      here = sign_in(conn, "ada@example.com")
      there = sign_in(build_conn(), "ada@example.com")
      assert here |> get("/account") |> html_response(200) =~ "Sign out everywhere"
      assert here |> post("/logout/everywhere") |> redirected_to() == "/login"
      assert there |> get("/") |> redirected_to() =~ "/login"
    end

    test "cannot be done by a link", %{conn: conn} do
      here = sign_in(conn)
      for path <- ["/logout", "/logout/everywhere"], do: assert(get(here, path).status == 404)
      assert here |> get("/") |> html_response(200)
    end
  end

  describe "every form" do
    defp checked(conn), do: put_private(conn, :plug_skip_csrf_protection, false)

    test "needs its own token", %{conn: conn} do
      signed_in = sign_in(conn)

      for path <- ["/login", "/login/email", "/logout", "/logout/everywhere"] do
        assert_error_sent 403, fn ->
          signed_in |> checked() |> post(path, %{"email" => "a@example.com", "token" => "x"})
        end
      end

      assert signed_in |> get("/") |> html_response(200)
    end

    test "works with it", %{conn: conn} do
      page = conn |> checked() |> get("/login/email")

      [_all, form_token] =
        Regex.run(~r/name="_csrf_token" value="([^"]+)"/, html_response(page, 200))

      signed_in =
        page
        |> recycle()
        |> checked()
        |> post("/login/email", %{"token" => link!(unique_email()), "_csrf_token" => form_token})

      assert redirected_to(signed_in) == "/"
    end
  end

  test "no page may be framed, run another site's script or be kept by a cache", %{conn: conn} do
    signed_in = sign_in(conn)

    for {conn, path} <- [
          {conn, "/login"},
          {conn, "/login/email"},
          {signed_in, "/"},
          {signed_in, "/account"}
        ] do
      page = get(conn, path)
      policy = header(page, "content-security-policy")
      assert policy =~ "default-src 'none'"
      assert policy =~ "script-src 'self';"
      assert policy =~ "frame-ancestors 'none'"
      assert policy =~ "form-action 'self'"
      assert header(page, "cache-control") == "no-store"
      refute html_response(page, 200) =~ ~r/<script(?! src="\/)|\son\w+=|style=/
    end
  end

  test "the page's script moves the token from the fragment into the form", %{conn: conn} do
    assert script = conn |> get("/login_email.js") |> response(200)
    assert script =~ "location.hash"
    assert script =~ "history.replaceState"
    assert conn |> get("/app.css") |> response(200)
  end
end
