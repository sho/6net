defmodule SixnetAccountsWeb.CliWebTest do
  use SixnetAccountsWeb.ConnCase, async: false

  import ExUnit.CaptureLog

  alias SixnetAccounts.Accounts.Account
  alias SixnetAccounts.Cli.CliToken
  alias SixnetAccounts.Cli.DeviceAuthorization
  alias SixnetAccounts.Cli.Tokens
  alias SixnetAccounts.Orgs
  alias SixnetAccounts.Orgs.Invites

  setup do
    ControlStub.answer_with(fn _call -> :ok end)
    :ok
  end

  defp signed_in(email \\ unique_email()) do
    conn = sign_in(build_conn(), email)
    {conn, Repo.get_by!(Account, email: email)}
  end

  defp start(conn \\ build_conn(), params \\ %{}) do
    conn
    |> post(
      "/oauth/device_authorization",
      Map.merge(%{"client_id" => "6net-cli", "device_label" => "laptop"}, params)
    )
    |> json_response(200)
  end

  defp token(started) do
    post(build_conn(), "/oauth/token", %{
      "grant_type" => device_grant(),
      "client_id" => "6net-cli",
      "device_code" => started["device_code"]
    })
  end

  defp cli(text), do: build_conn() |> put_req_header("authorization", "Bearer " <> text)

  defp id_in(page) do
    [_all, id] = Regex.run(~r/name="id" value="([^"]+)"/, page)
    id
  end

  describe "starting a login" do
    test "answers RFC 8628's fields, and is never cached" do
      conn =
        post(build_conn(), "/oauth/device_authorization", %{
          "client_id" => "6net-cli",
          "device_label" => "laptop"
        })

      assert get_resp_header(conn, "cache-control") == ["no-store"]
      started = json_response(conn, 200)

      assert %{"device_code" => _code, "expires_in" => 600, "interval" => 5} = started
      assert started["user_code"] =~ ~r/^[BCDFGHJKLMNPQRSTVWXZ]{4}-[BCDFGHJKLMNPQRSTVWXZ]{4}$/
      assert started["verification_uri"] =~ ~r{/device$}
      assert started["verification_uri_complete"] =~ "/device?user_code=" <> started["user_code"]
    end

    test "refuses another client, and a label that is not one" do
      assert %{"error" => "invalid_client"} =
               build_conn()
               |> post("/oauth/device_authorization", %{
                 "client_id" => "other",
                 "device_label" => "x"
               })
               |> json_response(401)

      for label <- ["", String.duplicate("a", 65), "a\u0007b"] do
        assert %{"error" => "invalid_request"} =
                 build_conn()
                 |> post("/oauth/device_authorization", %{
                   "client_id" => "6net-cli",
                   "device_label" => label
                 })
                 |> json_response(400)
      end
    end

    test "a poll before approval is pending, and too soon after is slowed down" do
      started = start()
      assert %{"error" => "authorization_pending"} = started |> token() |> json_response(400)
      assert %{"error" => "slow_down"} = started |> token() |> json_response(400)

      assert %{"error" => "invalid_grant"} =
               token(%{"device_code" => "not-one"}) |> json_response(400)
    end
  end

  describe "/device" do
    test "a code in the link survives signing in, and approving signs the CLI in" do
      started = start(from_address(build_conn(), "2001:db8::7"))
      code = started["user_code"]
      email = unique_email()

      away = get(build_conn(), "/device?user_code=#{code}")
      assert redirected_to(away) == "/login?return_to=device"

      signed =
        away
        |> recycle()
        |> post("/login/email", %{"token" => link!(email, "device")})

      assert redirected_to(signed) == "/device"
      conn = recycle(signed)

      page = conn |> get("/device") |> html_response(200)
      assert page =~ ~s(value="#{code}")
      # Not kept in the link it came back to.
      refute redirected_to(signed) =~ code

      confirm =
        conn |> post("/device", %{"user_code" => String.downcase(code)}) |> html_response(200)

      assert confirm =~ "Does your terminal show this code?"
      assert confirm =~ code
      assert confirm =~ "laptop"
      # Where it came from, as limits count callers: an IPv6 address by its /64.
      assert confirm =~ "2001:db8::/64"
      refute confirm =~ "already joined"
      refute confirm =~ "Already on 6net"

      done = conn |> post("/device/approve", %{"id" => id_in(confirm)}) |> html_response(200)
      assert done =~ "Approved"

      assert %{"access_token" => "6nc_" <> _rest, "token_type" => "Bearer"} =
               started |> token() |> json_response(200)

      # Once.
      assert %{"error" => "invalid_grant"} = started |> token() |> json_response(400)
    end

    test "a device that joined before is named" do
      {conn, ada} = signed_in()
      laptop = device!(ada, name: "laptop.ada")
      started = start(build_conn(), %{"node_id" => laptop.node_id})

      confirm =
        conn |> post("/device", %{"user_code" => started["user_code"]}) |> html_response(200)

      assert confirm =~ "This is your device <strong>laptop.ada</strong>, already joined"
    end

    # Approving this lets the CLI add a machine that is on 6net already, so
    # the page says that is what is being added, and to what.
    test "a machine on 6net some other way is said to be, and what approving adds" do
      {conn, _ada} = signed_in()
      {_other, bob} = signed_in()
      theirs = device!(bob)

      for node_id <- [theirs.node_id, UUIDv7.generate()] do
        started = start(build_conn(), %{"node_id" => node_id})

        confirm =
          conn |> post("/device", %{"user_code" => started["user_code"]}) |> html_response(200)

        assert confirm =~ "Already on 6net"
        assert confirm =~ "not as a device of this account"
        assert confirm =~ "Approving adds it to this account as <strong>laptop</strong>"
        assert confirm =~ "keeps its key and what it already belongs to"
        refute confirm =~ "This is your device"
      end
    end

    test "denying leaves the CLI denied" do
      {conn, _ada} = signed_in()
      started = start()

      confirm =
        conn |> post("/device", %{"user_code" => started["user_code"]}) |> html_response(200)

      assert conn |> post("/device/deny", %{"id" => id_in(confirm)}) |> html_response(200) =~
               "Denied"

      assert %{"error" => "access_denied"} = started |> token() |> json_response(400)

      # Decided once.
      assert conn |> post("/device/approve", %{"id" => id_in(confirm)}) |> html_response(410) =~
               "does not work any more"
    end

    test "a login decided elsewhere as its code is entered says it does not work any more" do
      {conn, _ada} = signed_in()
      started = start()

      # Another tab denies it between the code being entered and the page
      # being drawn: the row is denied as it is claimed.
      Repo.query!("""
      CREATE FUNCTION decided_elsewhere() RETURNS trigger AS $$
      BEGIN NEW.state := 'denied'; RETURN NEW; END $$ LANGUAGE plpgsql
      """)

      Repo.query!("""
      CREATE TRIGGER decided_elsewhere BEFORE UPDATE OF account_id ON device_authorizations
      FOR EACH ROW EXECUTE FUNCTION decided_elsewhere()
      """)

      gone = post(conn, "/device", %{"user_code" => started["user_code"]})
      assert html_response(gone, 410) =~ "does not work any more"
      assert %{"error" => "access_denied"} = started |> token() |> json_response(400)
    end

    test "a wrong code says so, and ten in ten minutes stop the account guessing" do
      {conn, _ada} = signed_in()

      for _n <- 1..10 do
        assert conn |> post("/device", %{"user_code" => "BBBB-BBBB"}) |> html_response(422) =~
                 "That code does not work"
      end

      refused = post(conn, "/device", %{"user_code" => "BBBB-BBBB"})
      assert html_response(refused, 429) =~ "Too many wrong codes"
      assert [_seconds] = get_resp_header(refused, "retry-after")
    end

    test "somebody else's login is nothing to another account" do
      {ada, _account} = signed_in()
      {eve, _account} = signed_in()
      started = start()

      confirm =
        ada |> post("/device", %{"user_code" => started["user_code"]}) |> html_response(200)

      assert eve |> post("/device/approve", %{"id" => id_in(confirm)}) |> html_response(410)
      assert eve |> post("/device", %{"user_code" => started["user_code"]}) |> html_response(422)
      assert Repo.one!(DeviceAuthorization).state == :pending
    end

    test "every POST needs the form's token" do
      {conn, _ada} = signed_in()

      for path <- [
            "/device",
            "/device/approve",
            "/device/deny",
            "/devices/x/remove",
            "/account/cli_tokens/x/revoke"
          ] do
        assert_error_sent 403, fn ->
          conn |> put_private(:plug_skip_csrf_protection, false) |> post(path, %{})
        end
      end
    end
  end

  describe "/cli/v1" do
    test "needs a live token" do
      for conn <- [build_conn(), cli("6nc_nothing"), cli("bad")] do
        refused = get(conn, "/cli/v1/me")
        assert json_response(refused, 401) == %{"error" => "unauthorized"}
        assert get_resp_header(refused, "www-authenticate") == [~s(Bearer realm="6net")]
      end
    end

    # `503 retry` is what the CLI asks again for; `404 not_found` is a refusal.
    test "a binding before the personal network lists the account's device is to be sent again" do
      ada = account!("ada@example.com")
      bob = account!("bob@example.com")
      {text, _token} = cli_login!(ada)

      text
      |> cli()
      |> put_req_header("idempotency-key", "enrol-1")
      |> post("/cli/v1/devices", %{"label" => "laptop"})
      |> json_response(201)

      [mine, bobs, nobodys] = for _n <- 1..3, do: UUIDv7.generate()
      listed = :counters.new(1, [])

      ControlStub.answer_with(fn
        %{method: "GET", path: "/nodes/" <> id} ->
          cond do
            id == mine -> {200, ControlStub.claimed(mine, ada.id)}
            id == bobs -> {200, ControlStub.claimed(bobs, bob.id)}
            true -> {404, %{error: "not_found"}}
          end

        %{method: "GET", path: "/networks/" <> rest} = call ->
          if String.ends_with?(rest, "/nodes/" <> mine) and :counters.get(listed, 1) == 1,
            do: {200, ControlStub.node(mine, ada.id, "fd06::1")},
            else: ControlStub.success(call)

        call ->
          ControlStub.success(call)
      end)

      bind = fn node -> text |> cli() |> put("/cli/v1/device", %{"node_id" => node}) end

      waiting = bind.(mine)
      assert json_response(waiting, 503) == %{"error" => "retry"}
      assert get_resp_header(waiting, "retry-after") == ["2"]

      # Somebody else's and nobody's are answered alike, to the byte.
      [theirs, missing] = for node <- [bobs, nobodys], do: bind.(node)
      assert json_response(theirs, 404) == %{"error" => "not_found"}
      assert theirs.resp_body == missing.resp_body
      assert get_resp_header(theirs, "retry-after") == []
      assert get_resp_header(missing, "retry-after") == []

      :counters.add(listed, 1, 1)
      assert %{"node_id" => ^mine} = json_response(bind.(mine), 200)
    end

    test "me, enrolling, binding, listing, and removing the device" do
      ada = account!("ada@example.com")
      {text, _token} = cli_login!(ada)

      assert %{"account" => %{"email" => "ada@example.com"}, "token" => %{"node_id" => nil}} =
               text |> cli() |> get("/cli/v1/me") |> json_response(200)

      assert %{"error" => "invalid_idempotency_key"} =
               text
               |> cli()
               |> post("/cli/v1/devices", %{"label" => "laptop"})
               |> json_response(400)

      enrolled =
        text
        |> cli()
        |> put_req_header("idempotency-key", "enrol-1")
        |> post("/cli/v1/devices", %{"label" => "laptop"})
        |> json_response(201)

      assert %{"version" => 1, "enrollment" => material, "networks" => [personal]} = enrolled

      assert Map.keys(material) |> Enum.sort() ==
               ~w(enrollment_id expires_at gateway_addr gateway_ca gateway_port head_url nonce preauth_key)

      assert Map.keys(personal) |> Enum.sort() == ~w(id name pending prefix slug)
      assert %{"name" => "Ada", "pending" => false, "prefix" => "fd06:" <> _rest} = personal

      node = UUIDv7.generate()

      ControlStub.answer_with(fn
        %{method: "GET", path: "/networks/" <> rest} = call ->
          if String.ends_with?(rest, node),
            do: {200, ControlStub.node(node, ada.id, "fd06::1")},
            else: ControlStub.success(call)

        call ->
          ControlStub.success(call)
      end)

      assert %{"node_id" => ^node} =
               text |> cli() |> put("/cli/v1/device", %{"node_id" => node}) |> json_response(200)

      # Once enrolled and bound, it cannot enrol another.
      assert %{"error" => "already_joined"} =
               text
               |> cli()
               |> put_req_header("idempotency-key", "enrol-2")
               |> post("/cli/v1/devices", %{"label" => "laptop"})
               |> json_response(409)

      device!(ada, node_id: node, name: "laptop.ada")

      assert %{"devices" => [%{"node_id" => ^node, "this_device" => true, "removing" => false}]} =
               text |> cli() |> get("/cli/v1/devices") |> json_response(200)

      assert %{"removed" => ^node, "in_force" => true} =
               text |> cli() |> delete("/cli/v1/device") |> json_response(200)

      assert text |> cli() |> get("/cli/v1/me") |> json_response(401)
    end

    test "accepting an invitation" do
      bob = account!()
      {:ok, org} = Orgs.create(bob, "Acme")
      {:ok, _invite, invite} = Invites.create(bob, org.id, nil)
      ada = account!()
      {text, _token} = cli_login!(ada)

      assert %{"result" => "joined", "org" => %{"name" => "Acme"}} =
               text
               |> cli()
               |> post("/cli/v1/invites/accept", %{"token" => invite})
               |> json_response(200)

      assert %{"error" => "invalid_invite"} =
               text
               |> cli()
               |> post("/cli/v1/invites/accept", %{"token" => "nope"})
               |> json_response(404)
    end

    test "ending the token" do
      {text, token} = cli_login!(account!())
      assert text |> cli() |> delete("/cli/v1/token") |> response(204)
      assert Repo.reload!(token).revoked_at
      assert text |> cli() |> get("/cli/v1/me") |> json_response(401)
    end
  end

  describe "the web's lists" do
    test "home lists the devices, and removes one" do
      {conn, ada} = signed_in()
      laptop = device!(ada, name: "laptop.ada")

      home = conn |> get("/") |> html_response(200)
      assert home =~ "laptop.ada"
      assert home =~ "Remove device"

      removed = post(conn, "/devices/#{laptop.node_id}/remove")
      assert redirected_to(removed) == "/"
      assert Phoenix.Flash.get(removed.assigns.flash, :info) =~ "removed"
      assert Repo.reload!(laptop).removed_at

      # Not another person's.
      {eve, _account} = signed_in()
      bobs = device!(account!())
      refused = post(eve, "/devices/#{bobs.node_id}/remove")
      assert Phoenix.Flash.get(refused.assigns.flash, :error) =~ "no such device"
      refute Repo.reload!(bobs).removed_at
    end

    test "a device that could not be removed is shown as needing attention, in both" do
      {conn, ada} = signed_in()
      {text, _token} = cli_login!(ada)
      device!(ada, name: "laptop.ada")
      stuck = device!(ada, name: "phone.ada", removal_refused_at: DateTime.utc_now())

      home = conn |> get("/") |> html_response(200)
      assert home =~ "needs attention"
      assert home =~ "We tried to remove this device and could not"
      assert length(String.split(home, "needs attention")) == 2

      assert %{"devices" => devices} =
               text |> cli() |> get("/cli/v1/devices") |> json_response(200)

      assert for(device <- devices, device["needs_attention"], do: device["node_id"]) ==
               [stuck.node_id]

      assert Enum.all?(devices, &is_boolean(&1["needs_attention"]))
    end

    test "the account page lists CLI logins, and ends one" do
      {conn, ada} = signed_in()
      {text, token} = cli_login!(ada, %{"device_label" => "work-laptop"})

      page = conn |> get("/account") |> html_response(200)
      assert page =~ "work-laptop"
      assert page =~ "/account/cli_tokens/#{token.id}/revoke"

      ended = post(conn, "/account/cli_tokens/#{token.id}/revoke")
      assert redirected_to(ended) == "/account"
      assert Tokens.authenticate("Bearer " <> text) == :error

      other = post(conn, "/account/cli_tokens/#{token.id}/revoke")
      assert Phoenix.Flash.get(other.assigns.flash, :error) =~ "no such CLI login"
    end

    test "signing out everywhere ends every CLI login" do
      {conn, ada} = signed_in()
      {text, _token} = cli_login!(ada)
      waiting = start()
      conn |> post("/device", %{"user_code" => waiting["user_code"]}) |> html_response(200)

      post(conn, "/logout/everywhere")
      assert Tokens.authenticate("Bearer " <> text) == :error
      assert %{"error" => "access_denied"} = waiting |> token() |> json_response(400)
      assert Repo.all(from(t in CliToken, where: is_nil(t.revoked_at))) == []
    end
  end

  test "no secret of a CLI login or of joining is logged" do
    level = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: level) end)
    test = self()

    log =
      capture_log(fn ->
        ada = account!()
        {conn, _account} = {sign_in(build_conn(), ada.email), ada}
        started = start()

        page =
          conn |> post("/device", %{"user_code" => started["user_code"]}) |> html_response(200)

        post(conn, "/device/approve", %{"id" => id_in(page)})
        %{"access_token" => text} = started |> token() |> json_response(200)

        enrolled =
          text
          |> cli()
          |> put_req_header("idempotency-key", "enrol-1")
          |> post("/cli/v1/devices", %{"label" => "laptop"})
          |> json_response(201)

        bob = account!()
        {:ok, org} = Orgs.create(bob, "Acme")
        {:ok, _invite, invite} = Invites.create(bob, org.id, nil)
        text |> cli() |> post("/cli/v1/invites/accept", %{"token" => invite})
        text |> cli() |> delete("/cli/v1/token")

        %{"enrollment" => %{"preauth_key" => preauth_key, "nonce" => nonce}} = enrolled
        send(test, {:secrets, [text, started["device_code"], preauth_key, nonce, invite]})
      end)

    assert_receive {:secrets, secrets}
    assert log =~ "POST /oauth/token"
    assert log =~ "[FILTERED]"
    for secret <- secrets, do: refute(log =~ secret)
    "6nc_" <> raw = hd(secrets)
    refute log =~ raw
    refute log =~ "Bearer"
  end
end
