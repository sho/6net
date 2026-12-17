defmodule SixnetAccountsWeb.PasskeysWebTest do
  # Modifies Logger level in the redaction test.
  use SixnetAccountsWeb.ConnCase, async: false

  import ExUnit.CaptureLog

  alias SixnetAccounts.Accounts
  alias SixnetAccounts.Accounts.Session
  alias SixnetAccounts.WebAuthnAuthenticator

  @session "__Host-6net_session"

  defp json_conn(conn) do
    conn
    |> put_req_header("accept", "application/json")
    |> put_req_header("content-type", "application/json")
  end

  describe "passkey registration, management and sign-in over HTTP" do
    test "full register, list, sign-in with session rotation, and delete lifecycle", %{conn: conn} do
      signed_in = sign_in(conn, "ada@example.com")

      # Before adding a passkey, /account warns about recovery and suggests a second way in.
      account_before = signed_in |> get("/account") |> html_response(200)
      assert account_before =~ "cannot be recovered"
      assert account_before =~ "You currently only have email sign-in."

      # Start registration.
      opts_res = signed_in |> json_conn() |> post("/account/passkeys/options", %{})
      options = json_response(opts_res, 200)
      assert options["rp"]["id"] == "localhost"
      assert options["authenticatorSelection"]["residentKey"] == "required"

      # Complete registration.
      auth = WebAuthnAuthenticator.new(alg: :es256)
      {auth, reg_params} = WebAuthnAuthenticator.register(auth, options, name: "MacBook Touch ID")

      reg_res =
        opts_res
        |> recycle()
        |> json_conn()
        |> post("/account/passkeys", reg_params)

      assert %{"id" => passkey_id, "name" => "MacBook Touch ID"} = json_response(reg_res, 201)

      # Listed on /account and "only email" prompt disappears.
      account_after = reg_res |> recycle(["cookie"]) |> get("/account") |> html_response(200)
      assert account_after =~ "MacBook Touch ID"
      refute account_after =~ "You currently only have email sign-in."

      # Sign in with the passkey from a fresh browser, and verify session rotation when already signed in.
      old_cookie = fetch_cookies(signed_in).cookies[@session]
      assert Accounts.session(old_cookie) != nil

      sign_in_opts_res =
        signed_in
        |> json_conn()
        |> post("/auth/passkey/options", %{"return_to" => "account"})

      auth_options = json_response(sign_in_opts_res, 200)
      assert_params = WebAuthnAuthenticator.authenticate(auth, auth_options, sign_count: 1)

      sign_in_res =
        sign_in_opts_res
        |> recycle()
        |> json_conn()
        |> post("/auth/passkey", assert_params)

      assert json_response(sign_in_res, 200) == %{"redirect_to" => "/account"}
      cookie = set_cookie(sign_in_res, @session)
      assert %{secure: true, http_only: true, same_site: "Lax", path: "/"} = cookie
      assert cookie.value != old_cookie
      # Old session rotated & revoked!
      assert Accounts.session(old_cookie) == nil
      assert Accounts.session(cookie.value).method == "passkey"

      # Delete the passkey.
      deleted =
        sign_in_res
        |> recycle(["cookie"])
        |> post("/account/passkeys/#{passkey_id}/delete")

      assert redirected_to(deleted) == "/account"
      refute deleted |> recycle() |> get("/account") |> html_response(200) =~ "MacBook Touch ID"
    end

    test "stale session (> 10 min) is refused with 403 on passkey registration and deletion", %{
      conn: conn
    } do
      signed_in = sign_in(conn, "ada@example.com")

      # Register one passkey while fresh.
      opts_res = signed_in |> json_conn() |> post("/account/passkeys/options", %{})
      options = json_response(opts_res, 200)
      {_auth, reg_params} = WebAuthnAuthenticator.register(WebAuthnAuthenticator.new(), options)

      %{"id" => passkey_id} =
        opts_res
        |> recycle()
        |> json_conn()
        |> post("/account/passkeys", reg_params)
        |> json_response(201)

      # Age the session past 10 minutes.
      age(Repo.one!(Session), [:authenticated_at], 10 * 60)

      assert signed_in |> get("/account") |> html_response(200) =~ "Sign in again"

      assert %{"error" => "reauth_required"} =
               signed_in
               |> json_conn()
               |> post("/account/passkeys/options", %{})
               |> json_response(403)

      assert %{"error" => "reauth_required"} =
               signed_in
               |> json_conn()
               |> post("/account/passkeys", reg_params)
               |> json_response(403)

      assert signed_in
             |> post("/account/passkeys/#{passkey_id}/delete")
             |> html_response(403) =~ "Sign in again first."
    end

    test "unauthenticated requests to account passkey JSON endpoints return 401 JSON", %{
      conn: conn
    } do
      assert %{"error" => "unauthorized"} =
               conn
               |> json_conn()
               |> post("/account/passkeys/options", %{})
               |> json_response(401)

      assert %{"error" => "unauthorized"} =
               conn
               |> json_conn()
               |> post("/account/passkeys", %{})
               |> json_response(401)
    end

    test "all passkey POST routes enforce CSRF protection", %{conn: conn} do
      signed_in = sign_in(conn)

      for path <- [
            "/auth/passkey/options",
            "/auth/passkey",
            "/account/passkeys/options",
            "/account/passkeys"
          ] do
        assert_error_sent 403, fn ->
          signed_in
          |> json_conn()
          |> put_private(:plug_skip_csrf_protection, false)
          |> post(path, %{})
        end
      end

      assert_error_sent 403, fn ->
        signed_in
        |> put_private(:plug_skip_csrf_protection, false)
        |> post("/account/passkeys/#{UUIDv7.generate()}/delete", %{})
      end
    end

    test "login and account pages keep strict CSP and serve clean static passkeys.js", %{
      conn: conn
    } do
      signed_in = sign_in(conn)

      for {c, path} <- [{conn, "/login"}, {signed_in, "/account"}] do
        page = get(c, path)
        policy = header(page, "content-security-policy")
        assert policy =~ "default-src 'none'"
        assert policy =~ "script-src 'self';"
        assert policy =~ "connect-src 'self';"
        assert policy =~ "frame-ancestors 'none'"
        assert policy =~ "form-action 'self'"
        assert header(page, "cache-control") == "no-store"

        body = html_response(page, 200)
        assert body =~ ~s(<script src="/passkeys.js" defer></script>)
        refute body =~ ~r/<script(?! src="\/)|\son\w+=|style=/
      end

      script = conn |> get("/passkeys.js") |> response(200)
      assert script =~ "navigator.credentials.get"
      assert script =~ "navigator.credentials.create"
      refute script =~ "eval("
      refute script =~ "new Function"
    end

    test "WebAuthn payloads are filtered out of logs", %{conn: conn} do
      signed_in = sign_in(conn, "ada@example.com")
      opts_res = signed_in |> json_conn() |> post("/account/passkeys/options", %{})
      options = json_response(opts_res, 200)
      auth = WebAuthnAuthenticator.new()
      {auth, reg_params} = WebAuthnAuthenticator.register(auth, options, name: "Desk Key")

      level = Logger.level()
      Logger.configure(level: :debug)
      on_exit(fn -> Logger.configure(level: level) end)

      log =
        capture_log(fn ->
          reg_res =
            opts_res
            |> recycle()
            |> json_conn()
            |> post("/account/passkeys", reg_params)

          assert reg_res.status == 201

          s_opts = conn |> json_conn() |> post("/auth/passkey/options", %{})
          assert_params = WebAuthnAuthenticator.authenticate(auth, json_response(s_opts, 200))

          s_res =
            s_opts
            |> recycle()
            |> json_conn()
            |> post("/auth/passkey", assert_params)

          assert s_res.status == 200
        end)

      assert log =~ "[FILTERED]"
      refute log =~ reg_params["clientDataJSON"]
      refute log =~ reg_params["attestationObject"]
    end
  end
end
