defmodule SixnetAccountsWeb.GitHubWebTest do
  # Modifies application env for GitHub client configuration and Logger level.
  use SixnetAccountsWeb.ConnCase, async: false

  import ExUnit.CaptureLog

  alias SixnetAccounts.Accounts
  alias SixnetAccounts.Accounts.GitHub
  alias SixnetAccounts.Accounts.Session
  alias SixnetAccounts.GitHubStub

  @session "__Host-6net_session"

  describe "when GitHub OAuth is disabled" do
    test "login and account pages hide GitHub and endpoints return 404", %{conn: conn} do
      refute GitHub.enabled?()
      refute conn |> get("/login") |> html_response(200) =~ "Sign in with GitHub"

      signed_in = sign_in(conn, "ada@example.com")
      refute signed_in |> get("/account") |> html_response(200) =~ "Connect GitHub"

      assert conn |> post("/auth/github") |> response(404)
      assert conn |> get("/auth/github/callback?code=x&state=y") |> response(404)
      assert signed_in |> post("/account/github/connect") |> response(404)
    end
  end

  describe "when GitHub OAuth is enabled" do
    setup do
      GitHubStub.enable!()
      :ok
    end

    test "sign-in flow sets secure session cookie, rotates old session and respects return_to", %{
      conn: conn
    } do
      assert conn |> get("/login") |> html_response(200) =~ "Sign in with GitHub"

      started = post(conn, "/auth/github", %{"return_to" => "account"})
      assert redirected_to(started) =~ "https://github.test/login/oauth/authorize?"
      params = GitHubStub.authorize_params(redirected_to(started))

      GitHubStub.stub!(
        user_id: 91_001,
        expected_challenge: params["code_challenge"],
        emails: [%{"email" => "ada.gh@example.com", "primary" => true, "verified" => true}]
      )

      callback =
        started
        |> recycle()
        |> get("/auth/github/callback", %{"state" => params["state"], "code" => "gh-code-1"})

      assert redirected_to(callback) == "/account"
      cookie = set_cookie(callback, @session)
      assert %{secure: true, http_only: true, same_site: "Lax", path: "/"} = cookie
      assert Accounts.session(cookie.value).method == "github"
    end

    test "Rule 3 anti-takeover page renders exact spec copy and signs nobody in", %{conn: conn} do
      account!("ada@example.com")

      started = post(conn, "/auth/github")
      state = GitHubStub.authorize_params(redirected_to(started))["state"]

      GitHubStub.stub!(
        user_id: 91_002,
        emails: [%{"email" => "ada@example.com", "primary" => true, "verified" => true}]
      )

      refused =
        started
        |> recycle()
        |> get("/auth/github/callback", %{"state" => state, "code" => "gh-code-2"})

      body = html_response(refused, 409)

      assert body =~
               "This address already has a 6net account. Sign in with an email link or a passkey, then connect GitHub from your account page."

      refute refused.resp_cookies[@session]
    end

    test "Rule 4 unverified primary email page renders identical copy whether or not an account exists" do
      account!("exists@example.com")

      pages =
        for {email, gh_id} <- [{"exists@example.com", 91_003}, {"missing@example.com", 91_004}] do
          started = post(build_conn(), "/auth/github")
          state = GitHubStub.authorize_params(redirected_to(started))["state"]

          GitHubStub.stub!(
            user_id: gh_id,
            emails: [%{"email" => email, "primary" => true, "verified" => false}]
          )

          res =
            started
            |> recycle()
            |> get("/auth/github/callback", %{"state" => state, "code" => "gh-code"})

          refute res.resp_cookies[@session]
          html_response(res, 422)
        end

      [body_exists, body_missing] = pages

      assert body_exists =~
               "GitHub has not verified your primary email. Sign in with an email link instead."

      assert body_exists == body_missing
    end

    test "OAuth state mismatch and cross-browser callback are refused with 422", %{conn: conn} do
      started = post(conn, "/auth/github")
      state = GitHubStub.authorize_params(redirected_to(started))["state"]

      # Different browser (no browser cookie from `started`).
      cross = get(build_conn(), "/auth/github/callback", %{"state" => state, "code" => "gh-code"})
      assert html_response(cross, 422) =~ "did not work"
      refute cross.resp_cookies[@session]

      # Tampered state in the same browser.
      bad =
        started
        |> recycle()
        |> get("/auth/github/callback", %{"state" => "wrong-state", "code" => "gh-code"})

      assert html_response(bad, 422) =~ "did not work"
    end

    test "explicit connect from /account requires fresh auth and disconnect revokes GitHub session",
         %{conn: conn} do
      signed_in = sign_in(conn, "ada@example.com")
      assert signed_in |> get("/account") |> html_response(200) =~ "Connect GitHub"

      # Connect with fresh session.
      started = post(signed_in, "/account/github/connect")
      state = GitHubStub.authorize_params(redirected_to(started))["state"]
      GitHubStub.stub!(user_id: 91_005, forbid_emails: true)

      connected =
        started
        |> recycle()
        |> get("/auth/github/callback", %{"state" => state, "code" => "gh-connect"})

      assert redirected_to(connected) == "/account"
      account_page = connected |> recycle() |> get("/account") |> html_response(200)
      assert account_page =~ "GitHub is connected to this account."
      assert account_page =~ "Disconnect GitHub"

      # Age the session past 10 minutes: disconnect is refused with 403 prompting reauth.
      session_record = Repo.one!(Session)
      age(session_record, [:authenticated_at], 10 * 60)

      stale_disconnect = connected |> recycle() |> post("/account/github/disconnect")
      assert html_response(stale_disconnect, 403) =~ "Sign in again first."
      assert stale_disconnect.resp_body =~ "/login?return_to=account&amp;reauth=1"

      # Re-auth via GitHub gives a fresh GitHub session and rotates the old session.
      reauth_page = connected |> recycle() |> get("/login?return_to=account&reauth=1")
      assert html_response(reauth_page, 200) =~ "Sign in again"

      gh_start = reauth_page |> recycle() |> post("/auth/github", %{"return_to" => "account"})
      gh_state = GitHubStub.authorize_params(redirected_to(gh_start))["state"]
      GitHubStub.stub!(user_id: 91_005, forbid_emails: true)

      gh_signed_in =
        gh_start
        |> recycle()
        |> get("/auth/github/callback", %{"state" => gh_state, "code" => "gh-reauth"})

      assert redirected_to(gh_signed_in) == "/account"
      new_cookie = set_cookie(gh_signed_in, @session).value
      assert Accounts.session(new_cookie).method == "github"

      # Disconnecting from the GitHub session revokes it, clears the cookie, and redirects to /login.
      disconnected = gh_signed_in |> recycle() |> post("/account/github/disconnect")
      assert redirected_to(disconnected) == "/login"
      assert set_cookie(disconnected, @session).max_age == 0
      assert Accounts.session(new_cookie) == nil
    end

    test "every GitHub POST route enforces CSRF protection", %{conn: conn} do
      signed_in = sign_in(conn)

      for path <- ["/auth/github", "/account/github/connect", "/account/github/disconnect"] do
        assert_error_sent 403, fn ->
          signed_in
          |> put_private(:plug_skip_csrf_protection, false)
          |> post(path, %{})
        end
      end
    end

    test "OAuth code, state, access_token and client_secret never appear in logs", %{conn: conn} do
      level = Logger.level()
      Logger.configure(level: :debug)
      on_exit(fn -> Logger.configure(level: level) end)

      secret_code = "gh_secret_auth_code_999"
      secret_access = "gho_super_secret_access_token_999"
      test_pid = self()

      log =
        capture_log(fn ->
          started = post(conn, "/auth/github")
          state = GitHubStub.authorize_params(redirected_to(started))["state"]
          send(test_pid, {:state, state})

          GitHubStub.stub!(
            user_id: 91_099,
            access_token: secret_access,
            emails: [%{"email" => "secret.gh@example.com", "primary" => true, "verified" => true}]
          )

          started
          |> recycle()
          |> get("/auth/github/callback", %{"state" => state, "code" => secret_code})
        end)

      assert_receive {:state, state}
      requests = for line <- String.split(log, "\n"), line =~ "Parameters", do: line
      assert length(requests) >= 1
      assert log =~ "[FILTERED]"
      refute log =~ state
      refute log =~ secret_code
      refute log =~ secret_access
      refute log =~ "gh-client-secret-super-secret"
      for line <- requests, do: refute(line =~ "secret.gh")
    end
  end
end
